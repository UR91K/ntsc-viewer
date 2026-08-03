// crt-royale pass 4 - "first pass: linearize CRT gamma, bob interlaced fields"
// Reference: crt-reference/crt-royale-pass4-linearize-flattened.slang:1595
// Alias: ORIG_LINEARIZED   Target: source size, Rgba8UnormSrgb
//
// tex0 = Source (the NTSC decode output, read through a non-sRGB view so this
//        pass sees the display-referred values pow(rgb, crt_gamma) undoes).
//        Sampled linear, matching filter_linear on the pass upstream of this
//        one; every read lands on a texel centre at 1:1 scale anyway.
//
// Bobbing interlaced fields here is what lets the later passes blur without
// picking up comb artifacts.

// This pass is the only one where tex2D_linearize() actually does something:
// it's the only one that #defines FIRST_PASS. In passes 5-14 it's a plain
// fetch, so it isn't ported at all.
fn tex2D_linearize(uv: vec2<f32>) -> vec3<f32> {
    return pow(
        textureSample(tex0, samp_linear, uv).rgb,
        vec3<f32>(global.crt_gamma),
    );
}

struct Pass4Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) tex_uv: vec2<f32>,
    @location(1) uv_step: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass4Vert {
    let base = fullscreen_vert(i);
    var out: Pass4Vert;
    out.pos = base.pos;
    // The reference's TexCoord * 1.00001 nudge, which keeps samples off exact
    // texel boundaries.
    out.tex_uv = base.uv * 1.00001;
    out.uv_step = params.source_size.zw;
    return out;
}

@fragment
fn fs_main(in: Pass4Vert) -> @location(0) vec4<f32> {
    // The reference computes this in the vertex shader and passes it down as a
    // varying. Here it has to be recomputed per fragment: WGSL only permits
    // textureSample() in uniform control flow, and a value arriving through a
    // varying isn't uniform as far as the compiler is concerned - even a flat
    // one. Both inputs are uniforms, so the result is identical and the branch
    // below stays provably uniform.
    let interlaced = f32(is_interlaced(params.source_size.y));

    if (interlaced > 0.5) {
        // Sample this line and the average of its neighbours, then pick
        // whichever applies to the field this line belongs to.
        let v_step = vec2<f32>(0.0, in.uv_step.y);
        let curr_line = tex2D_linearize(in.tex_uv);
        let last_line = tex2D_linearize(in.tex_uv - v_step);
        let next_line = tex2D_linearize(in.tex_uv + v_step);
        let interpolated_line = 0.5 * (last_line + next_line);

        let modulus = interlaced + 1.0;
        let field_offset = gmod(f32(params.frame_count) + global.interlace_bff, modulus);
        let curr_line_texel = in.tex_uv.y * params.source_size.y;
        let line_num_last = floor(curr_line_texel - under_half);
        let wrong_field = gmod(line_num_last + field_offset, modulus);
        let color = mix(curr_line, interpolated_line, vec3<f32>(wrong_field));
        return vec4<f32>(color, 1.0);
    }

    return vec4<f32>(tex2D_linearize(in.tex_uv), 1.0);
}
