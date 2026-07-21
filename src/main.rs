mod uniforms;

use std::path::PathBuf;
use std::sync::Arc;
use std::time::Instant;

use bytemuck::bytes_of;
use uniforms::{build_decode_uniforms, build_encode_uniforms};
use wgpu::util::DeviceExt;
use winit::application::ApplicationHandler;
use winit::event::WindowEvent;
use winit::event_loop::{ActiveEventLoop, EventLoop};
use winit::window::{Window, WindowId};

const ENCODE_SHADER: &str = include_str!("gpu_renderer_ntsc_encode.wgsl");
const DECODE_SHADER: &str = include_str!("gpu_renderer_ntsc_decode.wgsl");
const BLIT_SHADER: &str = include_str!("gpu_renderer_blit.wgsl");

struct ImageResources {
    width: u32,
    height: u32,
    encode_uniform_buffer: wgpu::Buffer,
    encode_bind_group: wgpu::BindGroup,
    decode_bind_group: wgpu::BindGroup,
    blit_bind_group: wgpu::BindGroup,
    composite_view: wgpu::TextureView,
    decoded_view: wgpu::TextureView,
}

struct Gpu {
    device: wgpu::Device,
    queue: wgpu::Queue,
    surface: wgpu::Surface<'static>,
    surface_config: wgpu::SurfaceConfiguration,

    sampler: wgpu::Sampler,
    mirror_sampler: wgpu::Sampler,
    post_bind_group_layout: wgpu::BindGroupLayout,
    blit_bind_group_layout: wgpu::BindGroupLayout,
    encode_pipeline: wgpu::RenderPipeline,
    decode_pipeline: wgpu::RenderPipeline,
    blit_pipeline: wgpu::RenderPipeline,

    image: Option<ImageResources>,
    start_time: Instant,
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
        // The encode pass now resamples an arbitrary-width source image into a
        // fixed-density composite sample grid (COMPOSITE_ACTIVE_SAMPLES), so this
        // is a real resize rather than an exact 1:4 correspondence — linear
        // filtering avoids aliasing/blockiness for both up- and down-sampling.
        let mirror_sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("ntsc_viewer_mirror_sampler"),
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
            surface_format,
        );

        Self {
            device,
            queue,
            surface,
            surface_config,
            sampler,
            mirror_sampler,
            post_bind_group_layout,
            blit_bind_group_layout,
            encode_pipeline,
            decode_pipeline,
            blit_pipeline,
            image: None,
            start_time: Instant::now(),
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

        let composite_width = uniforms::composite_width_padded(width);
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

        let decoded_width = width * 2;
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
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            view_formats: &[],
        });
        let decoded_view = decoded_texture.create_view(&wgpu::TextureViewDescriptor::default());

        let encode_uniforms = build_encode_uniforms(width, height, 0.0);
        let encode_uniform_buffer =
            self.device
                .create_buffer_init(&wgpu::util::BufferInitDescriptor {
                    label: Some("encode_uniform_buffer"),
                    contents: bytes_of(&encode_uniforms),
                    usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                });

        let decode_uniforms = build_decode_uniforms(width, height);
        let decode_uniform_buffer =
            self.device
                .create_buffer_init(&wgpu::util::BufferInitDescriptor {
                    label: Some("decode_uniform_buffer"),
                    contents: bytes_of(&decode_uniforms),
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
                    resource: wgpu::BindingResource::Sampler(&self.mirror_sampler),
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
                    resource: wgpu::BindingResource::Sampler(&self.mirror_sampler),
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
            ],
        });

        self.image = Some(ImageResources {
            width,
            height,
            encode_uniform_buffer,
            encode_bind_group,
            decode_bind_group,
            blit_bind_group,
            composite_view,
            decoded_view,
        });
    }

    fn render(&mut self) {
        let Some(image) = &self.image else {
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

        let elapsed_ms = self.start_time.elapsed().as_secs_f64() * 1000.0;
        let encode_uniforms = build_encode_uniforms(image.width, image.height, elapsed_ms);
        self.queue.write_buffer(
            &image.encode_uniform_buffer,
            0,
            bytes_of(&encode_uniforms),
        );

        let surface_texture = match self.surface.get_current_texture() {
            Ok(t) => t,
            Err(_) => return,
        };
        let surface_view = surface_texture
            .texture
            .create_view(&wgpu::TextureViewDescriptor::default());

        let mut encoder = self
            .device
            .create_command_encoder(&wgpu::CommandEncoderDescriptor { label: None });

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

        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("blit_pass"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &surface_view,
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
            let (x, y, w, h) = letterbox_viewport(
                self.surface_config.width,
                self.surface_config.height,
                image.width,
                image.height,
            );
            pass.set_viewport(x, y, w, h, 0.0, 1.0);
            pass.draw(0..3, 0..1);
        }

        self.queue.submit(Some(encoder.finish()));
        surface_texture.present();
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
            .with_title("NTSC Viewer — drop an image")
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
                window.set_title("NTSC Viewer — drop to load");
            }
            WindowEvent::HoveredFileCancelled => {
                window.set_title("NTSC Viewer — drop an image");
            }
            WindowEvent::DroppedFile(path) => {
                gpu.load_image(&path);
                window.set_title("NTSC Viewer");
                window.request_redraw();
            }
            WindowEvent::RedrawRequested => {
                gpu.render();
                window.request_redraw();
            }
            _ => {}
        }
    }
}

fn main() {
    let event_loop = EventLoop::new().unwrap();
    event_loop.set_control_flow(winit::event_loop::ControlFlow::Poll);
    let mut app = App::new();
    event_loop.run_app(&mut app).unwrap();
}
