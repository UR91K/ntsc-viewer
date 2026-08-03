// crt-royale pass 8 - blur9fast, horizontal
// Reference: crt-reference/crt-royale-pass8-blur9fast-horizontal-flattened.slang
// Alias: HALATION_BLUR   Target: source size (320x240), Rgba8UnormSrgb
//
// Second half of the separable blur started in pass 7. Feeds pass 11 (halation)
// and pass 14 (diffusion). A single-pass 9x9 blur would be about 1% slower.
//
// tex0 = Source (pass 7), linear.

struct BlurVert {
    @builtin(position) pos: vec4<f32>,
    @location(0) tex_uv: vec2<f32>,
    @location(1) @interpolate(flat) blur_dxdy: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> BlurVert {
    let base = fullscreen_vert(i);
    let dxdy_scale = params.source_size.xy / params.output_size.xy;
    let dxdy = dxdy_scale * params.source_size.zw;

    var out: BlurVert;
    out.pos = base.pos;
    out.tex_uv = base.uv;
    // Horizontal only.
    out.blur_dxdy = vec2<f32>(dxdy.x, 0.0);
    return out;
}

@fragment
fn fs_main(in: BlurVert) -> @location(0) vec4<f32> {
    return vec4<f32>(tex2Dblur9fast(in.tex_uv, in.blur_dxdy, blur9_std_dev), 1.0);
}
