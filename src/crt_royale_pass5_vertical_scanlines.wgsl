// crt-royale pass 5 - vertical scanline resample / interlacing
// Reference: crt-reference/crt-royale-pass5-vertical-scanlines-flattened.slang
// Alias: VERTICAL_SCANLINES
// Target: (source width x viewport height), Rgba8UnormSrgb
//
// Resamples source scanlines to viewport height by convolving each output pixel
// with the generalized-Gaussian electron-beam profile. Width deliberately stays
// at the input's horizontal sample rate, so the oversampled decoded waveform
// survives intact for pass 11's horizontal reconstruction - this pass never
// touches x.
//
// tex0 = Source (pass 4 / ORIG_LINEARIZED), sampled nearest: filter_linear4 is
//        false upstream, and every read here lands on an exact texel centre
//        that get_last_scanline_uv() computed, so nearest is what's wanted.
//
// Splitting the vertical and horizontal beam convolutions across two passes is
// what makes this affordable: it turns vertical*horizontal samples into
// vertical+horizontal.

struct Pass5Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) tex_uv: vec2<f32>,
    /// uv size of one texel (x) and one scanline (y).
    @location(1) uv_step: vec2<f32>,
    /// (1, 1) progressive, (1, 2) interlaced.
    @location(2) @interpolate(flat) il_step_multiple: vec2<f32>,
    /// Height of an output pixel, in scanlines.
    @location(3) @interpolate(flat) pixel_height_in_scanlines: f32,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass5Vert {
    let base = fullscreen_vert(i);
    var out: Pass5Vert;
    out.pos = base.pos;
    out.tex_uv = base.uv * 1.00001;

    let y_step = 1.0 + f32(is_interlaced(params.source_size.y));
    let il_step_multiple = vec2<f32>(1.0, y_step);
    out.il_step_multiple = il_step_multiple;
    out.uv_step = il_step_multiple * params.source_size.zw;
    // Needed for the beam profile's 3-sample antialiasing: how much of the beam
    // one output pixel covers.
    out.pixel_height_in_scanlines =
        (params.source_size.y / params.output_size.y) / il_step_multiple.y;
    return out;
}

@fragment
fn fs_main(in: Pass5Vert) -> @location(0) vec4<f32> {
    let texture_size = params.source_size.xy;
    let texture_size_inv = params.source_size.zw;
    let ph = in.pixel_height_in_scanlines;

    // Scanlines are numbered 0-5 with the previous and next ones at 2 and 3.
    // At beam_num_scanlines = 3.0 only lines 2, 3 and one of 1/4 are gathered;
    // the reference's 4-, 5- and 6-scanline branches are unreachable and not
    // ported.
    let scanline = get_last_scanline_uv(
        in.tex_uv,
        texture_size,
        texture_size_inv,
        in.il_step_multiple,
        f32(params.frame_count),
    );

    let v_step = vec2<f32>(0.0, in.uv_step.y);
    let scanline2_color = textureSample(tex0, samp_nearest, scanline.uv).rgb;
    let scanline3_color = textureSample(tex0, samp_nearest, scanline.uv + v_step).rgb;

    // `dist` is in [0, 1], so rounding it picks whichever of the outer two
    // scanlines this sample sits nearer - only that one is worth gathering.
    let dist_round = round(scanline.dist);
    let sample_1or4_uv_off = mix(-v_step, 2.0 * v_step, vec2<f32>(dist_round));
    let scanline_outside_color =
        textureSample(tex0, samp_nearest, scanline.uv + sample_1or4_uv_off).rgb;

    // Vertical convergence offsets are in units of current-field scanlines.
    var dist2 = vec3<f32>(scanline.dist);
    if (beam_misconvergence) {
        dist2 = vec3<f32>(scanline.dist) - get_convergence_offsets_y_vector();
    }

    // Hoisted out of scanline_contrib() so the ranges are computed once per
    // pixel rather than once per scanline.
    let sigma_range =
        max(global.beam_max_sigma, global.beam_min_sigma) - global.beam_min_sigma;
    let shape_range =
        max(global.beam_max_shape, global.beam_min_shape) - global.beam_min_shape;

    let scanline2_contrib =
        scanline_contrib(dist2, scanline2_color, ph, sigma_range, shape_range);
    let scanline3_contrib = scanline_contrib(
        abs(vec3<f32>(1.0) - dist2),
        scanline3_color,
        ph,
        sigma_range,
        shape_range,
    );
    let dist1or4 = mix(dist2 + vec3<f32>(1.0), vec3<f32>(2.0) - dist2, vec3<f32>(dist_round));
    let scanline1or4_contrib =
        scanline_contrib(dist1or4, scanline_outside_color, ph, sigma_range, shape_range);

    let scanline_intensity = scanline2_contrib + scanline3_contrib + scanline1or4_contrib;

    // Dim to keep the beam profile's peak from clipping; pass 14 undoes it.
    return vec4<f32>(scanline_intensity * levels_autodim_temp, 1.0);
}
