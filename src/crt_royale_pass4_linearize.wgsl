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
    /// Screen position for the border dim, un-nudged (see `tex_uv` below).
    /// This pass runs at 1:1 over the picture, so it matches the `video_uv`
    /// pass 15 - and previously pass 14 - would have used.
    @location(2) video_uv: vec2<f32>,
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
    out.video_uv = base.uv;
    return out;
}

/// The border vignette, moved here from pass 14 (where the reference's pass 15
/// puts it) so it dims the beam rather than the finished picture.
///
/// Applied at the end of the chain it was a plain multiply over an image whose
/// glow had already been computed at full strength, so it scaled the bloom's
/// amplitude while preserving its size and shape - which reads as black paint
/// over the edges rather than as light falling off. Everything downstream of
/// this pass is nonlinear in intensity: beam width and beam shape are power
/// laws of it (get_gaussian_sigma / get_generalized_gaussian_beta), and the
/// brightpass thresholds on it. Dimming here means the edges get a narrower,
/// sharper spot that blooms less, and lets glow from the bright interior spill
/// outward into the dark border. Reaching true black is now correct rather
/// than wrong: an unlit pixel drives no beam, so it emits nothing at all.
///
/// The falloff itself is unchanged - same get_border_dim_factor, same
/// border_size/darkness/compress - so this move is the only variable. The
/// aspect comes from viewport_size, which is what pass 14's output_size was.
fn border_dim(video_uv: vec2<f32>) -> f32 {
    let geom_aspect = get_aspect_vector(params.viewport_size.x / params.viewport_size.y);
    return get_border_dim_factor(video_uv, geom_aspect);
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
        return vec4<f32>(color * border_dim(in.video_uv), 1.0);
    }

    return vec4<f32>(tex2D_linearize(in.tex_uv) * border_dim(in.video_uv), 1.0);
}
