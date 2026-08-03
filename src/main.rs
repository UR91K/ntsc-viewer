// Release builds link as a Windows GUI app so double-clicking the exe doesn't
// spawn a console window. Debug builds keep the console subsystem so `cargo
// run` behaves normally.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod royale;
mod uniforms;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use bytemuck::bytes_of;
use uniforms::{build_decode_uniforms, build_encode_uniforms, build_resample_uniforms};
use wgpu::util::DeviceExt;
use winit::application::ApplicationHandler;
use winit::event::{ElementState, KeyEvent, WindowEvent};
use winit::event_loop::{ActiveEventLoop, EventLoop};
use winit::keyboard::{KeyCode, PhysicalKey};
use winit::window::{Window, WindowId};

const ENCODE_SHADER: &str = include_str!("gpu_renderer_ntsc_encode.wgsl");
const DECODE_SHADER: &str = include_str!("gpu_renderer_ntsc_decode.wgsl");
const BLIT_SHADER: &str = include_str!("gpu_renderer_blit.wgsl");
const VRESAMPLE_SHADER: &str = include_str!("gpu_renderer_ntsc_vresample.wgsl");
const SMOOTH_RESAMPLE_SHADER: &str = include_str!("gpu_renderer_ntsc_resample_smooth.wgsl");

/// Which chain turns the decoded NTSC signal into on-screen pixels. Toggled at
/// runtime with F7.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum OutputMode {
    /// The Lanczos resample chain (blit -> vresample, or the single smooth
    /// pass): reconstructs the decoded waveform straight to the target
    /// resolution, keeping scanlines as discrete blocks.
    Resample,
    /// The crt-royale display simulation (passes 4-14), which does its own
    /// scaling to the viewport and models the beam and phosphor mask instead.
    Royale,
}

impl OutputMode {
    fn label(self) -> &'static str {
        match self {
            OutputMode::Resample => "lanczos resample",
            OutputMode::Royale => "crt-royale",
        }
    }

    fn next(self) -> Self {
        match self {
            OutputMode::Resample => OutputMode::Royale,
            OutputMode::Royale => OutputMode::Resample,
        }
    }
}

struct ImageResources {
    width: u32,
    height: u32,
    active_samples: u32,
    source_path: PathBuf,
    encode_uniform_buffer: wgpu::Buffer,
    // Rewritten every frame alongside the encode uniform: the phase mode
    // picks the reconstruction filter pair, and it can change at runtime.
    decode_uniform_buffer: wgpu::Buffer,
    // Stage-1 resample uniform (decoded_size, target_size = (line_width,
    // block_height)) - written every frame in render() since it depends on
    // the current window size.
    resample_uniform_buffer: wgpu::Buffer,
    decoded_width: u32,
    encode_bind_group: wgpu::BindGroup,
    decode_bind_group: wgpu::BindGroup,
    blit_bind_group: wgpu::BindGroup,
    composite_view: wgpu::TextureView,
    decoded_view: wgpu::TextureView,
    /// A non-sRGB view of the same texture, for crt-royale pass 4. The decode
    /// pass writes linear light into an sRGB target, so an sRGB view reads back
    /// linear light - but pass 4 undoes CRT gamma with `pow(rgb, crt_gamma)`,
    /// which wants the display-referred value that's actually stored. Reading
    /// through Rgba8Unorm skips the hardware's sRGB decode and hands it exactly
    /// that.
    decoded_linear_view: wgpu::TextureView,
    // Kept solely so the F9 debug dump can copy it back to the CPU.
    decoded_texture: wgpu::Texture,
}

/// The intermediate "hard scanline" texture stage 1 renders into and stage 2
/// downscales from (see gpu_renderer_blit.wgsl / gpu_renderer_ntsc_vresample.wgsl).
/// Sized to the current window's letterboxed viewport, so it's recreated
/// whenever that size changes.
struct LineTexture {
    width: u32,
    block_height: u32,
    view: wgpu::TextureView,
    // Kept solely so the F9 debug dump can copy it back to the CPU.
    texture: wgpu::Texture,
    bind_group: wgpu::BindGroup,
    uniform_buffer: wgpu::Buffer,
}

struct Gpu {
    device: wgpu::Device,
    queue: wgpu::Queue,
    surface: wgpu::Surface<'static>,
    surface_config: wgpu::SurfaceConfiguration,

    sampler: wgpu::Sampler,
    mirror_sampler_nearest: wgpu::Sampler,
    mirror_sampler_linear: wgpu::Sampler,
    post_bind_group_layout: wgpu::BindGroupLayout,
    blit_bind_group_layout: wgpu::BindGroupLayout,
    encode_pipeline: wgpu::RenderPipeline,
    decode_pipeline: wgpu::RenderPipeline,
    blit_pipeline: wgpu::RenderPipeline,
    vresample_pipeline: wgpu::RenderPipeline,
    smooth_pipeline: wgpu::RenderPipeline,
    vresample_pipeline_capture: wgpu::RenderPipeline,
    smooth_pipeline_capture: wgpu::RenderPipeline,

    royale: royale::Royale,

    image: Option<ImageResources>,
    line_texture: Option<LineTexture>,
    start_time: Instant,
    /// Which presentation chain runs after the NTSC decode. Toggled with F7.
    output_mode: OutputMode,
    /// The subcarrier cadence (F6) and whether the chroma artifacting sits
    /// still or crawls frame to frame (F8). Independent axes - any of the four
    /// combinations is selectable.
    phase_mode: uniforms::PhaseMode,
}

impl Gpu {
    fn new(window: Arc<Window>) -> Self {
        let size = window.inner_size();

        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
            backends: wgpu::Backends::PRIMARY,
            ..Default::default()
        });
        let surface = instance.create_surface(window.clone()).unwrap();
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            compatible_surface: Some(&surface),
            force_fallback_adapter: false,
        }))
        .unwrap();
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
            label: Some("ntsc_viewer_device"),
            required_features: wgpu::Features::empty(),
            required_limits: wgpu::Limits::default(),
            memory_hints: Default::default(),
            ..Default::default()
        }))
        .unwrap();

        let caps = surface.get_capabilities(&adapter);
        let surface_format = caps
            .formats
            .iter()
            .copied()
            .find(|f| f.is_srgb())
            .unwrap_or(caps.formats[0]);

        let surface_config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format: surface_format,
            width: size.width.max(1),
            height: size.height.max(1),
            present_mode: wgpu::PresentMode::AutoVsync,
            alpha_mode: caps.alpha_modes[0],
            view_formats: vec![],
            desired_maximum_frame_latency: 2,
        };
        surface.configure(&device, &surface_config);

        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("ntsc_viewer_sampler"),
            address_mode_u: wgpu::AddressMode::ClampToEdge,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            address_mode_w: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Nearest,
            min_filter: wgpu::FilterMode::Nearest,
            mipmap_filter: wgpu::FilterMode::Nearest,
            ..Default::default()
        });

        // The decode pass's 32-tap FIR filter reads up to 32 texels past the
        // left/right edge of the composite texture. ClampToEdge extends a flat,
        // constant value into those taps, which breaks the negative-lobe
        // cancellation the filter relies on and rings a visible color fringe at
        // the frame edges. MirrorRepeat reflects the near-edge content back
        // instead, giving the filter real (if reflected) variation to work with.
        //
        // Used for: the encode pass's source-image read when the source is at
        // "native" density (its own 4x width already fits the composite
        // budget - hard per-pixel holds are what produce the dot-crawl/chroma
        // fringe look), and the decode pass's FIR taps (which must read exact,
        // unfiltered composite samples - filtering here would corrupt the
        // filter's coefficients via double-filtering).
        let mirror_sampler_nearest = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("ntsc_viewer_mirror_sampler_nearest"),
            address_mode_u: wgpu::AddressMode::MirrorRepeat,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            address_mode_w: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Nearest,
            min_filter: wgpu::FilterMode::Nearest,
            mipmap_filter: wgpu::FilterMode::Nearest,
            ..Default::default()
        });

        // Used only for the encode pass's source-image read when the source
        // is wider than the fixed composite budget and must be genuinely
        // resampled (not just held) into it - linear filtering here avoids
        // ordinary luma aliasing/moire on that downsample.
        let mirror_sampler_linear = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("ntsc_viewer_mirror_sampler_linear"),
            address_mode_u: wgpu::AddressMode::MirrorRepeat,
            address_mode_v: wgpu::AddressMode::ClampToEdge,
            address_mode_w: wgpu::AddressMode::ClampToEdge,
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            mipmap_filter: wgpu::FilterMode::Nearest,
            ..Default::default()
        });

        let post_bind_group_layout =
            device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                label: Some("post_bind_group_layout"),
                entries: &[
                    wgpu::BindGroupLayoutEntry {
                        binding: 0,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Texture {
                            sample_type: wgpu::TextureSampleType::Float { filterable: true },
                            view_dimension: wgpu::TextureViewDimension::D2,
                            multisampled: false,
                        },
                        count: None,
                    },
                    wgpu::BindGroupLayoutEntry {
                        binding: 1,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                        count: None,
                    },
                    wgpu::BindGroupLayoutEntry {
                        binding: 2,
                        visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
                        ty: wgpu::BindingType::Buffer {
                            ty: wgpu::BufferBindingType::Uniform,
                            has_dynamic_offset: false,
                            min_binding_size: None,
                        },
                        count: None,
                    },
                ],
            });

        let blit_bind_group_layout =
            device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                label: Some("blit_bind_group_layout"),
                entries: &[
                    wgpu::BindGroupLayoutEntry {
                        binding: 0,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Texture {
                            sample_type: wgpu::TextureSampleType::Float { filterable: true },
                            view_dimension: wgpu::TextureViewDimension::D2,
                            multisampled: false,
                        },
                        count: None,
                    },
                    wgpu::BindGroupLayoutEntry {
                        binding: 1,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                        count: None,
                    },
                    wgpu::BindGroupLayoutEntry {
                        binding: 2,
                        visibility: wgpu::ShaderStages::FRAGMENT,
                        ty: wgpu::BindingType::Buffer {
                            ty: wgpu::BufferBindingType::Uniform,
                            has_dynamic_offset: false,
                            min_binding_size: None,
                        },
                        count: None,
                    },
                ],
            });

        let encode_pipeline = create_post_pipeline(
            &device,
            "encode",
            ENCODE_SHADER,
            &post_bind_group_layout,
            wgpu::TextureFormat::Rgba16Float,
        );
        let decode_pipeline = create_post_pipeline(
            &device,
            "decode",
            DECODE_SHADER,
            &post_bind_group_layout,
            wgpu::TextureFormat::Rgba8UnormSrgb,
        );
        let blit_pipeline = create_post_pipeline(
            &device,
            "blit",
            BLIT_SHADER,
            &blit_bind_group_layout,
            wgpu::TextureFormat::Rgba8UnormSrgb,
        );
        let vresample_pipeline = create_post_pipeline(
            &device,
            "vresample",
            VRESAMPLE_SHADER,
            &blit_bind_group_layout,
            surface_format,
        );
        let smooth_pipeline = create_post_pipeline(
            &device,
            "smooth_resample",
            SMOOTH_RESAMPLE_SHADER,
            &blit_bind_group_layout,
            surface_format,
        );
        // Capture (F10 PNG export) renders to an offscreen Rgba8UnormSrgb
        // texture rather than the swapchain, whose format can be something
        // else (e.g. Bgra8UnormSrgb) depending on platform/adapter — a render
        // pipeline's color target format must exactly match the attachment
        // it's used with, so these need their own copies of the same shaders.
        let vresample_pipeline_capture = create_post_pipeline(
            &device,
            "vresample_capture",
            VRESAMPLE_SHADER,
            &blit_bind_group_layout,
            wgpu::TextureFormat::Rgba8UnormSrgb,
        );
        let smooth_pipeline_capture = create_post_pipeline(
            &device,
            "smooth_resample_capture",
            SMOOTH_RESAMPLE_SHADER,
            &blit_bind_group_layout,
            wgpu::TextureFormat::Rgba8UnormSrgb,
        );

        let royale = royale::Royale::new(
            &device,
            &queue,
            surface_format,
            wgpu::TextureFormat::Rgba8UnormSrgb,
        );

        Self {
            device,
            queue,
            surface,
            surface_config,
            sampler,
            mirror_sampler_nearest,
            mirror_sampler_linear,
            post_bind_group_layout,
            blit_bind_group_layout,
            encode_pipeline,
            decode_pipeline,
            blit_pipeline,
            vresample_pipeline,
            smooth_pipeline,
            vresample_pipeline_capture,
            smooth_pipeline_capture,
            royale,
            image: None,
            line_texture: None,
            start_time: Instant::now(),
            output_mode: OutputMode::Royale,
            phase_mode: uniforms::PhaseMode::DEFAULT,
        }
    }

    fn resize(&mut self, width: u32, height: u32) {
        if width == 0 || height == 0 {
            return;
        }
        self.surface_config.width = width;
        self.surface_config.height = height;
        self.surface.configure(&self.device, &self.surface_config);
    }

    fn load_image(&mut self, path: &PathBuf) {
        let img = match image::open(path) {
            Ok(img) => img.to_rgba8(),
            Err(err) => {
                eprintln!("failed to open image {:?}: {err}", path);
                return;
            }
        };
        let (width, height) = img.dimensions();

        let source_texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("source_texture"),
            size: wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8UnormSrgb,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
            view_formats: &[],
        });
        self.queue.write_texture(
            wgpu::TexelCopyTextureInfo {
                texture: &source_texture,
                mip_level: 0,
                origin: wgpu::Origin3d::ZERO,
                aspect: wgpu::TextureAspect::All,
            },
            &img,
            wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(4 * width),
                rows_per_image: Some(height),
            },
            wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
        );
        let source_view = source_texture.create_view(&wgpu::TextureViewDescriptor::default());

        let active_samples = uniforms::active_samples_for(width);
        let encode_mode = uniforms::encode_mode(width);
        let composite_width = uniforms::composite_width_padded(active_samples);
        let composite_texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("composite_texture"),
            size: wgpu::Extent3d {
                width: composite_width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba16Float,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            view_formats: &[],
        });
        let composite_view = composite_texture.create_view(&wgpu::TextureViewDescriptor::default());

        let decoded_width = active_samples / 2;
        let decoded_texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("decoded_texture"),
            size: wgpu::Extent3d {
                width: decoded_width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8UnormSrgb,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                | wgpu::TextureUsages::TEXTURE_BINDING
                | wgpu::TextureUsages::COPY_SRC,
            // Rgba8Unorm is view-compatible with Rgba8UnormSrgb; declaring it
            // here is what lets `decoded_linear_view` below skip the sRGB
            // decode on read.
            view_formats: &[wgpu::TextureFormat::Rgba8Unorm],
        });
        let decoded_view = decoded_texture.create_view(&wgpu::TextureViewDescriptor::default());
        let decoded_linear_view = decoded_texture.create_view(&wgpu::TextureViewDescriptor {
            label: Some("decoded_linear_view"),
            format: Some(wgpu::TextureFormat::Rgba8Unorm),
            ..Default::default()
        });

        let encode_uniforms = build_encode_uniforms(active_samples, height, 0.0, self.phase_mode);
        let encode_uniform_buffer =
            self.device
                .create_buffer_init(&wgpu::util::BufferInitDescriptor {
                    label: Some("encode_uniform_buffer"),
                    contents: bytes_of(&encode_uniforms),
                    usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                });

        let decode_uniforms = build_decode_uniforms(active_samples, height, self.phase_mode);
        let decode_uniform_buffer =
            self.device
                .create_buffer_init(&wgpu::util::BufferInitDescriptor {
                    label: Some("decode_uniform_buffer"),
                    contents: bytes_of(&decode_uniforms),
                    usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                });

        // Placeholder - render() recomputes and overwrites this every frame
        // with the actual (line_width, block_height) for the current window
        // size before it's used.
        let resample_uniforms =
            build_resample_uniforms(decoded_width, height, decoded_width as f32, height as f32, 0.0);
        let resample_uniform_buffer =
            self.device
                .create_buffer_init(&wgpu::util::BufferInitDescriptor {
                    label: Some("resample_uniform_buffer"),
                    contents: bytes_of(&resample_uniforms),
                    usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                });

        let encode_bind_group = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("encode_bind_group"),
            layout: &self.post_bind_group_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&source_view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(match encode_mode {
                        uniforms::EncodeMode::Native => &self.mirror_sampler_nearest,
                        uniforms::EncodeMode::FixedGrid => &self.mirror_sampler_linear,
                    }),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: encode_uniform_buffer.as_entire_binding(),
                },
            ],
        });

        let decode_bind_group = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("decode_bind_group"),
            layout: &self.post_bind_group_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&composite_view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    // The FIR filter's taps must read exact, unfiltered
                    // composite samples - Nearest, not Linear.
                    resource: wgpu::BindingResource::Sampler(&self.mirror_sampler_nearest),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: decode_uniform_buffer.as_entire_binding(),
                },
            ],
        });

        let blit_bind_group = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("blit_bind_group"),
            layout: &self.blit_bind_group_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&decoded_view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(&self.sampler),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: resample_uniform_buffer.as_entire_binding(),
                },
            ],
        });

        self.image = Some(ImageResources {
            width,
            height,
            active_samples,
            source_path: path.clone(),
            encode_uniform_buffer,
            decode_uniform_buffer,
            resample_uniform_buffer,
            decoded_width,
            encode_bind_group,
            decode_bind_group,
            blit_bind_group,
            composite_view,
            decoded_view,
            decoded_linear_view,
            decoded_texture,
        });
    }

    /// (Re)creates the intermediate "hard scanline" texture (see
    /// LineTexture) if its dimensions don't already match. Must be called
    /// with no outstanding borrow of `self.image`/`self.line_texture`.
    fn ensure_line_texture(&mut self, width: u32, block_height: u32) {
        if let Some(existing) = &self.line_texture {
            if existing.width == width && existing.block_height == block_height {
                return;
            }
        }

        let texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("line_texture"),
            size: wgpu::Extent3d {
                width,
                height: block_height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8UnormSrgb,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                | wgpu::TextureUsages::TEXTURE_BINDING
                | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());

        let uniforms =
            build_resample_uniforms(width, block_height, width as f32, block_height as f32, 0.0);
        let uniform_buffer = self
            .device
            .create_buffer_init(&wgpu::util::BufferInitDescriptor {
                label: Some("vresample_uniform_buffer"),
                contents: bytes_of(&uniforms),
                usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            });

        let bind_group = self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("vresample_bind_group"),
            layout: &self.blit_bind_group_layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(&self.sampler),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: uniform_buffer.as_entire_binding(),
                },
            ],
        });

        self.line_texture = Some(LineTexture {
            width,
            block_height,
            view,
            texture,
            bind_group,
            uniform_buffer,
        });
    }

    /// Runs the full encode -> decode -> resample pipeline for the currently
    /// loaded image into `target_view`, at the given letterbox `viewport` and
    /// explicit `frame_phase` (0.0 or 1.0 — the two NTSC field phases).
    /// `target_is_capture` selects the Rgba8UnormSrgb-targeting pipeline
    /// variants (for the offscreen PNG-capture texture) instead of the ones
    /// built against the swapchain's own format.
    /// Panics if no image is loaded; callers must check first.
    fn draw_ntsc(
        &mut self,
        encoder: &mut wgpu::CommandEncoder,
        target_view: &wgpu::TextureView,
        viewport: (f32, f32, f32, f32),
        frame_phase: f32,
        target_is_capture: bool,
    ) {
        let image_height = self.image.as_ref().unwrap().height;
        let royale_mode = self.output_mode == OutputMode::Royale;

        // Below 1 output pixel per source scanline there's no discrete line
        // left to preserve - skip the hard-block/two-pass path and fall back
        // to a single smooth resample (both axes downscaling normally).
        // Irrelevant under crt-royale, which owns its own scaling.
        let use_two_pass = !royale_mode && viewport.3 / image_height as f32 >= 1.0;

        if use_two_pass {
            let line_width = (viewport.2.ceil() as u32).max(1);
            let block_factor = ((viewport.3 / image_height as f32).ceil() as u32).max(1);
            let block_height = image_height * block_factor;
            self.ensure_line_texture(line_width, block_height);
        }

        let image = self.image.as_ref().unwrap();
        let line_texture = if use_two_pass {
            self.line_texture.as_ref()
        } else {
            None
        };

        let encode_uniforms = build_encode_uniforms(
            image.active_samples,
            image.height,
            frame_phase,
            self.phase_mode,
        );
        self.queue.write_buffer(
            &image.encode_uniform_buffer,
            0,
            bytes_of(&encode_uniforms),
        );

        let decode_uniforms =
            build_decode_uniforms(image.active_samples, image.height, self.phase_mode);
        self.queue.write_buffer(
            &image.decode_uniform_buffer,
            0,
            bytes_of(&decode_uniforms),
        );

        if royale_mode {
            // The royale chain reads the decoded texture directly and needs no
            // resample uniforms.
        } else if let Some(line_texture) = line_texture {
            // Stage 1: decoded texture -> line_texture (horizontal Lanczos,
            // vertical hard row selection).
            let stage1_uniforms = build_resample_uniforms(
                image.decoded_width,
                image.height,
                line_texture.width as f32,
                line_texture.block_height as f32,
                // Renders the whole line texture, no viewport offset.
                0.0,
            );
            self.queue.write_buffer(
                &image.resample_uniform_buffer,
                0,
                bytes_of(&stage1_uniforms),
            );

            // Stage 2: line_texture -> target viewport (vertical Lanczos
            // downscale from block_height to the true target height).
            let stage2_uniforms = build_resample_uniforms(
                line_texture.width,
                line_texture.block_height,
                viewport.2,
                viewport.3,
                viewport.0,
            );
            self.queue.write_buffer(
                &line_texture.uniform_buffer,
                0,
                bytes_of(&stage2_uniforms),
            );
        } else {
            // Single smooth pass: decoded texture -> target viewport
            // directly (horizontal Lanczos + adaptive vertical Lanczos).
            let smooth_uniforms = build_resample_uniforms(
                image.decoded_width,
                image.height,
                viewport.2,
                viewport.3,
                viewport.0,
            );
            self.queue.write_buffer(
                &image.resample_uniform_buffer,
                0,
                bytes_of(&smooth_uniforms),
            );
        }

        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("encode_pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &image.composite_view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(&self.encode_pipeline);
            pass.set_bind_group(0, &image.encode_bind_group, &[]);
            pass.draw(0..3, 0..1);
        }

        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("decode_pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &image.decoded_view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(&self.decode_pipeline);
            pass.set_bind_group(0, &image.decode_bind_group, &[]);
            pass.draw(0..3, 0..1);
        }

        if royale_mode {
            self.royale.draw(
                &self.device,
                &self.queue,
                encoder,
                &image.decoded_linear_view,
                (image.decoded_width, image.height),
                image.width,
                target_view,
                viewport,
                target_is_capture,
            );
            return;
        }

        if let Some(line_texture) = line_texture {
            {
                let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("stage1_line_pass"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: &line_texture.view,
                        depth_slice: None,
                        resolve_target: None,
                        ops: wgpu::Operations {
                            load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                            store: wgpu::StoreOp::Store,
                        },
                    })],
                    depth_stencil_attachment: None,
                    timestamp_writes: None,
                    occlusion_query_set: None,
                });
                pass.set_pipeline(&self.blit_pipeline);
                pass.set_bind_group(0, &image.blit_bind_group, &[]);
                pass.draw(0..3, 0..1);
            }

            {
                let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("stage2_vresample_pass"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: target_view,
                        depth_slice: None,
                        resolve_target: None,
                        ops: wgpu::Operations {
                            load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                            store: wgpu::StoreOp::Store,
                        },
                    })],
                    depth_stencil_attachment: None,
                    timestamp_writes: None,
                    occlusion_query_set: None,
                });
                pass.set_pipeline(if target_is_capture {
                    &self.vresample_pipeline_capture
                } else {
                    &self.vresample_pipeline
                });
                pass.set_bind_group(0, &line_texture.bind_group, &[]);
                pass.set_viewport(viewport.0, viewport.1, viewport.2, viewport.3, 0.0, 1.0);
                pass.draw(0..3, 0..1);
            }
        } else {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("smooth_resample_pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: target_view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(if target_is_capture {
                &self.smooth_pipeline_capture
            } else {
                &self.smooth_pipeline
            });
            pass.set_bind_group(0, &image.blit_bind_group, &[]);
            pass.set_viewport(viewport.0, viewport.1, viewport.2, viewport.3, 0.0, 1.0);
            pass.draw(0..3, 0..1);
        }
    }

    fn render(&mut self) {
        let Some((image_width, image_height)) =
            self.image.as_ref().map(|i| (i.width, i.height))
        else {
            let Ok(surface_texture) = self.surface.get_current_texture() else {
                return;
            };
            let view = surface_texture
                .texture
                .create_view(&wgpu::TextureViewDescriptor::default());
            let mut encoder = self
                .device
                .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
            {
                let _pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("clear_pass"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: &view,
                        depth_slice: None,
                        resolve_target: None,
                        ops: wgpu::Operations {
                            load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                            store: wgpu::StoreOp::Store,
                        },
                    })],
                    depth_stencil_attachment: None,
                    timestamp_writes: None,
                    occlusion_query_set: None,
                });
            }
            self.queue.submit(Some(encoder.finish()));
            surface_texture.present();
            return;
        };

        let viewport = letterbox_viewport(
            self.surface_config.width,
            self.surface_config.height,
            image_width,
            image_height,
        );

        let surface_texture = match self.surface.get_current_texture() {
            Ok(t) => t,
            Err(_) => return,
        };
        let surface_view = surface_texture
            .texture
            .create_view(&wgpu::TextureViewDescriptor::default());

        let elapsed_ms = self.start_time.elapsed().as_secs_f64() * 1000.0;
        let frame_phase = uniforms::frame_phase_at(elapsed_ms);

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        self.draw_ntsc(&mut encoder, &surface_view, viewport, frame_phase, false);
        self.queue.submit(Some(encoder.finish()));
        surface_texture.present();
    }

    /// Renders the current image at both NTSC field phases (0.0 and 1.0), at
    /// Copies an Rgba8UnormSrgb texture back to the CPU and saves it as a PNG.
    /// Used by the F9 intermediate-stage debug dump.
    fn dump_texture_png(&self, texture: &wgpu::Texture, w: u32, h: u32, out_path: &PathBuf) {
        let unpadded_bytes_per_row = w * 4;
        let padded_bytes_per_row = unpadded_bytes_per_row.div_ceil(256) * 256;
        let output_buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("debug_dump_buffer"),
            size: (padded_bytes_per_row * h) as u64,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        encoder.copy_texture_to_buffer(
            wgpu::TexelCopyTextureInfo {
                texture,
                mip_level: 0,
                origin: wgpu::Origin3d::ZERO,
                aspect: wgpu::TextureAspect::All,
            },
            wgpu::TexelCopyBufferInfo {
                buffer: &output_buffer,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(padded_bytes_per_row),
                    rows_per_image: Some(h),
                },
            },
            wgpu::Extent3d {
                width: w,
                height: h,
                depth_or_array_layers: 1,
            },
        );
        self.queue.submit(Some(encoder.finish()));

        let slice = output_buffer.slice(..);
        let (tx, rx) = std::sync::mpsc::channel();
        slice.map_async(wgpu::MapMode::Read, move |r| {
            let _ = tx.send(r);
        });
        self.device
            .poll(wgpu::PollType::Wait {
                submission_index: None,
                timeout: None,
            })
            .unwrap();
        if !matches!(rx.recv(), Ok(Ok(()))) {
            eprintln!("dump: failed to map readback buffer for {}", out_path.display());
            return;
        }

        let data = slice.get_mapped_range();
        let mut pixels = vec![0u8; (w * h * 4) as usize];
        for row in 0..h {
            let src = (row * padded_bytes_per_row) as usize;
            let dst = (row * unpadded_bytes_per_row) as usize;
            pixels[dst..dst + unpadded_bytes_per_row as usize]
                .copy_from_slice(&data[src..src + unpadded_bytes_per_row as usize]);
        }
        drop(data);
        output_buffer.unmap();

        match image::RgbaImage::from_raw(w, h, pixels).map(|b| b.save(out_path)) {
            Some(Ok(())) => println!("dump: saved {} ({}x{})", out_path.display(), w, h),
            _ => eprintln!("dump: failed to save {}", out_path.display()),
        }
    }

    /// F9: renders one frame through the normal pipeline at the current window
    /// size, then dumps the two horizontal-resample intermediates so the stage
    /// that introduces a given artifact can be identified directly rather than
    /// inferred: `_decoded.png` (post-NTSC-decode, before any resampling) and
    /// `_line.png` (after stage-1 horizontal Lanczos, before vertical resample).
    fn dump_debug_stages(&mut self) {
        let Some((iw, ih, source_path)) = self
            .image
            .as_ref()
            .map(|i| (i.width, i.height, i.source_path.clone()))
        else {
            return;
        };

        // Run a normal frame so both intermediates hold current contents,
        // sized for the live window exactly as the on-screen path would.
        let viewport = letterbox_viewport(
            self.surface_config.width,
            self.surface_config.height,
            iw,
            ih,
        );
        let target = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("debug_dump_target"),
            size: wgpu::Extent3d {
                width: self.surface_config.width,
                height: self.surface_config.height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8UnormSrgb,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            view_formats: &[],
        });
        let view = target.create_view(&wgpu::TextureViewDescriptor::default());
        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
        self.draw_ntsc(&mut encoder, &view, viewport, 0.0, true);
        self.queue.submit(Some(encoder.finish()));

        let stem = source_path
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| "dump".to_string());

        println!(
            "dump: viewport = ({}, {}, {}, {})  image = {}x{}",
            viewport.0, viewport.1, viewport.2, viewport.3, iw, ih
        );

        if let Some(image) = self.image.as_ref() {
            let (w, h, tex) = (image.decoded_width, image.height, image.decoded_texture.clone());
            let mut p = source_path.clone();
            p.set_file_name(format!("{stem}_decoded.png"));
            self.dump_texture_png(&tex, w, h, &p);
        }
        if let Some(line) = self.line_texture.as_ref() {
            let (w, h, tex) = (line.width, line.block_height, line.texture.clone());
            let mut p = source_path.clone();
            p.set_file_name(format!("{stem}_line.png"));
            self.dump_texture_png(&tex, w, h, &p);
        }

        // With eleven chained royale passes, dumping every intermediate is the
        // only practical way to localise a bad port to a single pass.
        let royale_dumps: Vec<_> = self
            .royale
            .debug_targets()
            .map(|(name, tex, w, h)| (name, tex.clone(), w, h))
            .collect();
        for (name, tex, w, h) in royale_dumps {
            let mut p = source_path.clone();
            p.set_file_name(format!("{stem}_royale_{name}.png"));
            self.dump_texture_png(&tex, w, h, &p);
        }
    }

    /// the current window's letterboxed resolution, and saves each as a PNG
    /// next to the source image (`<name>_phase0.png` / `_phase1.png`).
    fn capture_phase_pngs(&mut self) {
        let Some((image_width, image_height, source_path)) = self
            .image
            .as_ref()
            .map(|i| (i.width, i.height, i.source_path.clone()))
        else {
            return;
        };

        let viewport = letterbox_viewport(
            self.surface_config.width,
            self.surface_config.height,
            image_width,
            image_height,
        );
        let capture_width = self.surface_config.width;
        let capture_height = self.surface_config.height;

        for (phase, suffix) in [(0.0_f32, "phase0"), (1.0_f32, "phase1")] {
            let texture = self.device.create_texture(&wgpu::TextureDescriptor {
                label: Some("capture_texture"),
                size: wgpu::Extent3d {
                    width: capture_width,
                    height: capture_height,
                    depth_or_array_layers: 1,
                },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rgba8UnormSrgb,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
                view_formats: &[],
            });
            let view = texture.create_view(&wgpu::TextureViewDescriptor::default());

            let mut encoder = self
                .device
                .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });
            self.draw_ntsc(&mut encoder, &view, viewport, phase, true);

            // Texture-to-buffer copies require each row padded to a multiple
            // of 256 bytes.
            let unpadded_bytes_per_row = capture_width * 4;
            let padded_bytes_per_row =
                unpadded_bytes_per_row.div_ceil(256) * 256;
            let buffer_size = (padded_bytes_per_row * capture_height) as u64;
            let output_buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("capture_readback_buffer"),
                size: buffer_size,
                usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
                mapped_at_creation: false,
            });

            encoder.copy_texture_to_buffer(
                wgpu::TexelCopyTextureInfo {
                    texture: &texture,
                    mip_level: 0,
                    origin: wgpu::Origin3d::ZERO,
                    aspect: wgpu::TextureAspect::All,
                },
                wgpu::TexelCopyBufferInfo {
                    buffer: &output_buffer,
                    layout: wgpu::TexelCopyBufferLayout {
                        offset: 0,
                        bytes_per_row: Some(padded_bytes_per_row),
                        rows_per_image: Some(capture_height),
                    },
                },
                wgpu::Extent3d {
                    width: capture_width,
                    height: capture_height,
                    depth_or_array_layers: 1,
                },
            );
            self.queue.submit(Some(encoder.finish()));

            let slice = output_buffer.slice(..);
            let (tx, rx) = std::sync::mpsc::channel();
            slice.map_async(wgpu::MapMode::Read, move |result| {
                let _ = tx.send(result);
            });
            self.device
                .poll(wgpu::PollType::Wait {
                    submission_index: None,
                    timeout: None,
                })
                .unwrap();
            match rx.recv() {
                Ok(Ok(())) => {}
                _ => {
                    eprintln!("capture: failed to map readback buffer");
                    continue;
                }
            }

            let data = slice.get_mapped_range();
            let mut pixels = vec![0u8; (capture_width * capture_height * 4) as usize];
            for row in 0..capture_height {
                let src_start = (row * padded_bytes_per_row) as usize;
                let src_end = src_start + unpadded_bytes_per_row as usize;
                let dst_start = (row * unpadded_bytes_per_row) as usize;
                let dst_end = dst_start + unpadded_bytes_per_row as usize;
                pixels[dst_start..dst_end].copy_from_slice(&data[src_start..src_end]);
            }
            drop(data);
            output_buffer.unmap();

            let Some(image_buf) =
                image::RgbaImage::from_raw(capture_width, capture_height, pixels)
            else {
                eprintln!("capture: failed to build image buffer");
                continue;
            };

            let mut out_path = source_path.clone();
            let stem = out_path
                .file_stem()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_else(|| "capture".to_string());
            out_path.set_file_name(format!("{stem}_{suffix}.png"));

            match image_buf.save(&out_path) {
                Ok(()) => println!("capture: saved {}", out_path.display()),
                Err(err) => eprintln!("capture: failed to save {:?}: {err}", out_path),
            }
        }
    }
}

fn letterbox_viewport(
    surface_width: u32,
    surface_height: u32,
    image_width: u32,
    image_height: u32,
) -> (f32, f32, f32, f32) {
    let surface_aspect = surface_width as f32 / surface_height as f32;
    let image_aspect = image_width as f32 / image_height as f32;

    if image_aspect > surface_aspect {
        let w = surface_width as f32;
        let h = w / image_aspect;
        (0.0, (surface_height as f32 - h) / 2.0, w, h)
    } else {
        let h = surface_height as f32;
        let w = h * image_aspect;
        ((surface_width as f32 - w) / 2.0, 0.0, w, h)
    }
}

fn create_post_pipeline(
    device: &wgpu::Device,
    label: &str,
    shader_src: &str,
    bind_group_layout: &wgpu::BindGroupLayout,
    color_format: wgpu::TextureFormat,
) -> wgpu::RenderPipeline {
    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some(label),
        source: wgpu::ShaderSource::Wgsl(shader_src.into()),
    });
    let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some(&format!("{label}_pipeline_layout")),
        bind_group_layouts: &[bind_group_layout],
        push_constant_ranges: &[],
    });
    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some(&format!("{label}_pipeline")),
        layout: Some(&pipeline_layout),
        vertex: wgpu::VertexState {
            module: &shader,
            entry_point: Some("vs_main"),
            buffers: &[],
            compilation_options: Default::default(),
        },
        fragment: Some(wgpu::FragmentState {
            module: &shader,
            entry_point: Some("fs_main"),
            targets: &[Some(wgpu::ColorTargetState {
                format: color_format,
                blend: None,
                write_mask: wgpu::ColorWrites::ALL,
            })],
            compilation_options: Default::default(),
        }),
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        multiview: None,
        cache: None,
    })
}

struct App {
    window: Option<Arc<Window>>,
    gpu: Option<Gpu>,
}

impl App {
    fn new() -> Self {
        Self {
            window: None,
            gpu: None,
        }
    }
}

impl ApplicationHandler for App {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if self.window.is_some() {
            return;
        }
        let window_attributes = Window::default_attributes()
            .with_title("NTSC Viewer - drop an image")
            .with_inner_size(winit::dpi::LogicalSize::new(960.0, 540.0));
        let window = Arc::new(event_loop.create_window(window_attributes).unwrap());
        let gpu = Gpu::new(window.clone());
        self.window = Some(window);
        self.gpu = Some(gpu);
    }

    fn window_event(
        &mut self,
        event_loop: &ActiveEventLoop,
        _window_id: WindowId,
        event: WindowEvent,
    ) {
        let (Some(window), Some(gpu)) = (&self.window, &mut self.gpu) else {
            return;
        };

        match event {
            WindowEvent::CloseRequested => event_loop.exit(),
            WindowEvent::Resized(size) => {
                gpu.resize(size.width, size.height);
            }
            WindowEvent::HoveredFile(_) => {
                window.set_title("NTSC Viewer - drop to load");
            }
            WindowEvent::HoveredFileCancelled => {
                window.set_title("NTSC Viewer - drop an image");
            }
            WindowEvent::DroppedFile(path) => {
                gpu.load_image(&path);
                window.set_title("NTSC Viewer");
                window.request_redraw();
            }
            WindowEvent::KeyboardInput {
                event:
                    KeyEvent {
                        physical_key: PhysicalKey::Code(KeyCode::F10),
                        state: ElementState::Pressed,
                        repeat: false,
                        ..
                    },
                ..
            } => {
                gpu.capture_phase_pngs();
            }
            WindowEvent::KeyboardInput {
                event:
                    KeyEvent {
                        physical_key: PhysicalKey::Code(KeyCode::F6),
                        state: ElementState::Pressed,
                        repeat: false,
                        ..
                    },
                ..
            } => {
                gpu.phase_mode = gpu.phase_mode.toggle_subcarrier();
                window.set_title(&format!("NTSC Viewer - {}", gpu.phase_mode.label()));
                window.request_redraw();
            }
            WindowEvent::KeyboardInput {
                event:
                    KeyEvent {
                        physical_key: PhysicalKey::Code(KeyCode::F7),
                        state: ElementState::Pressed,
                        repeat: false,
                        ..
                    },
                ..
            } => {
                gpu.output_mode = gpu.output_mode.next();
                window.set_title(&format!("NTSC Viewer - {}", gpu.output_mode.label()));
                window.request_redraw();
            }
            WindowEvent::KeyboardInput {
                event:
                    KeyEvent {
                        physical_key: PhysicalKey::Code(KeyCode::F8),
                        state: ElementState::Pressed,
                        repeat: false,
                        ..
                    },
                ..
            } => {
                gpu.phase_mode = gpu.phase_mode.toggle_field();
                window.set_title(&format!("NTSC Viewer - {}", gpu.phase_mode.label()));
                window.request_redraw();
            }
            WindowEvent::KeyboardInput {
                event:
                    KeyEvent {
                        physical_key: PhysicalKey::Code(KeyCode::F9),
                        state: ElementState::Pressed,
                        repeat: false,
                        ..
                    },
                ..
            } => {
                gpu.dump_debug_stages();
            }
            WindowEvent::RedrawRequested => {
                gpu.render();
                window.request_redraw();
            }
            _ => {}
        }
    }
}

/// A GUI-subsystem process gets no console of its own, so the dump/capture
/// messages would vanish when the viewer is started from a shell. Attaching to
/// the parent's console gives them somewhere to go; it fails harmlessly when
/// there is no parent console (launched from Explorer), which is exactly the
/// case where we want no console at all.
#[cfg(windows)]
fn attach_parent_console() {
    const ATTACH_PARENT_PROCESS: u32 = u32::MAX;

    #[link(name = "kernel32")]
    extern "system" {
        fn AttachConsole(dwProcessId: u32) -> i32;
    }

    unsafe {
        AttachConsole(ATTACH_PARENT_PROCESS);
    }
}

fn main() {
    #[cfg(windows)]
    attach_parent_console();

    let event_loop = EventLoop::new().unwrap();
    event_loop.set_control_flow(winit::event_loop::ControlFlow::Poll);
    let mut app = App::new();
    event_loop.run_app(&mut app).unwrap();
}
