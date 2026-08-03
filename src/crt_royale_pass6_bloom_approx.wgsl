// crt-royale pass 6 - bloom approximation
// Reference: crt-reference/crt-royale-pass6-bloom-approx-flattened.slang
// Alias: BLOOM_APPROX   Target: absolute 320x240, Rgba8UnormSrgb
//
// A 4x4 Gaussian resize of ORIG_LINEARIZED - deliberately the unscanlined
// image, since blurring the scanlined one would moire. Blurring a fixed
// fraction of the screen at a fixed size is what makes the halation and bloom
// spread predictable regardless of source resolution.
//
// tex0 = Source (pass 5 / VERTICAL_SCANLINES) - not sampled, only its size is
//        used (the reference does the same)
// tex1 = ORIG_LINEARIZED (pass 4), linear
//
// 48 fetches: 16 per channel, because the convergence offsets are applied here
// once rather than three times at full resolution in every pass that reads
// BLOOM_APPROX.
//
// THREE DELIBERATE DEVIATIONS from the reference, all of them upstream slips
// rather than choices - revert these first if the bloom looks wrong:
//
//  1. The reference reads `sample2` at `dx` instead of `sample2_uv`, i.e. from
//     near the texture's top-left corner, while still weighting it as though it
//     came from the 4x4 box. Every other sample uses its own uv. Fixed here.
//  2. The reference #defines ORIG_LINEARIZED's texture/video size to
//     params.SourceSize, but Source is pass 5 (source width x *viewport*
//     height) while ORIG_LINEARIZED is pass 4 (source width x *source*
//     height). Their heights differ, so the texel snapping and dxdy came out
//     wrong vertically. This uses the real ORIG_LINEARIZED size.
//  3. estimated_viewport_size_x is guessed from geom_aspect_ratio; we know the
//     viewport exactly, so it's used directly (as in pass 9).

/// bloom_approx_filter = 2.0 upstream, which selects the 4x4 Gaussian resize.
/// The 3x3-blur and plain-bilinear branches are unreachable and not ported.
fn get_bloom_approx_sigma(output_size_x_runtime: f32, estimated_viewport_size_x: f32) -> f32 {
    let mask_num_triads_from_size =
        estimated_viewport_size_x / global.mask_triad_size_desired;
    let mask_num_triads_runtime = max(
        min_allowed_viewport_triads_x,
        mix(
            mask_num_triads_from_size,
            global.mask_num_triads_desired,
            global.mask_specify_num_triads,
        ),
    );
    // Work out the sigma that would blur a triad flat at the largest viewport
    // the fit covers, then scale it down to this pass's actual width.
    let asymptotic_triad_size = max_viewport_size_x / mask_num_triads_runtime;
    let asymptotic_sigma = get_min_sigma_to_blur_triad(asymptotic_triad_size, bloom_diff_thresh);
    let bloom_approx_sigma = asymptotic_sigma * output_size_x_runtime / max_viewport_size_x;
    // Fold in pass 5's vertical beam sigma, which has already blurred the image
    // this pass is approximating.
    return length(vec2<f32>(bloom_approx_sigma, global.beam_max_sigma));
}

/// True 4x4 Gaussian resize, weighting each sample by its distance in
/// *destination* pixels. Requires sigma < ~0.662 so the first sample outside the
/// box would have weighed less than 1/256 anyway.
fn tex2Dresize_gaussian4x4(
    tex_uv: vec2<f32>,
    dxdy: vec2<f32>,
    tex_size: vec2<f32>,
    texture_size_inv: vec2<f32>,
    tex_uv_to_pixel_scale: vec2<f32>,
    sigma: f32,
) -> vec3<f32> {
    let denom_inv = 0.5 / (sigma * sigma);

    // When upsizing, snap the sample grid to texels; when downsizing, centre it
    // on the output pixel instead.
    let curr_texel = tex_uv * tex_size;
    let prev_texel = floor(curr_texel - vec2<f32>(under_half)) + vec2<f32>(0.5);
    let prev_texel_uv = prev_texel * texture_size_inv;
    let snap = vec2<f32>(
        f32(dxdy.x <= texture_size_inv.x),
        f32(dxdy.y <= texture_size_inv.y),
    );
    let sample5_downsize_uv = tex_uv - 0.5 * dxdy;
    let sample5_uv = mix(sample5_downsize_uv, prev_texel_uv, snap);

    let dx = vec2<f32>(dxdy.x, 0.0);
    let sample0_uv = sample5_uv - dxdy;
    let sample10_uv = sample5_uv + dxdy;
    let sample15_uv = sample5_uv + 2.0 * dxdy;

    var uvs = array<vec2<f32>, 16>(
        sample0_uv,
        sample0_uv + dx,
        sample0_uv + 2.0 * dx,
        sample0_uv + 3.0 * dx,
        sample5_uv - dx,
        sample5_uv,
        sample5_uv + dx,
        sample5_uv + 2.0 * dx,
        sample10_uv - 2.0 * dx,
        sample10_uv - dx,
        sample10_uv,
        sample10_uv + dx,
        sample15_uv - 3.0 * dx,
        sample15_uv - 2.0 * dx,
        sample15_uv - dx,
        sample15_uv,
    );

    let dest_pixel = tex_uv * tex_uv_to_pixel_scale;
    var sum = vec3<f32>(0.0);
    var weight_sum = 0.0;
    for (var i = 0; i < 16; i++) {
        let uv = uvs[i];
        let offset = uv * tex_uv_to_pixel_scale - dest_pixel;
        let w = exp(-dot(offset, offset) * denom_inv);
        sum += w * textureSample(tex1, samp_linear, uv).rgb;
        weight_sum += w;
    }
    return sum / weight_sum;
}

struct Pass6Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) tex_uv: vec2<f32>,
    @location(1) @interpolate(flat) blur_dxdy: vec2<f32>,
    /// uv distance between same-field scanlines, for the convergence offsets.
    @location(2) @interpolate(flat) uv_scanline_step: vec2<f32>,
    @location(3) @interpolate(flat) texture_size_inv: vec2<f32>,
    @location(4) @interpolate(flat) tex_uv_to_pixel_scale: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass6Vert {
    let base = fullscreen_vert(i);
    let orig_size = params.orig_linearized_size.xy;
    let orig_size_inv = params.orig_linearized_size.zw;

    var out: Pass6Vert;
    out.pos = base.pos;
    out.tex_uv = base.uv;
    out.texture_size_inv = orig_size_inv;
    // For upsizing, snap to texels and sample the nearest 4 - hence the max().
    let dxdy_scale = max(orig_size / params.output_size.xy, vec2<f32>(1.0));
    out.blur_dxdy = dxdy_scale * orig_size_inv;
    out.tex_uv_to_pixel_scale = params.output_size.xy;

    // Detected again here so this pass can apply convergence offsets in units
    // of same-field scanlines.
    let y_step = 1.0 + f32(is_interlaced(orig_size.y));
    out.uv_scanline_step = vec2<f32>(1.0, y_step) * orig_size_inv;
    return out;
}

@fragment
fn fs_main(in: Pass6Vert) -> @location(0) vec4<f32> {
    let bloom_approx_sigma =
        get_bloom_approx_sigma(params.output_size.x, params.viewport_size.x);

    // beam_misconvergence is true upstream, so the three beams are resized
    // separately and recombined; the single-sample path is unreachable.
    let offsets_x = get_convergence_offsets_x_vector();
    let offsets_y = get_convergence_offsets_y_vector();
    let tex_uv_r = in.tex_uv - vec2<f32>(offsets_x.r, offsets_y.r) * in.uv_scanline_step;
    let tex_uv_g = in.tex_uv - vec2<f32>(offsets_x.g, offsets_y.g) * in.uv_scanline_step;
    let tex_uv_b = in.tex_uv - vec2<f32>(offsets_x.b, offsets_y.b) * in.uv_scanline_step;

    let orig_size = params.orig_linearized_size.xy;
    let color_r = tex2Dresize_gaussian4x4(
        tex_uv_r, in.blur_dxdy, orig_size, in.texture_size_inv,
        in.tex_uv_to_pixel_scale, bloom_approx_sigma);
    let color_g = tex2Dresize_gaussian4x4(
        tex_uv_g, in.blur_dxdy, orig_size, in.texture_size_inv,
        in.tex_uv_to_pixel_scale, bloom_approx_sigma);
    let color_b = tex2Dresize_gaussian4x4(
        tex_uv_b, in.blur_dxdy, orig_size, in.texture_size_inv,
        in.tex_uv_to_pixel_scale, bloom_approx_sigma);

    return vec4<f32>(color_r.r, color_g.g, color_b.b, 1.0);
}
