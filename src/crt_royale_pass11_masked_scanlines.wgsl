// crt-royale pass 11 - horizontal scanline resample + halation + phosphor mask
// Reference: crt-reference/crt-royale-pass11-masked-scanlines-flattened.slang
// Alias: MASKED_SCANLINES   Target: viewport, Rgba8UnormSrgb
//
// The centrepiece. Reconstructs each scanline horizontally to viewport width,
// blends halation, and multiplies by the resized phosphor mask.
//
// tex0 = VERTICAL_SCANLINES (pass 5), linear
// tex1 = BLOOM_APPROX (pass 6) - only read by the fake-bloom path, which this
//        preset never enables; kept bound so the layout stays uniform
// tex2 = HALATION_BLUR (pass 8), linear
// tex3 = MASK_RESIZE (pass 10), nearest (filter_linear10 = false)
//
// This is the pass that replaces the old Lanczos resample chain, so its
// horizontal filter matters more here than it does upstream - see
// sample_single_scanline_horizontal() below.

/// The reference's `out float2 mask_tiles_per_screen` parameter.
struct MaskSamplingParameters {
    /// (start_uv, uv_size) of one resized tile within MASK_RESIZE.
    tile_start_uv_and_size: vec4<f32>,
    tiles_per_screen: vec2<f32>,
}

fn get_mask_sampling_parameters(
    mask_resize_texture_size: vec2<f32>,
    mask_resize_video_size: vec2<f32>,
    true_viewport_size: vec2<f32>,
) -> MaskSamplingParameters {
    // Only the sample-MASK_RESIZE branch is ported: sampling the original LUTs
    // needs the 512x512 "large" textures, which aren't shipped here.
    let mask_resize_tile_size =
        get_resized_mask_tile_size(true_viewport_size, mask_resize_video_size, false);
    let mask_tile_uv_size = mask_resize_tile_size / mask_resize_texture_size;
    // mask_start_texels is 0 for this preset (curvature runs after masking, so
    // no border texels are needed), which makes the start uv zero too.
    let skipped_tiles = mask_start_texels / mask_resize_tile_size;

    var out: MaskSamplingParameters;
    out.tile_start_uv_and_size = vec4<f32>(skipped_tiles * mask_tile_uv_size, mask_tile_uv_size);
    out.tiles_per_screen = true_viewport_size / mask_resize_tile_size;
    return out;
}

fn convert_phosphor_tile_uv_wrap_to_tex_uv(
    tile_uv_wrap: vec2<f32>,
    mask_tile_start_uv_and_size: vec4<f32>,
) -> vec2<f32> {
    // ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE: tile two tiles' worth flat, so
    // a bilinear tap near a tile edge still has a neighbour to read.
    let tile_uv = fract(tile_uv_wrap * 0.5) * 2.0;
    return mask_tile_start_uv_and_size.xy + tile_uv * mask_tile_start_uv_and_size.zw;
}

// ---------------------------------------------------------------------------
// Horizontal beam sampling (crt-royale/src/scanline-functions.h)
// ---------------------------------------------------------------------------

/// Four horizontally adjacent samples of one scanline, interpolated.
/// `beam_horiz_filter` 0 only needs the middle two.
fn get_scanline_color(
    scanline_uv: vec2<f32>,
    uv_step_x: vec2<f32>,
    weights: vec4<f32>,
) -> vec3<f32> {
    let color1 = textureSample(tex0, samp_linear, scanline_uv).rgb;
    let color2 = textureSample(tex0, samp_linear, scanline_uv + uv_step_x).rgb;
    var color0 = vec3<f32>(0.0);
    var color3 = vec3<f32>(0.0);
    if (global.beam_horiz_filter > 0.5) {
        color0 = textureSample(tex0, samp_linear, scanline_uv - uv_step_x).rgb;
        color3 = textureSample(tex0, samp_linear, scanline_uv + 2.0 * uv_step_x).rgb;
    }
    return get_interpolated_linear_color(color0, color1, color2, color3, weights);
}

/// Windowed-sinc reconstruction of one scanline, with the kernel width scaled
/// to the resampling ratio.
///
/// NOT from the reference - see the note in sample_single_scanline_horizontal().
/// The support of crt-royale's own filters is pinned at +/-2 input texels
/// regardless of scale, which is correct when upsampling and aliases when
/// downsampling. This widens with the ratio the way
/// gpu_renderer_ntsc_resample_smooth.wgsl already does, and uses Lanczos-3
/// rather than Lanczos-2, matching the reconstruction quality of the resample
/// chain this whole pass replaces.
fn sample_scanline_horizontal_lanczos3(
    tex_uv: vec2<f32>,
    tex_size: vec2<f32>,
    texture_size_inv: vec2<f32>,
) -> vec3<f32> {
    let lanczos_a = 3.0;
    // Input texels per output pixel. Below 1 (upsampling) the kernel stays at
    // its natural width; above 1 it widens so the filter still band-limits.
    let scale = max(tex_size.x / params.output_size.x, 1.0);
    let radius = lanczos_a * scale;

    let curr_texel_x = tex_uv.x * tex_size.x - 0.5;
    let first = floor(curr_texel_x - radius) + 1.0;
    // Both tex_size and output_size are uniforms, so the trip count is uniform
    // even though where the taps land isn't - which keeps the loop body's
    // control flow uniform. Capped so a pathological downscale can't spin.
    let taps = min(i32(ceil(2.0 * radius)) + 1, 48);

    var sum = vec3<f32>(0.0);
    var weight_total = 0.0;
    for (var t = 0; t < taps; t++) {
        let texel_x = first + f32(t);
        let d = abs(curr_texel_x - texel_x) / scale;
        // Weight, not a branch around the fetch: keeping the sample
        // unconditional is what lets this stay inside uniform control flow.
        var w = 0.0;
        if (d <= 1e-5) {
            w = 1.0;
        } else if (d < lanczos_a) {
            let px = pi * d;
            let pxa = px / lanczos_a;
            w = (sin(px) / px) * (sin(pxa) / pxa);
        }
        let uv = vec2<f32>((texel_x + 0.5) * texture_size_inv.x, tex_uv.y);
        // Explicit LOD 0: these targets are single-mip, so this is the same
        // fetch textureSample would do, without depending on derivatives.
        sum += textureSampleLevel(tex0, samp_linear, uv, 0.0).rgb * w;
        weight_total += w;
    }
    return max(sum / max(weight_total, 1e-5), vec3<f32>(0.0));
}

/// One scanline resampled horizontally to the output resolution.
///
/// `beam_horiz_filter` selects the kernel. 0/1/2 are the reference's own
/// (quilez / Gaussian / Lanczos2, all 4 taps at +/-2 input texels); 3 is the
/// ratio-adaptive Lanczos-3 above and is this port's default.
///
/// Two things about the reference are worth knowing here. Its default is 0 - a
/// 2-tap sharpened bilinear - which throws away most of the oversampled decoded
/// waveform the NTSC front end goes to some trouble to preserve. And its kernel
/// widths are measured in *input* texels, so on an oversampled input the
/// Gaussian beam-spot ends up narrower than intended in picture terms; hence the
/// oversample_x correction in the Gaussian branch.
fn sample_single_scanline_horizontal(
    tex_uv: vec2<f32>,
    tex_size: vec2<f32>,
    texture_size_inv: vec2<f32>,
) -> vec3<f32> {
    if (global.beam_horiz_filter > 2.5) {
        return sample_scanline_horizontal_lanczos3(tex_uv, tex_size, texture_size_inv);
    }

    let curr_texel = tex_uv * tex_size;
    let prev_texel = floor(curr_texel - vec2<f32>(under_half)) + vec2<f32>(0.5);
    let prev_texel_hor = vec2<f32>(prev_texel.x, curr_texel.y);
    let prev_texel_hor_uv = prev_texel_hor * texture_size_inv;
    let prev_dist = curr_texel.x - prev_texel_hor.x;
    let sample_dists = vec4<f32>(
        1.0 + prev_dist,
        prev_dist,
        1.0 - prev_dist,
        2.0 - prev_dist,
    );

    var weights: vec4<f32>;
    if (global.beam_horiz_filter < 0.5) {
        // Quilez: a smoothstep between the two nearest texels only.
        let x = sample_dists.y;
        let w2 = x * x * x * (x * (x * 6.0 - 15.0) + 10.0);
        weights = vec4<f32>(0.0, 1.0 - w2, w2, 0.0);
    } else if (global.beam_horiz_filter < 1.5) {
        // Gaussian beam spot. sigma is in input texels, so scale it by the
        // input's oversampling to keep the spot the width it claims to be
        // relative to the picture.
        let sigma = global.beam_horiz_sigma * params.oversample_x;
        let inner_denom_inv = 1.0 / (2.0 * sigma * sigma);
        weights = exp(-(sample_dists * sample_dists) * inner_denom_inv);
    } else {
        // Lanczos2.
        let pi_dists = fix_zero_vec4(sample_dists * pi);
        weights = 2.0 * sin(pi_dists) * sin(pi_dists * 0.5) / (pi_dists * pi_dists);
    }

    let final_weights = weights / dot(weights, vec4<f32>(1.0));
    let uv_step_x = vec2<f32>(texture_size_inv.x, 0.0);
    return get_scanline_color(prev_texel_hor_uv, uv_step_x, final_weights);
}

/// Per-channel horizontal sampling, so the three beams can be misconverged.
fn sample_rgb_scanline_horizontal(
    tex_uv: vec2<f32>,
    tex_size: vec2<f32>,
    texture_size_inv: vec2<f32>,
) -> vec3<f32> {
    if (!beam_misconvergence) {
        return sample_single_scanline_horizontal(tex_uv, tex_size, texture_size_inv);
    }
    let offset_u_rgb = get_convergence_offsets_x_vector() * texture_size_inv.xxx;
    let sample_r = sample_single_scanline_horizontal(
        tex_uv - vec2<f32>(offset_u_rgb.r, 0.0), tex_size, texture_size_inv);
    let sample_g = sample_single_scanline_horizontal(
        tex_uv - vec2<f32>(offset_u_rgb.g, 0.0), tex_size, texture_size_inv);
    let sample_b = sample_single_scanline_horizontal(
        tex_uv - vec2<f32>(offset_u_rgb.b, 0.0), tex_size, texture_size_inv);
    return vec3<f32>(sample_r.r, sample_g.g, sample_b.b);
}

// ---------------------------------------------------------------------------

struct Pass11Vert {
    @builtin(position) pos: vec4<f32>,
    @location(0) video_uv: vec2<f32>,
    @location(1) scanline_tex_uv: vec2<f32>,
    @location(2) halation_tex_uv: vec2<f32>,
    @location(3) @interpolate(flat) scanline_texture_size_inv: vec2<f32>,
    @location(4) @interpolate(flat) mask_tile_start_uv_and_size: vec4<f32>,
    @location(5) @interpolate(flat) mask_tiles_per_screen: vec2<f32>,
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> Pass11Vert {
    let base = fullscreen_vert(i);
    // video_size == texture_size for every FBO pass, so the reference's
    // per-texture uv rescalings are all identity here. They're kept as separate
    // varyings anyway to stay legible against the original.
    let video_uv = base.uv;

    let mask = get_mask_sampling_parameters(
        params.mask_resize_size.xy,
        params.mask_resize_size.xy,
        params.output_size.xy,
    );

    var out: Pass11Vert;
    out.pos = base.pos;
    out.video_uv = video_uv;
    out.scanline_texture_size_inv = params.vertical_scanlines_size.zw;
    out.scanline_tex_uv = video_uv;
    out.halation_tex_uv = video_uv;
    out.mask_tile_start_uv_and_size = mask.tile_start_uv_and_size;
    out.mask_tiles_per_screen = mask.tiles_per_screen;
    return out;
}

@fragment
fn fs_main(in: Pass11Vert) -> @location(0) vec4<f32> {
    let scanline_color_dim = sample_rgb_scanline_horizontal(
        in.scanline_tex_uv,
        params.vertical_scanlines_size.xy,
        in.scanline_texture_size_inv,
    );
    let auto_dim_factor = levels_autodim_temp;

    let tile_uv_wrap = in.video_uv * in.mask_tiles_per_screen;
    let mask_tex_uv =
        convert_phosphor_tile_uv_wrap_to_tex_uv(tile_uv_wrap, in.mask_tile_start_uv_and_size);
    let phosphor_mask_sample = textureSample(tex3, samp_nearest, mask_tex_uv).rgb;

    // Halation: electrons bouncing off the phosphor and landing elsewhere.
    // Desaturated, and dimmed to match the scanlines. halation_weight defaults
    // to 0, so this contributes nothing until it's turned up.
    let halation_color = textureSample(tex2, samp_linear, in.halation_tex_uv).rgb;
    let halation_intensity_dim = vec3<f32>(dot(halation_color, vec3<f32>(auto_dim_factor / 3.0)));
    let electron_intensity_dim =
        mix(scanline_color_dim, halation_intensity_dim, global.halation_weight);

    // PHOSPHOR_BLOOM_FAKE is never defined for this preset, so the entire
    // fake-bloom blend the reference carries here is dead: the output is just
    // the masked electron intensity. Pass 14 undoes the dimming.
    let pixel_color = electron_intensity_dim * phosphor_mask_sample;
    return vec4<f32>(pixel_color, 1.0);
}
