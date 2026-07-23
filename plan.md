# Standalone NTSC Drag-and-Drop Image Viewer

## Context

`cpu-game`'s renderer (`src/renderer/scene_renderer.rs`) runs the 3D scene through a
three-stage composite-video post-process: **encode** (RGB → simulated NTSC composite
signal, `gpu_renderer_ntsc_encode.wgsl`) → **decode** (composite signal → filtered RGB,
`gpu_renderer_ntsc_decode.wgsl`) → **blit** (present to the swapchain,
`gpu_renderer_blit.wgsl`). The user wants to reuse just this post-process pipeline,
without any of the 3D/game code, in a tiny standalone desktop app: open a window, drag
an image file onto it, and see it rendered through the same NTSC shader chain at vsync.

This plan is written to be handed to a fresh agent working in a **different,
brand-new workspace/repo** - it does not touch `cpu-game` and needs no access to
this repo beyond copying three files out of it. Everything the agent needs (exact
struct layouts, shader bindings, wgpu setup code) is inlined below so it doesn't have
to re-derive anything from `cpu-game`'s source.

**How small will it be:** roughly **1 crate, 1 binary, ~300–400 lines of Rust in a
single `main.rs`** (or split into 2-3 small files), plus the 3 `.wgsl` files copied
verbatim (~200 lines total, unmodified). Dependencies are all things already vendored
in the source repo's lockfile (winit, wgpu, pollster, image, bytemuck) - no new/exotic
crates needed. A release build binary will be dominated by wgpu's backend size (a few
MB), same as any other wgpu app.

## What to copy from `cpu-game` verbatim

Copy these 3 files byte-for-byte into the new project's `src/shaders/` (or embed
inline) - **do not modify them**, they're self-contained fullscreen-triangle shaders
with no game-specific dependencies:

- `src/renderer/gpu_renderer_ntsc_encode.wgsl`
- `src/renderer/gpu_renderer_ntsc_decode.wgsl`
- `src/renderer/gpu_renderer_blit.wgsl`

Each shader takes bindings `@group(0) @binding(0) texture_2d<f32>`, `@binding(1)
sampler`, and (encode/decode only) `@binding(2) uniform buffer`, with `vs_main`
generating a fullscreen triangle from `@builtin(vertex_index)` (no vertex buffer
needed - draw with `pass.draw(0..3, 0..1)`), and `fs_main` writing `@location(0)
vec4<f32>`.

## Cargo.toml

```toml
[package]
name = "ntsc-viewer"
version = "0.1.0"
edition = "2021"

[dependencies]
winit = "0.30"
wgpu = "27"
pollster = "0.4"
image = "0.25"
bytemuck = { version = "1.24", features = ["derive"] }
```

(No `glam` needed - this app has no matrices/vectors beyond plain `[f32; N]` arrays.)

## Uniform structs (copy into `src/uniforms.rs`)

These mirror `src/renderer/uniforms.rs` exactly - field order/types/padding must match
the WGSL `EncodeUniforms`/`DecodeUniforms` structs bit-for-bit:

```rust
use bytemuck::{Pod, Zeroable};

pub const NTSC_PHASE_FLIP_HZ: f32 = 29.97002997;
pub const CHROMA_MOD_FREQ: f32 = 4.0 * std::f32::consts::PI / 15.0;
const COMPOSITE_MIX_ROW0: [f32; 4] = [1.0, 1.0, 1.0, 0.0];
const COMPOSITE_MIX_ROW1: [f32; 4] = [1.0, 2.0, 0.0, 0.0];
const COMPOSITE_MIX_ROW2: [f32; 4] = [1.0, 0.0, 2.0, 0.0];

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct NtscEncodeUniforms {
    source_size: [f32; 2],
    output_size: [f32; 2],
    frame_phase: f32,
    chroma_mod_freq: f32,
    _pad0: [f32; 2],
    mix_row0: [f32; 4],
    mix_row1: [f32; 4],
    mix_row2: [f32; 4],
}

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct NtscDecodeUniforms {
    source_size: [f32; 2],
    gamma_exp: f32,
    _pad0: f32,
}

pub fn build_encode_uniforms(w: u32, h: u32, elapsed_ms: f64) -> NtscEncodeUniforms {
    let elapsed_seconds = (elapsed_ms * 0.001) as f32;
    let frame_phase = (elapsed_seconds * NTSC_PHASE_FLIP_HZ).floor().rem_euclid(2.0);
    NtscEncodeUniforms {
        source_size: [w as f32, h as f32],
        output_size: [(w * 4) as f32, h as f32],
        frame_phase,
        chroma_mod_freq: CHROMA_MOD_FREQ,
        _pad0: [0.0; 2],
        mix_row0: COMPOSITE_MIX_ROW0,
        mix_row1: COMPOSITE_MIX_ROW1,
        mix_row2: COMPOSITE_MIX_ROW2,
    }
}

pub fn build_decode_uniforms(composite_w: u32, composite_h: u32) -> NtscDecodeUniforms {
    NtscDecodeUniforms {
        source_size: [composite_w as f32, composite_h as f32],
        gamma_exp: 1.5,
        _pad0: 0.0,
    }
}
```

`frame_phase` must be recomputed and rewritten to the encode uniform buffer **every
frame** (via `queue.write_buffer`) using a wall-clock elapsed timer - this is what
drives the NTSC dot-crawl/interlace flicker animation. Everything else in the uniforms
is static per image size.

## Texture size chain (must match, drives sampling correctness)

Given a source image of size `W × H`:

| Texture | Format | Size | Usage |
|---|---|---|---|
| source (uploaded image) | `Rgba8UnormSrgb` | `W × H` | `TEXTURE_BINDING \| COPY_DST` |
| composite (encode output) | `Rgba16Float` | `W*4 × H` | `RENDER_ATTACHMENT \| TEXTURE_BINDING` |
| decoded (decode output) | `Rgba8UnormSrgb` | `W*2 × H` | `RENDER_ATTACHMENT \| TEXTURE_BINDING` |
| swapchain surface | (see below) | window size | `RENDER_ATTACHMENT` |

Samplers for all of the above: `AddressMode::ClampToEdge` (u/v/w), `FilterMode::Nearest`
for mag/min/mipmap (matches `scene_sampler`/`composite_sampler` in the original).

## wgpu setup (copy pattern from `cpu-game`'s `src/app.rs::resumed`)

```rust
let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor {
    backends: wgpu::Backends::PRIMARY,
    ..Default::default()
});
let surface = instance.create_surface(window.clone()).unwrap();
let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
    power_preference: wgpu::PowerPreference::HighPerformance,
    compatible_surface: Some(&surface),
    force_fallback_adapter: false,
})).unwrap();
let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
    label: Some("ntsc_viewer_device"),
    required_features: wgpu::Features::empty(), // encode/decode/blit need no extra features
    required_limits: wgpu::Limits::default(),
    memory_hints: Default::default(),
    ..Default::default()
})).unwrap();
```

Surface config: pick first sRGB format from `surface.get_capabilities(&adapter).formats`
(fallback to `formats[0]`), `usage: RENDER_ATTACHMENT`, **`present_mode:
wgpu::PresentMode::AutoVsync`** (this is what satisfies "vsync framerate" - no manual
frame pacing needed), size = actual window inner size (unlike `cpu-game`, which pins
this to a fixed 640×480 scene resolution - here just track window size and
`surface.configure` on `WindowEvent::Resized`).

## Pipelines / bind group layouts

One shared `post_bind_group_layout` (binding 0 = filterable texture, fragment;
binding 1 = filtering sampler, fragment; binding 2 = uniform buffer,
vertex_fragment) is reused for **both** the encode and decode pipelines - this
exactly matches `scene_renderer.rs`'s `post_bind_group_layout`
(`scene_renderer.rs:414-445`). A separate, simpler `blit_bind_group_layout`
(just binding 0 texture + binding 1 sampler, no uniform) is used for the final blit
pipeline (`scene_renderer.rs:392-413`).

Pipeline color target formats: encode pipeline outputs `Rgba16Float`; decode pipeline
outputs `Rgba8UnormSrgb`; blit pipeline outputs the surface's format. All three use
`PrimitiveState::default()` (triangle list, no culling), no depth/stencil,
`MultisampleState::default()`, vertex state has `buffers: &[]` (fullscreen triangle is
built from `vertex_index` in the shader, no vertex buffer object needed).

## Drag-and-drop handling

Add a `WindowEvent::DroppedFile(path)` arm in the winit event loop (this doesn't exist
anywhere in `cpu-game` today - the app has no drag-and-drop code, so there's nothing to
diff against, just add it fresh). On drop:

1. `image::open(path)?.to_rgba8()` → get `(width, height)` and raw bytes.
2. If size differs from the currently loaded image, recreate the source texture and
   the composite/decoded intermediate textures + their bind groups at the new
   `W*4`/`W*2` sizes, and rebuild the encode/decode uniform buffers via
   `build_encode_uniforms`/`build_decode_uniforms`.
3. `queue.write_texture` the new RGBA bytes into the source texture
   (`bytes_per_row: Some(4 * width)`, `rows_per_image: Some(height)`), same pattern as
   `scene_renderer.rs:132-150`.
4. Store "have an image" state; until a file is dropped, `RedrawRequested` can just
   clear the surface to black (or show a "drop an image" placeholder - optional, skip
   if not wanted).

Optionally also handle `WindowEvent::HoveredFile`/`HoveredFileCancelled` to give visual
feedback (e.g. change window title), but this is not required for the core feature.

## Render loop

On every `WindowEvent::RedrawRequested` (request continuous redraws via
`window.request_redraw()` at the end of each redraw, standard winit vsync-driven loop
pattern):

1. Update `frame_phase` in the encode uniforms from elapsed wall-clock time;
   `queue.write_buffer` just that buffer.
2. Pass 1: encode pipeline, source texture → composite texture (`Rgba16Float`).
3. Pass 2: decode pipeline, composite texture → decoded texture (`Rgba8UnormSrgb`).
4. Pass 3: blit pipeline, decoded texture → swapchain surface texture view, each pass
   `pass.draw(0..3, 0..1)`.
5. `surface_texture.present()`.

If no image has been dropped yet, skip passes 1-3 and just clear the surface (or skip
`present` entirely and let the OS show a blank window).

## Verification

1. `cargo run` - a window opens.
2. Drag a `.png`/`.jpg` onto the window - it should render, wrapped in NTSC composite
   artifacts (dot crawl, chroma smearing) that visibly animate/shimmer even on a static
   image (from the `frame_phase` time-based flicker).
3. Resize the window - image should stay correctly scaled/aspect-correct (add basic
   letterboxing via viewport if desired - the original does this in
   `scene_renderer.rs` around the blit pass, but for a first pass simply stretching to
   fill the window is acceptable).
4. Drop a second, differently-sized image - intermediate textures/bind groups should
   be rebuilt without crashing.
5. Confirm frame pacing is capped to display refresh rate (no `MAX_FRAMES` runaway CPU
   spin) - this comes for free from `PresentMode::AutoVsync`.
