// crt-royale pass 13 - bloom blur, vertical
// Reference: crt-reference/crt-royale-pass13-bloom-vertical-flattened.slang
// Target: source size (viewport), Rgba8UnormSrgb
//
// First half of the separable bloom blur: a 17-tap fast Gaussian over
// BRIGHTPASS.
//
// tex0 = Source (pass 12 / BRIGHTPASS), linear.

struct Pass13Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) tex_uv: vec2<f32>,
    @location(1) @interpolate(flat) bloom_dxdy: vec2<f32>,
    @location(2) @interpolate(flat) bloom_sigma_runtime: f32,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass13Vert {
    let base = fullscreen_vert(i);
    let dxdy_scale = params.source_size.xy / params.output_size.xy;
    let dxdy = dxdy_scale * params.source_size.zw;

    var out: Pass13Vert;
    out.pos = base.pos;
    out.tex_uv = base.uv * 1.0001;
    // Vertical only.
    out.bloom_dxdy = vec2<f32>(0.0, dxdy.y);
    // The kernel is fixed at 17 taps, so this changes the falloff's shape
    // within that window rather than the blur's reach.
    out.bloom_sigma_runtime = get_bloom_sigma_runtime();
    return out;
}

@fragment
fn fs_main(in: Pass13Vert) -> @location(0) vec4<f32> {
    let bloom_sigma = get_final_bloom_sigma(in.bloom_sigma_runtime);
    return vec4<f32>(tex2Dblur17fast(in.tex_uv, in.bloom_dxdy, bloom_sigma), 1.0);
}
