// crt-royale pass 7 - blur9fast, vertical
// Reference: crt-reference/crt-royale-pass7-blur9fast-vertical-flattened.slang
// Target: source size (320x240), Rgba8UnormSrgb
//
// First half of a separable 9-tap Gaussian, for halation and refractive
// diffusion. Basing it on BLOOM_APPROX keeps it small and fast, and blurring a
// constant fraction of the screen is arguably physically right if the viewport
// resolution tracks the simulated CRT's size.
//
// tex0 = Source (pass 6 / BLOOM_APPROX), linear.
//
// This is a generic library blur, not crt-royale-specific: upstream it binds
// only `mat4 MVP` and none of the crt-royale parameters. Here it just ignores
// RoyaleParams.

struct BlurVert {
    @builtin(position) pos: vec4<f32>,
    @location(0) tex_uv: vec2<f32>,
    @location(1) @interpolate(flat) blur_dxdy: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> BlurVert {
    let base = fullscreen_vert(i);
    // uv distance between output pixels. This runs at 1:1, so dxdy_scale is
    // (1, 1) and no mipmapped input is needed.
    let dxdy_scale = params.source_size.xy / params.output_size.xy;
    let dxdy = dxdy_scale * params.source_size.zw;

    var out: BlurVert;
    out.pos = base.pos;
    out.tex_uv = base.uv;
    // Vertical only.
    out.blur_dxdy = vec2<f32>(0.0, dxdy.y);
    return out;
}

@fragment
fn fs_main(in: BlurVert) -> @location(0) vec4<f32> {
    return vec4<f32>(tex2Dblur9fast(in.tex_uv, in.blur_dxdy, blur9_std_dev), 1.0);
}
