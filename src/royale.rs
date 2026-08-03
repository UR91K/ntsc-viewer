//! The crt-royale display simulation, ported from the flattened reference
//! sources in `crt-reference/` (passes 4-14 of `crt-royale-ntsc-composite`).
//!
//! Runs after the NTSC decode pass and replaces the Lanczos resample chain
//! (`gpu_renderer_blit` / `_vresample` / `_resample_smooth`) when enabled: the
//! royale chain does its own scaling to the viewport, reconstructing scanlines
//! vertically (pass 5) and horizontally (pass 11) straight from the decoded
//! signal's native sample rate.
//!
//! Pass 15 (geometry/curvature/AA) is deliberately not ported, so pass 14 is
//! the final pass and writes to the swapchain.

use bytemuck::{Pod, Zeroable};
use wgpu::util::DeviceExt;

const COMMON_SHADER: &str = include_str!("crt_royale_common.wgsl");

/// The eleven pass sources, in chain order. Index `i` is crt-royale pass
/// `i + 4`.
const PASS_SHADERS: [&str; PASS_COUNT] = [
    include_str!("crt_royale_pass4_linearize.wgsl"),
    include_str!("crt_royale_pass5_vertical_scanlines.wgsl"),
    include_str!("crt_royale_pass6_bloom_approx.wgsl"),
    include_str!("crt_royale_pass7_blur9_vertical.wgsl"),
    include_str!("crt_royale_pass8_blur9_horizontal.wgsl"),
    include_str!("crt_royale_pass9_mask_resize_vertical.wgsl"),
    include_str!("crt_royale_pass10_mask_resize_horizontal.wgsl"),
    include_str!("crt_royale_pass11_masked_scanlines.wgsl"),
    include_str!("crt_royale_pass12_brightpass.wgsl"),
    include_str!("crt_royale_pass13_bloom_vertical.wgsl"),
    include_str!("crt_royale_pass14_bloom_reconstitute.wgsl"),
];

/// Human-readable pass names, used for labels and the F9 debug dump filenames.
pub const PASS_NAMES: [&str; PASS_COUNT] = [
    "pass4_linearize",
    "pass5_vertical_scanlines",
    "pass6_bloom_approx",
    "pass7_blur9_vertical",
    "pass8_blur9_horizontal",
    "pass9_mask_resize_vertical",
    "pass10_mask_resize_horizontal",
    "pass11_masked_scanlines",
    "pass12_brightpass",
    "pass13_bloom_vertical",
    "pass14_bloom_reconstitute",
];

pub const PASS_COUNT: usize = 11;
/// Chain index of the final pass, which renders to the caller's target rather
/// than to an owned texture.
const LAST: usize = PASS_COUNT - 1;

/// The 64x64 "small" slot-mask LUT. Passes 9/10 resize it; with
/// `mask_sample_mode_desired = 0` nothing ever reads the 512x512 "large"
/// variant, so it isn't embedded.
const MASK_LUT_SLOT_SMALL: &[u8] = include_bytes!(
    "../crt-reference/TileableLinearSlotMaskTall15Wide9And4d5Horizontal9d14VerticalSpacingResizeTo64.png"
);

/// The .slangp fixes pass 6 at an absolute size: low enough to blur
/// high-res/interlaced sources, high enough not to smear low-res ones.
const BLOOM_APPROX_SIZE: (u32, u32) = (320, 240);
/// `scale_y9` / `scale_x10` from the preset. Derived there from
/// `geom_max_aspect_ratio = 4/3` and a floor of 341.33 horizontal triads; the
/// comment in the .slangp insists it must be calculated that way, so it's a
/// constant here rather than something to tune.
const MASK_RESIZE_VIEWPORT_SCALE: f32 = 0.0625;
/// `mask_texture_small_size.x`, i.e. `scale_x9`.
const MASK_RESIZE_SRC_LUT_WIDTH: u32 = 64;

/// Wraps `pass_src` in the shared prelude. Used both by pipeline creation and
/// by `tests/shaders_validate.rs`, so validation sees what wgpu compiles.
pub fn royale_shader_source(pass_src: &str) -> String {
    format!("{COMMON_SHADER}\n{pass_src}")
}

/// Returns the pass sources paired with their names. Only `tests/` uses this -
/// it includes this file with `#[path]`, which compiles as its own crate, so
/// the binary sees it as dead.
#[allow(dead_code)]
pub fn pass_sources() -> impl Iterator<Item = (&'static str, &'static str)> {
    PASS_NAMES.into_iter().zip(PASS_SHADERS)
}

/// The subset of crt-royale's UBO that passes 4-14 reach. Mirrors
/// `RoyaleParams` in `crt_royale_common.wgsl` field for field; all members are
/// scalars so the offsets are unambiguous.
#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct RoyaleParams {
    pub crt_gamma: f32,
    pub lcd_gamma: f32,
    pub levels_contrast: f32,
    pub halation_weight: f32,
    pub diffusion_weight: f32,
    pub bloom_underestimate_levels: f32,
    pub bloom_excess: f32,
    pub beam_min_sigma: f32,
    pub beam_max_sigma: f32,
    pub beam_spot_power: f32,
    pub beam_min_shape: f32,
    pub beam_max_shape: f32,
    pub beam_shape_power: f32,
    pub beam_horiz_filter: f32,
    pub beam_horiz_sigma: f32,
    pub beam_horiz_linear_rgb_weight: f32,
    pub convergence_offset_x_r: f32,
    pub convergence_offset_x_g: f32,
    pub convergence_offset_x_b: f32,
    pub convergence_offset_y_r: f32,
    pub convergence_offset_y_g: f32,
    pub convergence_offset_y_b: f32,
    pub mask_type: f32,
    pub mask_sample_mode_desired: f32,
    pub mask_specify_num_triads: f32,
    pub mask_triad_size_desired: f32,
    pub mask_num_triads_desired: f32,
    pub interlace_bff: f32,
    pub interlace_1080i: f32,
    pub interlace_detect_toggle: f32,
    // Pass 15's border vignette. That pass isn't ported, but unlike its
    // curvature and antialiasing this part is on by default, so pass 14 applies
    // it as the last thing before the gamma encode.
    pub border_size: f32,
    pub border_darkness: f32,
    pub border_compress: f32,
    // WGSL rounds a uniform struct up to a 16-byte multiple; 33 floats is 132,
    // so pad to 144 explicitly rather than relying on the two sides agreeing
    // by accident.
    _pad: [f32; 3],
}

impl Default for RoyaleParams {
    /// Upstream defaults, from the `#pragma parameter` block at
    /// `crt-reference/crt-royale-pass4-linearize-flattened.slang:1395`, except
    /// where noted.
    fn default() -> Self {
        Self {
            crt_gamma: 2.5,
            lcd_gamma: 2.2,
            levels_contrast: 1.0,
            halation_weight: 0.0,
            diffusion_weight: 0.075,
            bloom_underestimate_levels: 0.8,
            bloom_excess: 0.0,
            beam_min_sigma: 0.02,
            beam_max_sigma: 0.3,
            beam_spot_power: 0.33,
            beam_min_shape: 2.0,
            beam_max_shape: 4.0,
            beam_shape_power: 0.25,
            // Upstream defaults this to 0.0 - the "quilez" branch, a 2-tap
            // sharpened bilinear that throws away most of the oversampled
            // decoded waveform this pipeline goes to some trouble to preserve.
            // 1.0 and 2.0 are its 4-tap Gaussian and Lanczos2. 3.0 is this
            // port's own ratio-adaptive Lanczos-3 (see pass 11), which matches
            // the reconstruction quality of the resample chain the royale path
            // replaces; set this to 2.0 to compare against the reference.
            beam_horiz_filter: 3.0,
            beam_horiz_sigma: 0.35,
            beam_horiz_linear_rgb_weight: 1.0,
            convergence_offset_x_r: 0.0,
            convergence_offset_x_g: 0.0,
            convergence_offset_x_b: 0.0,
            convergence_offset_y_r: 0.0,
            convergence_offset_y_g: 0.0,
            convergence_offset_y_b: 0.0,
            // 1.0 = slot mask. The grille and shadow LUTs aren't shipped here,
            // so this is fixed rather than tunable.
            mask_type: 1.0,
            mask_sample_mode_desired: 0.0,
            mask_specify_num_triads: 0.0,
            mask_triad_size_desired: 3.0,
            mask_num_triads_desired: 480.0,
            interlace_bff: 0.0,
            interlace_1080i: 0.0,
            interlace_detect_toggle: 1.0,
            border_size: 0.015,
            border_darkness: 2.0,
            border_compress: 2.5,
            _pad: [0.0; 3],
        }
    }
}

const _: () = assert!(std::mem::size_of::<RoyaleParams>() == 144);

/// RetroArch's per-pass push constants, as a uniform buffer. Each `[f32; 4]`
/// is `(w, h, 1/w, 1/h)` - the layout the reference sources index as
/// `params.SourceSize.xy` / `.zw`.
#[repr(C)]
#[derive(Clone, Copy, Default, Pod, Zeroable)]
struct PassSizes {
    source_size: [f32; 4],
    original_size: [f32; 4],
    output_size: [f32; 4],
    orig_linearized_size: [f32; 4],
    vertical_scanlines_size: [f32; 4],
    bloom_approx_size: [f32; 4],
    halation_blur_size: [f32; 4],
    mask_resize_size: [f32; 4],
    masked_scanlines_size: [f32; 4],
    brightpass_size: [f32; 4],
    viewport_size: [f32; 4],
    frame_count: u32,
    /// Decoded texels per original source pixel. The NTSC decode output is
    /// oversampled (2x in Native encode mode), and crt-royale measures its
    /// horizontal beam kernel in *input texels* - so a beam-spot width meant to
    /// span a source pixel would come out half as wide without this.
    oversample_x: f32,
    _pad: [u32; 2],
}

const _: () = assert!(std::mem::size_of::<PassSizes>() == 192);

fn size_vec4((w, h): (u32, u32)) -> [f32; 4] {
    let (w, h) = (w.max(1) as f32, h.max(1) as f32);
    [w, h, 1.0 / w, 1.0 / h]
}

/// Where a pass's input at a given texture slot comes from.
#[derive(Clone, Copy)]
enum Input {
    /// The NTSC decode output, read through a non-sRGB view.
    Decoded,
    /// The phosphor mask LUT.
    MaskLut,
    /// Another pass's target, by chain index.
    Pass(usize),
    /// Slot unused - gets the 1x1 dummy view.
    None,
}

/// Which texture lands in `tex0`..`tex3` for each pass. Slot 0 is the pass's
/// `Source` (or its single primary input); the pass files document the rest.
const PASS_INPUTS: [[Input; 4]; PASS_COUNT] = {
    use Input::*;
    [
        // 4: Source = the decoded NTSC signal
        [Decoded, None, None, None],
        // 5: Source = ORIG_LINEARIZED
        [Pass(0), None, None, None],
        // 6: Source = VERTICAL_SCANLINES, plus ORIG_LINEARIZED (what it
        //    actually blurs - the scanlined image would moire)
        [Pass(1), Pass(0), None, None],
        // 7: Source = BLOOM_APPROX
        [Pass(2), None, None, None],
        // 8: Source = pass 7
        [Pass(3), None, None, None],
        // 9: the mask LUT
        [MaskLut, None, None, None],
        // 10: Source = pass 9
        [Pass(5), None, None, None],
        // 11: VERTICAL_SCANLINES, BLOOM_APPROX, HALATION_BLUR, MASK_RESIZE
        [Pass(1), Pass(2), Pass(4), Pass(6)],
        // 12: MASKED_SCANLINES, BLOOM_APPROX
        [Pass(7), Pass(2), None, None],
        // 13: Source = BRIGHTPASS
        [Pass(8), None, None, None],
        // 14: Source = pass 13, plus HALATION_BLUR, BRIGHTPASS,
        //     MASKED_SCANLINES
        [Pass(9), Pass(4), Pass(8), Pass(7)],
    ]
};

/// Target format per pass. The preset's `srgb_framebuffer` flags become
/// `Rgba8UnormSrgb` so the hardware handles the linear<->sRGB conversion;
/// passes 9/10 are deliberately linear because the mask LUT already is.
fn pass_format(index: usize) -> wgpu::TextureFormat {
    match index {
        5 | 6 => wgpu::TextureFormat::Rgba8Unorm,
        _ => wgpu::TextureFormat::Rgba8UnormSrgb,
    }
}

struct PassPipeline {
    pipeline: wgpu::RenderPipeline,
    sizes_buffer: wgpu::Buffer,
}

/// Every render target the chain owns, sized for one (decoded size, viewport)
/// pairing. Pass 14 has no entry - it renders into the caller's view.
struct Targets {
    decoded_size: (u32, u32),
    viewport_size: (u32, u32),
    sizes: [(u32, u32); PASS_COUNT],
    textures: Vec<wgpu::Texture>,
    views: Vec<wgpu::TextureView>,
    bind_groups: Vec<wgpu::BindGroup>,
}

pub struct Royale {
    layout: wgpu::BindGroupLayout,
    params_buffer: wgpu::Buffer,
    passes: Vec<PassPipeline>,
    /// Pass 14 targets whatever the caller hands it, and a render pipeline's
    /// color format must match its attachment exactly, so the swapchain format
    /// and the F10 capture format each need their own pipeline - same shader,
    /// same layout. Mirrors `vresample_pipeline_capture` in main.rs.
    last_pass_capture: wgpu::RenderPipeline,
    mask_lut_view: wgpu::TextureView,
    dummy_view: wgpu::TextureView,
    samp_linear: wgpu::Sampler,
    samp_nearest: wgpu::Sampler,
    samp_repeat: wgpu::Sampler,
    targets: Option<Targets>,
    frame_count: u32,
}

impl Royale {
    pub fn new(
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        surface_format: wgpu::TextureFormat,
        capture_format: wgpu::TextureFormat,
    ) -> Self {
        let layout = create_bind_group_layout(device);

        let params_buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("royale_params_buffer"),
            contents: bytemuck::bytes_of(&RoyaleParams::default()),
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        });

        let passes = (0..PASS_COUNT)
            .map(|i| {
                let format = if i == LAST { surface_format } else { pass_format(i) };
                PassPipeline {
                    pipeline: create_pipeline(device, &layout, i, format),
                    sizes_buffer: device.create_buffer(&wgpu::BufferDescriptor {
                        label: Some(PASS_NAMES[i]),
                        size: std::mem::size_of::<PassSizes>() as u64,
                        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                        mapped_at_creation: false,
                    }),
                }
            })
            .collect();

        let last_pass_capture = create_pipeline(device, &layout, LAST, capture_format);

        Self {
            layout,
            params_buffer,
            passes,
            last_pass_capture,
            mask_lut_view: load_mask_lut(device, queue),
            dummy_view: create_dummy_texture(device),
            samp_linear: device.create_sampler(&wgpu::SamplerDescriptor {
                label: Some("royale_linear_clamp"),
                address_mode_u: wgpu::AddressMode::ClampToEdge,
                address_mode_v: wgpu::AddressMode::ClampToEdge,
                mag_filter: wgpu::FilterMode::Linear,
                min_filter: wgpu::FilterMode::Linear,
                ..Default::default()
            }),
            samp_nearest: device.create_sampler(&wgpu::SamplerDescriptor {
                label: Some("royale_nearest_clamp"),
                address_mode_u: wgpu::AddressMode::ClampToEdge,
                address_mode_v: wgpu::AddressMode::ClampToEdge,
                mag_filter: wgpu::FilterMode::Nearest,
                min_filter: wgpu::FilterMode::Nearest,
                ..Default::default()
            }),
            samp_repeat: device.create_sampler(&wgpu::SamplerDescriptor {
                label: Some("royale_linear_repeat"),
                address_mode_u: wgpu::AddressMode::Repeat,
                address_mode_v: wgpu::AddressMode::Repeat,
                mag_filter: wgpu::FilterMode::Linear,
                min_filter: wgpu::FilterMode::Linear,
                ..Default::default()
            }),
            targets: None,
            frame_count: 0,
        }
    }

    /// The size each pass renders at, following the .slangp's scale directives.
    fn pass_sizes(decoded: (u32, u32), viewport: (u32, u32)) -> [(u32, u32); PASS_COUNT] {
        let scaled = |v: u32| ((v as f32 * MASK_RESIZE_VIEWPORT_SCALE).round() as u32).max(1);
        let mask_h = scaled(viewport.1);
        [
            decoded,                                   // 4: scale_type source, 1.0
            (decoded.0, viewport.1),                   // 5: x source, y viewport
            BLOOM_APPROX_SIZE,                         // 6: absolute 320x240
            BLOOM_APPROX_SIZE,                         // 7: source
            BLOOM_APPROX_SIZE,                         // 8: source
            (MASK_RESIZE_SRC_LUT_WIDTH, mask_h),       // 9: x absolute 64, y viewport
            (scaled(viewport.0), mask_h),              // 10: x viewport, y source
            viewport,                                  // 11: viewport
            viewport,                                  // 12: viewport
            viewport,                                  // 13: source
            viewport,                                  // 14: viewport (-> target)
        ]
    }

    /// (Re)creates every owned target and bind group if the sizes it was built
    /// for no longer match.
    fn ensure_targets(
        &mut self,
        device: &wgpu::Device,
        decoded_view: &wgpu::TextureView,
        decoded_size: (u32, u32),
        viewport_size: (u32, u32),
    ) {
        if let Some(existing) = &self.targets {
            if existing.decoded_size == decoded_size && existing.viewport_size == viewport_size {
                return;
            }
        }

        let sizes = Self::pass_sizes(decoded_size, viewport_size);

        // Pass 14 renders to the caller's view, so it owns no texture; it still
        // gets an entry in these vectors (a 1x1 placeholder) to keep chain
        // indices and vector indices the same thing everywhere else.
        let mut textures = Vec::with_capacity(PASS_COUNT);
        let mut views = Vec::with_capacity(PASS_COUNT);
        for i in 0..PASS_COUNT {
            let (width, height) = if i == LAST { (1, 1) } else { sizes[i] };
            let texture = device.create_texture(&wgpu::TextureDescriptor {
                label: Some(PASS_NAMES[i]),
                size: wgpu::Extent3d {
                    width,
                    height,
                    depth_or_array_layers: 1,
                },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: pass_format(i),
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                    | wgpu::TextureUsages::TEXTURE_BINDING
                    | wgpu::TextureUsages::COPY_SRC,
                view_formats: &[],
            });
            views.push(texture.create_view(&wgpu::TextureViewDescriptor::default()));
            textures.push(texture);
        }

        let bind_groups = (0..PASS_COUNT)
            .map(|i| {
                let resolve = |input: Input| match input {
                    Input::Decoded => decoded_view,
                    Input::MaskLut => &self.mask_lut_view,
                    Input::Pass(p) => &views[p],
                    Input::None => &self.dummy_view,
                };
                let inputs = PASS_INPUTS[i];
                device.create_bind_group(&wgpu::BindGroupDescriptor {
                    label: Some(PASS_NAMES[i]),
                    layout: &self.layout,
                    entries: &[
                        wgpu::BindGroupEntry {
                            binding: 0,
                            resource: self.params_buffer.as_entire_binding(),
                        },
                        wgpu::BindGroupEntry {
                            binding: 1,
                            resource: self.passes[i].sizes_buffer.as_entire_binding(),
                        },
                        wgpu::BindGroupEntry {
                            binding: 2,
                            resource: wgpu::BindingResource::TextureView(resolve(inputs[0])),
                        },
                        wgpu::BindGroupEntry {
                            binding: 3,
                            resource: wgpu::BindingResource::TextureView(resolve(inputs[1])),
                        },
                        wgpu::BindGroupEntry {
                            binding: 4,
                            resource: wgpu::BindingResource::TextureView(resolve(inputs[2])),
                        },
                        wgpu::BindGroupEntry {
                            binding: 5,
                            resource: wgpu::BindingResource::TextureView(resolve(inputs[3])),
                        },
                        wgpu::BindGroupEntry {
                            binding: 8,
                            resource: wgpu::BindingResource::Sampler(&self.samp_linear),
                        },
                        wgpu::BindGroupEntry {
                            binding: 9,
                            resource: wgpu::BindingResource::Sampler(&self.samp_nearest),
                        },
                        wgpu::BindGroupEntry {
                            binding: 10,
                            resource: wgpu::BindingResource::Sampler(&self.samp_repeat),
                        },
                    ],
                })
            })
            .collect();

        self.targets = Some(Targets {
            decoded_size,
            viewport_size,
            sizes,
            textures,
            views,
            bind_groups,
        });
    }

    /// Runs passes 4-14. `decoded_view` must be a **non-sRGB** view of the NTSC
    /// decode output: pass 4 undoes CRT gamma with `pow(rgb, crt_gamma)`, which
    /// wants the display-referred value the decode pass wrote, not the
    /// linear-light one an sRGB view would hand back.
    ///
    /// `viewport` is the letterboxed rect in `target_view`, in the same
    /// (x, y, w, h) form `letterbox_viewport()` returns.
    pub fn draw(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        encoder: &mut wgpu::CommandEncoder,
        decoded_view: &wgpu::TextureView,
        decoded_size: (u32, u32),
        source_pixel_width: u32,
        target_view: &wgpu::TextureView,
        viewport: (f32, f32, f32, f32),
        target_is_capture: bool,
    ) {
        let viewport_size = (
            (viewport.2.ceil() as u32).max(1),
            (viewport.3.ceil() as u32).max(1),
        );
        self.ensure_targets(device, decoded_view, decoded_size, viewport_size);
        let targets = self.targets.as_ref().unwrap();

        // Every alias size is known up front, so fill them all for every pass
        // rather than tracking which pass reads which.
        let mut sizes = PassSizes {
            original_size: size_vec4(decoded_size),
            orig_linearized_size: size_vec4(targets.sizes[0]),
            vertical_scanlines_size: size_vec4(targets.sizes[1]),
            bloom_approx_size: size_vec4(targets.sizes[2]),
            halation_blur_size: size_vec4(targets.sizes[4]),
            mask_resize_size: size_vec4(targets.sizes[6]),
            masked_scanlines_size: size_vec4(targets.sizes[7]),
            brightpass_size: size_vec4(targets.sizes[8]),
            viewport_size: size_vec4(viewport_size),
            frame_count: self.frame_count,
            oversample_x: decoded_size.0 as f32 / source_pixel_width.max(1) as f32,
            ..Default::default()
        };

        for i in 0..PASS_COUNT {
            // A pass's `Source` is whatever sits in its slot-0 input.
            sizes.source_size = size_vec4(match PASS_INPUTS[i][0] {
                Input::Decoded => decoded_size,
                Input::MaskLut => (MASK_RESIZE_SRC_LUT_WIDTH, MASK_RESIZE_SRC_LUT_WIDTH),
                Input::Pass(p) => targets.sizes[p],
                Input::None => (1, 1),
            });
            sizes.output_size = size_vec4(targets.sizes[i]);
            queue.write_buffer(&self.passes[i].sizes_buffer, 0, bytemuck::bytes_of(&sizes));

            let is_last = i == LAST;
            let view = if is_last { target_view } else { &targets.views[i] };
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some(PASS_NAMES[i]),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        // Passes 9 and 10 `discard` the region past the two
                        // mask tiles they need, so their targets must be
                        // cleared for the untouched texels to be deterministic
                        // rather than whatever the last frame left.
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                timestamp_writes: None,
                occlusion_query_set: None,
            });
            pass.set_pipeline(if is_last && target_is_capture {
                &self.last_pass_capture
            } else {
                &self.passes[i].pipeline
            });
            pass.set_bind_group(0, &targets.bind_groups[i], &[]);
            if is_last {
                pass.set_viewport(viewport.0, viewport.1, viewport.2, viewport.3, 0.0, 1.0);
            }
            pass.draw(0..3, 0..1);
        }

        self.frame_count = self.frame_count.wrapping_add(1);
    }

    /// The owned intermediates, for the F9 debug dump. Pass 14 is excluded - it
    /// has no texture of its own.
    pub fn debug_targets(&self) -> impl Iterator<Item = (&'static str, &wgpu::Texture, u32, u32)> {
        self.targets.iter().flat_map(|targets| {
            (0..LAST).map(move |i| {
                let (w, h) = targets.sizes[i];
                (PASS_NAMES[i], &targets.textures[i], w, h)
            })
        })
    }
}

fn create_bind_group_layout(device: &wgpu::Device) -> wgpu::BindGroupLayout {
    let uniform = |binding: u32| wgpu::BindGroupLayoutEntry {
        binding,
        visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
        ty: wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Uniform,
            has_dynamic_offset: false,
            min_binding_size: None,
        },
        count: None,
    };
    let texture = |binding: u32| wgpu::BindGroupLayoutEntry {
        binding,
        visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
        ty: wgpu::BindingType::Texture {
            sample_type: wgpu::TextureSampleType::Float { filterable: true },
            view_dimension: wgpu::TextureViewDimension::D2,
            multisampled: false,
        },
        count: None,
    };
    let sampler = |binding: u32| wgpu::BindGroupLayoutEntry {
        binding,
        visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
        ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
        count: None,
    };

    // One layout for all eleven passes. wgpu allows entries a shader doesn't
    // reference, so passes that use fewer textures just bind the dummy view
    // into the spare slots - much less code than eleven bespoke layouts.
    device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: Some("royale_bind_group_layout"),
        entries: &[
            uniform(0),
            uniform(1),
            texture(2),
            texture(3),
            texture(4),
            texture(5),
            sampler(8),
            sampler(9),
            sampler(10),
        ],
    })
}

fn create_pipeline(
    device: &wgpu::Device,
    layout: &wgpu::BindGroupLayout,
    index: usize,
    color_format: wgpu::TextureFormat,
) -> wgpu::RenderPipeline {
    let name = PASS_NAMES[index];
    let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some(name),
        source: wgpu::ShaderSource::Wgsl(royale_shader_source(PASS_SHADERS[index]).into()),
    });
    let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: Some(&format!("royale_{name}_layout")),
        bind_group_layouts: &[layout],
        push_constant_ranges: &[],
    });
    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some(&format!("royale_{name}")),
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

fn load_mask_lut(device: &wgpu::Device, queue: &wgpu::Queue) -> wgpu::TextureView {
    // The LUT is embedded, so a decode failure is a build-time mistake rather
    // than anything a user can cause.
    let img = image::load_from_memory(MASK_LUT_SLOT_SMALL)
        .expect("embedded slot-mask LUT failed to decode")
        .to_rgba8();
    let (width, height) = img.dimensions();

    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("royale_mask_lut_slot_small"),
        size: wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        // The mask LUT is already linear - the .slangp turns sRGB off for the
        // passes that read it for exactly this reason.
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    queue.write_texture(
        wgpu::TexelCopyTextureInfo {
            texture: &texture,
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
    texture.create_view(&wgpu::TextureViewDescriptor::default())
}

/// A 1x1 view for texture slots a given pass doesn't use. Never sampled, but
/// the shared bind group layout still needs something bound there.
fn create_dummy_texture(device: &wgpu::Device) -> wgpu::TextureView {
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("royale_dummy"),
        size: wgpu::Extent3d {
            width: 1,
            height: 1,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING,
        view_formats: &[],
    });
    texture.create_view(&wgpu::TextureViewDescriptor::default())
}
