// Shared prelude for every ported crt-royale pass (4-14).
//
// WGSL has no #include, so `royale::royale_shader_source()` concatenates this
// file in front of each pass source before handing it to wgpu. Anything more
// than one pass needs lives here; anything pass-specific stays in the pass
// file. `tests/shaders_validate.rs` goes through the same function, so what
// naga validates is exactly what wgpu compiles.
//
// Naming follows the reference .slang sources (`crt-reference/*.slang`) rather
// than this repo's usual style: keeping `get_last_scanline_uv`,
// `beam_min_sigma` etc. verbatim is what makes a 4,700-line port reviewable
// against its original.

// ---------------------------------------------------------------------------
// Bindings (shared layout across all passes - see royale.rs)
// ---------------------------------------------------------------------------
//
// One layout serves every pass: unused texture slots are filled with a 1x1
// dummy view, and each pass reads whichever of the three samplers matches the
// `filter_linear`/`wrap_mode` its .slangp entry asks for. wgpu permits layout
// entries a shader doesn't reference, so this costs nothing but saves eleven
// near-identical layout declarations.

// The subset of crt-royale's ~45-member UBO that passes 4-14 actually reach.
// Members are scalars in declaration order so the Rust side (royale.rs) can
// mirror them field-for-field; defaults come from the `#pragma parameter`
// block at crt-royale-pass4-linearize-flattened.slang:1395.
struct RoyaleParams {
    crt_gamma: f32,
    lcd_gamma: f32,
    levels_contrast: f32,
    halation_weight: f32,
    diffusion_weight: f32,
    bloom_underestimate_levels: f32,
    bloom_excess: f32,
    beam_min_sigma: f32,
    beam_max_sigma: f32,
    beam_spot_power: f32,
    beam_min_shape: f32,
    beam_max_shape: f32,
    beam_shape_power: f32,
    beam_horiz_filter: f32,
    beam_horiz_sigma: f32,
    beam_horiz_linear_rgb_weight: f32,
    convergence_offset_x_r: f32,
    convergence_offset_x_g: f32,
    convergence_offset_x_b: f32,
    convergence_offset_y_r: f32,
    convergence_offset_y_g: f32,
    convergence_offset_y_b: f32,
    mask_type: f32,
    mask_sample_mode_desired: f32,
    mask_specify_num_triads: f32,
    mask_triad_size_desired: f32,
    mask_num_triads_desired: f32,
    interlace_bff: f32,
    interlace_1080i: f32,
    interlace_detect_toggle: f32,
    border_size: f32,
    border_darkness: f32,
    border_compress: f32,
};

// RetroArch's per-pass push constants, as a UBO. Each vec4 is
// (w, h, 1/w, 1/h), matching `params.SourceSize` and friends. Every alias size
// is filled for every pass rather than tracking which pass needs which -
// they're all known by the time the chain runs.
struct PassSizes {
    source_size: vec4<f32>,
    original_size: vec4<f32>,
    output_size: vec4<f32>,
    orig_linearized_size: vec4<f32>,
    vertical_scanlines_size: vec4<f32>,
    bloom_approx_size: vec4<f32>,
    halation_blur_size: vec4<f32>,
    mask_resize_size: vec4<f32>,
    masked_scanlines_size: vec4<f32>,
    brightpass_size: vec4<f32>,
    /// The true letterboxed viewport, which RetroArch doesn't hand to a pass -
    /// the reference reconstructs an estimate from its own output size and
    /// geom_aspect_ratio instead. We know it exactly, so passes that need it
    /// use this and skip the guesswork (see pass 9).
    viewport_size: vec4<f32>,
    frame_count: u32,
    /// Decoded texels per original source pixel - see royale.rs.
    oversample_x: f32,
    _pad0: u32,
    _pad1: u32,
};

@group(0) @binding(0) var<uniform> global: RoyaleParams;
@group(0) @binding(1) var<uniform> params: PassSizes;

// Input textures. Slot 0 is the pass's `Source` (or its single primary input);
// slots 1-3 carry the extra aliases a pass binds. royale.rs documents which
// alias lands in which slot per pass.
@group(0) @binding(2) var tex0: texture_2d<f32>;
@group(0) @binding(3) var tex1: texture_2d<f32>;
@group(0) @binding(4) var tex2: texture_2d<f32>;
@group(0) @binding(5) var tex3: texture_2d<f32>;

@group(0) @binding(8) var samp_linear: sampler;
@group(0) @binding(9) var samp_nearest: sampler;
// Only the phosphor mask LUT uses this: its .slangp entry sets
// wrap_mode = "repeat", which the sinc-resize passes rely on at tile edges
// even though they compute tiling with fract() themselves.
@group(0) @binding(10) var samp_repeat: sampler;

// ---------------------------------------------------------------------------
// compat_macros.inc / derived-settings-and-constants.h equivalents
// ---------------------------------------------------------------------------

const pi: f32 = 3.141592653589;
// crt-royale samples "just less than half a texel" to stay on the correct side
// of a texel boundary under bilinear filtering.
const under_half: f32 = 0.4995;

// FIX_ZERO(c) - nudges a value away from exactly zero so it can be divided by.
fn fix_zero(c: f32) -> f32 {
    return max(abs(c), 0.0000152587890625);
}

fn fix_zero_vec4(c: vec4<f32>) -> vec4<f32> {
    return max(abs(c), vec4<f32>(0.0000152587890625));
}

// GLSL `mod` (floored), which is what the reference's `fmod` macro remaps to.
// NOT WGSL's `%`, which truncates like HLSL's real fmod and disagrees for
// negative operands.
fn gmod(x: f32, y: f32) -> f32 {
    return x - y * floor(x / y);
}

fn gmod_vec2(x: vec2<f32>, y: vec2<f32>) -> vec2<f32> {
    return x - y * floor(x / y);
}

// ---------------------------------------------------------------------------
// Fullscreen triangle
// ---------------------------------------------------------------------------

struct BasicVert {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
}

// Same oversized-triangle trick the existing NTSC passes use
// (gpu_renderer_blit.wgsl:28): three vertices, no vertex buffer,
// drawn with `pass.draw(0..3, 0..1)`.
fn fullscreen_vert(i: u32) -> BasicVert {
    var xy = array<vec2<f32>, 3>(
        vec2(-1.0, -1.0),
        vec2(3.0, -1.0),
        vec2(-1.0, 3.0),
    );
    var uv = array<vec2<f32>, 3>(
        vec2(0.0, 1.0),
        vec2(2.0, 1.0),
        vec2(0.0, -1.0),
    );

    var out: BasicVert;
    out.pos = vec4(xy[i], 0.0, 1.0);
    out.uv = uv[i];
    return out;
}

// ---------------------------------------------------------------------------
// bind-shader-params.h accessors
// ---------------------------------------------------------------------------

fn get_convergence_offsets_x_vector() -> vec3<f32> {
    return vec3<f32>(
        global.convergence_offset_x_r,
        global.convergence_offset_x_g,
        global.convergence_offset_x_b,
    );
}

fn get_convergence_offsets_y_vector() -> vec3<f32> {
    return vec3<f32>(
        global.convergence_offset_y_r,
        global.convergence_offset_y_g,
        global.convergence_offset_y_b,
    );
}

// ---------------------------------------------------------------------------
// crt-royale/src/geometry-functions.h (the border vignette only)
// ---------------------------------------------------------------------------
//
// The rest of pass 15 - screen curvature, the 12-tap antialiasing that only
// matters once curvature or overscan breaks the 1:1 pixel/texel mapping - isn't
// ported. The border dim is, because it's the one part of that pass that's on
// at crt-royale's defaults. Pass 4 applies it - at the head of the chain
// rather than the tail, so it dims the beam and not the finished picture.

/// The widest aspect ratio the geometry code will honour.
const geom_max_aspect_ratio: f32 = 4.0 / 3.0;

/// Normalised aspect vector. Used to measure the border band in consistent
/// units on both axes, so it isn't wider horizontally than vertically.
fn get_aspect_vector(geom_aspect_ratio: f32) -> vec2<f32> {
    return normalize(vec2<f32>(min(geom_aspect_ratio, geom_max_aspect_ratio), 1.0));
}

/// Brightness multiplier for the darkened band at the screen edges: 1.0
/// everywhere except within `border_size` of an edge.
fn get_border_dim_factor(video_uv: vec2<f32>, geom_aspect: vec2<f32>) -> f32 {
    let edge_dists = min(video_uv, vec2<f32>(1.0) - video_uv) * geom_aspect;
    let border_penetration =
        max(vec2<f32>(global.border_size) - edge_dists, vec2<f32>(0.0));

    // The reference declares this const and then reassigns it, which only
    // compiles because its `const` macro expands to nothing - hence `var`. The
    // guard matters: at border_size == 0 the division is 0/0.
    var penetration_ratio = length(border_penetration) / global.border_size;
    if (global.border_size == 0.0) {
        penetration_ratio = 0.0;
    }

    let border_escape_ratio = max(1.0 - penetration_ratio, 0.0);
    // border_compress scales the falloff up before the clamp below, which
    // squeezes the whole gradient into the outermost part of the band and
    // leaves the interior untouched at exactly 1.0.
    let border_dim_factor = pow(border_escape_ratio, global.border_darkness)
        * max(1.0, global.border_compress);
    return min(border_dim_factor, 1.0);
}

// ---------------------------------------------------------------------------
// user-settings.h compile-time settings
// ---------------------------------------------------------------------------
//
// These are `static const` upstream, not runtime parameters, so every branch
// they select was already resolved when the reference sources were flattened.
// They're kept as named constants where the code still reads them, and the
// branches they kill are dropped with a note at the site.

/// Number of scanlines each output pixel gathers. At 3.0 only the
/// `> 2.5` branch of pass 5's four-way split is reachable.
const beam_num_scanlines: f32 = 3.0;
/// Per-channel vertical/horizontal convergence offsets are applied.
const beam_misconvergence: bool = true;
/// Pass 5 dims its output by this to leave headroom for the beam profile's
/// peak, and pass 14 undoes it.
const levels_autodim_temp: f32 = 0.5;

// ---------------------------------------------------------------------------
// include/special-functions.h
// ---------------------------------------------------------------------------

/// Lanczos approximation of the gamma function, as `gamma(s)/s` given
/// `s_inv = 1/s`. Only the vec3 overload is reachable in passes 4-14.
fn gamma_impl_vec3(s: vec3<f32>, s_inv: vec3<f32>) -> vec3<f32> {
    let g = vec3<f32>(1.12906830989);
    let c0 = vec3<f32>(0.8109119309638332633713423362694399653724431);
    let c1 = vec3<f32>(0.4808354605142681877121661197951496120000040);
    let e = vec3<f32>(2.71828182845904523536028747135266249775724709);
    let sph = s + vec3<f32>(0.5);
    let lanczos_sum = c0 + c1 / (s + vec3<f32>(1.0));
    let base = (sph + g) / e;
    return (pow(base, sph) * lanczos_sum) * s_inv;
}

// The erf6/erft and incomplete-gamma (ligamma/uigamma) approximations that
// share this header are only called by the *integral* beam-profile variants,
// which `beam_antialias_level = 1.0` makes unreachable - see scanline_contrib()
// below. They aren't ported.

// ---------------------------------------------------------------------------
// crt-royale/src/scanline-functions.h
// ---------------------------------------------------------------------------

fn is_interlaced(num_lines: f32) -> bool {
    if (global.interlace_detect_toggle < 0.5) {
        return false;
    }
    let sd_interlace = (num_lines > 288.5) && (num_lines < 576.5);
    let hd_interlace = (global.interlace_1080i > 0.5)
        && (num_lines > 1079.5)
        && (num_lines < 1080.5);
    return sd_interlace || hd_interlace;
}

// Replaces the reference's `out float dist` parameter, which WGSL has no
// equivalent for.
struct ScanlineUv {
    uv: vec2<f32>,
    /// Distance from that scanline to this sample, in scanlines.
    dist: f32,
}

/// uv of the previous scanline in the current field, plus how far this sample
/// sits from it.
fn get_last_scanline_uv(
    tex_uv: vec2<f32>,
    tex_size: vec2<f32>,
    texture_size_inv: vec2<f32>,
    il_step_multiple: vec2<f32>,
    frame_count: f32,
) -> ScanlineUv {
    let field_offset = floor(il_step_multiple.y * 0.75)
        * gmod(frame_count + global.interlace_bff, 2.0);
    let curr_texel = tex_uv * tex_size;
    let prev_texel_num = floor(curr_texel - vec2<f32>(under_half));
    let wrong_field = gmod(prev_texel_num.y + field_offset, il_step_multiple.y);
    let scanline_texel_num = prev_texel_num - vec2<f32>(0.0, wrong_field);
    let scanline_texel = scanline_texel_num + vec2<f32>(0.5);

    var out: ScanlineUv;
    out.uv = scanline_texel * texture_size_inv;
    out.dist = (curr_texel.y - scanline_texel.y) / il_step_multiple.y;
    return out;
}

/// Beam spot width for a given intensity. `beam_spot_shape_function = 0.0`
/// upstream, so only the power-law branch survives.
fn get_gaussian_sigma(color: vec3<f32>, sigma_range: f32) -> vec3<f32> {
    return vec3<f32>(global.beam_min_sigma)
        + sigma_range * pow(color, vec3<f32>(global.beam_spot_power));
}

/// Generalized-Gaussian exponent for a given intensity: 2.0 is an ordinary
/// Gaussian, higher is flatter-topped and steeper-shouldered.
fn get_generalized_gaussian_beta(color: vec3<f32>, shape_range: f32) -> vec3<f32> {
    return vec3<f32>(global.beam_min_shape)
        + shape_range * pow(color, vec3<f32>(global.beam_shape_power));
}

/// How much a scanline of `color`, sitting `dist` scanlines away, contributes
/// to an output pixel `pixel_height` scanlines tall.
///
/// The reference dispatches between four implementations on
/// `beam_generalized_gaussian` and `beam_antialias_level`; both are
/// compile-time constants (true and 1.0), so the only reachable one is
/// `scanline_generalized_gaussian_sampled_contrib()`'s 3-sample branch, inlined
/// here. The two integral variants - and the erf/incomplete-gamma machinery
/// they need - are unreachable.
fn scanline_contrib(
    dist: vec3<f32>,
    color: vec3<f32>,
    pixel_height: f32,
    sigma_range: f32,
    shape_range: f32,
) -> vec3<f32> {
    let alpha = sqrt(2.0) * get_gaussian_sigma(color, sigma_range);
    let beta = get_generalized_gaussian_beta(color, shape_range);
    let alpha_inv = vec3<f32>(1.0) / alpha;
    let beta_inv = vec3<f32>(1.0) / beta;
    let scale = color * beta * 0.5 * alpha_inv / gamma_impl_vec3(beta_inv, beta);

    // beam_antialias_level = 1.0 (> 0.5): three samples across the pixel
    // rather than one at its centre.
    let sample_offset = vec3<f32>(pixel_height / 3.0);
    let dist2 = dist + sample_offset;
    let dist3 = abs(dist - sample_offset);
    let weight1 = exp(-pow(abs(dist * alpha_inv), beta));
    let weight2 = exp(-pow(abs(dist2 * alpha_inv), beta));
    let weight3 = exp(-pow(abs(dist3 * alpha_inv), beta));
    return scale / 3.0 * (weight1 + weight2 + weight3);
}

/// intermediate_gamma, i.e. ntsc_gamma = 2.2. Only used by the horizontal beam
/// filter's gamma-space blend.
const intermediate_gamma: f32 = 2.2;

/// Weighted sum of four horizontally adjacent scanline samples.
///
/// The reference writes this as `mul(weights, float4x3(c0, c1, c2, c3))` with
/// `#define mul(a, b) (b * a)`, so the HLSL row-vector reading and the GLSL
/// column-major one happen to agree. Spelling out the sum avoids having to
/// re-derive that against WGSL's own matrix convention.
fn get_raw_interpolated_color(
    color0: vec3<f32>,
    color1: vec3<f32>,
    color2: vec3<f32>,
    color3: vec3<f32>,
    weights: vec4<f32>,
) -> vec3<f32> {
    let sum = color0 * weights.x
        + color1 * weights.y
        + color2 * weights.z
        + color3 * weights.w;
    return max(sum, vec3<f32>(0.0));
}

/// Interpolates four samples, optionally mixing in a gamma-space blend.
/// `beam_horiz_linear_rgb_weight` is 1.0 by default, which means pure linear.
fn get_interpolated_linear_color(
    color0: vec3<f32>,
    color1: vec3<f32>,
    color2: vec3<f32>,
    color3: vec3<f32>,
    weights: vec4<f32>,
) -> vec3<f32> {
    let linear_mixed_color =
        get_raw_interpolated_color(color0, color1, color2, color3, weights);
    // The reference computes the gamma-space blend unconditionally, because the
    // drivers it targeted couldn't be trusted with a dynamic branch. At the
    // default weight of 1.0 it's eight pow() calls whose result is discarded,
    // and this branch is uniform, so take the early out.
    if (global.beam_horiz_linear_rgb_weight >= 1.0) {
        return linear_mixed_color;
    }
    let inv = vec3<f32>(1.0 / intermediate_gamma);
    let gamma_mixed_color = get_raw_interpolated_color(
        pow(color0, inv),
        pow(color1, inv),
        pow(color2, inv),
        pow(color3, inv),
        weights,
    );
    return mix(gamma_mixed_color, linear_mixed_color, global.beam_horiz_linear_rgb_weight);
}

// ---------------------------------------------------------------------------
// include/blur-functions.h
// ---------------------------------------------------------------------------

/// Standard deviation of the 9-tap blur, in dxdy strides.
const blur9_std_dev: f32 = 1.7533203125;

/// A 1D 9-tap Gaussian blur in 5 fetches - one at the centre and four placed
/// between texel pairs so bilinear filtering does the pairwise weighting.
///
/// Only correct when output size == source size * 2^m for integer m <= 0. Both
/// passes that use it run at 1:1, so no mipmaps are needed.
fn tex2Dblur9fast(tex_uv: vec2<f32>, dxdy: vec2<f32>, sigma: f32) -> vec3<f32> {
    let denom_inv = 0.5 / (sigma * sigma);
    let w0 = 1.0;
    let w1 = exp(-1.0 * denom_inv);
    let w2 = exp(-4.0 * denom_inv);
    let w3 = exp(-9.0 * denom_inv);
    let w4 = exp(-16.0 * denom_inv);
    let weight_sum_inv = 1.0 / (w0 + 2.0 * (w1 + w2 + w3 + w4));

    // Combined weights, and where between each texel pair to sample so the
    // hardware's bilinear blend reproduces their individual weights.
    let w12 = w1 + w2;
    let w34 = w3 + w4;
    let w12_ratio = w2 / w12;
    let w34_ratio = w4 / w34;

    var sum = vec3<f32>(0.0);
    sum += w34 * textureSample(tex0, samp_linear, tex_uv - (3.0 + w34_ratio) * dxdy).rgb;
    sum += w12 * textureSample(tex0, samp_linear, tex_uv - (1.0 + w12_ratio) * dxdy).rgb;
    sum += w0 * textureSample(tex0, samp_linear, tex_uv).rgb;
    sum += w12 * textureSample(tex0, samp_linear, tex_uv + (1.0 + w12_ratio) * dxdy).rgb;
    sum += w34 * textureSample(tex0, samp_linear, tex_uv + (3.0 + w34_ratio) * dxdy).rgb;
    return sum * weight_sum_inv;
}

/// Curve-fit of the asymptotic Gaussian centre-pixel weight (max error
/// ~0.0032), which doubles as the normalisation for the fast blurs.
fn get_fast_gaussian_weight_sum_inv(sigma: f32) -> f32 {
    return min(
        exp(exp(0.348348412457428 / (sigma - 0.0860587260734721))),
        0.399334576340352 / sigma,
    );
}

/// A 1D 17-tap Gaussian blur in 9 fetches, same trick as tex2Dblur9fast.
///
/// The reference's tex2DblurNfast() picks between 9/17/25/31/43 taps by sigma,
/// but with RUNTIME_PHOSPHOR_BLOOM_SIGMA on and dynamic branches off it is
/// statically pinned to this one, so only this one is ported.
fn tex2Dblur17fast(tex_uv: vec2<f32>, dxdy: vec2<f32>, sigma: f32) -> vec3<f32> {
    let denom_inv = 0.5 / (sigma * sigma);
    let w0 = 1.0;
    let w1 = exp(-1.0 * denom_inv);
    let w2 = exp(-4.0 * denom_inv);
    let w3 = exp(-9.0 * denom_inv);
    let w4 = exp(-16.0 * denom_inv);
    let w5 = exp(-25.0 * denom_inv);
    let w6 = exp(-36.0 * denom_inv);
    let w7 = exp(-49.0 * denom_inv);
    let w8 = exp(-64.0 * denom_inv);
    let weight_sum_inv = get_fast_gaussian_weight_sum_inv(sigma);

    let w1_2 = w1 + w2;
    let w3_4 = w3 + w4;
    let w5_6 = w5 + w6;
    let w7_8 = w7 + w8;
    let w1_2_ratio = w2 / w1_2;
    let w3_4_ratio = w4 / w3_4;
    let w5_6_ratio = w6 / w5_6;
    let w7_8_ratio = w8 / w7_8;

    var sum = vec3<f32>(0.0);
    sum += w7_8 * textureSample(tex0, samp_linear, tex_uv - (7.0 + w7_8_ratio) * dxdy).rgb;
    sum += w5_6 * textureSample(tex0, samp_linear, tex_uv - (5.0 + w5_6_ratio) * dxdy).rgb;
    sum += w3_4 * textureSample(tex0, samp_linear, tex_uv - (3.0 + w3_4_ratio) * dxdy).rgb;
    sum += w1_2 * textureSample(tex0, samp_linear, tex_uv - (1.0 + w1_2_ratio) * dxdy).rgb;
    sum += w0 * textureSample(tex0, samp_linear, tex_uv).rgb;
    sum += w1_2 * textureSample(tex0, samp_linear, tex_uv + (1.0 + w1_2_ratio) * dxdy).rgb;
    sum += w3_4 * textureSample(tex0, samp_linear, tex_uv + (3.0 + w3_4_ratio) * dxdy).rgb;
    sum += w5_6 * textureSample(tex0, samp_linear, tex_uv + (5.0 + w5_6_ratio) * dxdy).rgb;
    sum += w7_8 * textureSample(tex0, samp_linear, tex_uv + (7.0 + w7_8_ratio) * dxdy).rgb;
    return sum * weight_sum_inv;
}

// ---------------------------------------------------------------------------
// crt-royale/src/bloom-functions.h
// ---------------------------------------------------------------------------

const bloom_diff_thresh: f32 = 1.0 / 256.0;

/// Blur weight the centre texel keeps, i.e. how much of a pixel's own energy
/// stays put rather than blooming outward.
fn get_center_weight(sigma: f32) -> f32 {
    return get_fast_gaussian_weight_sum_inv(sigma);
}

/// RUNTIME_PHOSPHOR_BLOOM_SIGMA is on, so the runtime sigma wins outright and
/// the static-triad-size fallback is unreachable.
fn get_final_bloom_sigma(bloom_sigma_runtime: f32) -> f32 {
    return bloom_sigma_runtime;
}

/// The bloom sigma passes 12-14 all derive the same way, from the resized mask
/// tile's triad width. Every one of them is a viewport-sized pass, so they agree.
fn get_bloom_sigma_runtime() -> f32 {
    let mask_tile_size_x = get_resized_mask_tile_size(
        params.output_size.xy,
        params.output_size.xy * mask_resize_viewport_scale,
        false,
    ).x;
    return get_min_sigma_to_blur_triad(
        mask_tile_size_x / mask_triads_per_tile,
        bloom_diff_thresh,
    );
}

/// Closed-form fit for the smallest sigma that blurs a phosphor triad to an
/// even colour, to within `thresh`.
fn get_min_sigma_to_blur_triad(triad_size: f32, thresh: f32) -> f32 {
    return -0.05168 + 0.6113 * triad_size
        - 1.122 * triad_size * sqrt(0.000416 + thresh);
}

/// mask_resize_num_triads / mask_resize_viewport_scale.x - the fewest triads
/// the mask machinery is willing to assume are on screen.
const min_allowed_viewport_triads_x: f32 =
    mask_resize_num_tiles * mask_triads_per_tile / 0.0625;
/// The largest viewport the sigma fit is calibrated against.
const max_viewport_size_x: f32 = 1080.0 * 1024.0 * (4.0 / 3.0);

// ---------------------------------------------------------------------------
// crt-royale/src/phosphor-mask-resizing.h
// ---------------------------------------------------------------------------
//
// Constants from user-cgp-constants.h / derived-settings-and-constants.h. The
// .slangp's header comment is emphatic that these must agree with its own scale
// factors, so they're fixed here to match royale.rs, not tunable.

/// Lanczos lobes used by the mask resize.
const mask_sinc_lobes: f32 = 3.0;
const mask_min_allowed_triad_size: f32 = 2.0;
/// Horizontal triads in one tile of the LUT.
const mask_triads_per_tile: f32 = 8.0;
/// mask_texture_small_size - the 64x64 LUT passes 9/10 resize.
const mask_resize_src_lut_size: vec2<f32> = vec2<f32>(64.0, 64.0);
/// scale_y9 / scale_x10 from the .slangp.
const mask_resize_viewport_scale: vec2<f32> = vec2<f32>(0.0625, 0.0625);
/// ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE: 1.0 + 1.0.
const mask_resize_num_tiles: f32 = 2.0;
/// No border texels are needed, since curvature is computed after masking.
const mask_start_texels: f32 = 0.0;
/// Mean brightness of the slot-mask LUT, used to undo the mask's dimming.
const mask_slot_avg_color: f32 = 46.0 / 255.0;

/// ceil(mask_min_allowed_triad_size * mask_triads_per_tile).
const mask_min_allowed_tile_size: f32 = 16.0;
const pi_over_lobes: f32 = pi / mask_sinc_lobes;
/// ceil(2 * mask_sinc_lobes * 64 / mask_min_allowed_tile_size * 0.25) * 4.
/// The reference derives this with ceil() over static consts; WGSL can't, so
/// it's the resolved value - 24 samples, six iterations of four.
const max_sinc_resize_samples: i32 = 24;

fn get_mask_sample_mode() -> f32 {
    // PHOSPHOR_MASK_RESIZE_MIPMAPPED_LUT is off and PHOSPHOR_MASK_MANUALLY_RESIZE
    // is on, so the desired mode passes through unclamped.
    return global.mask_sample_mode_desired;
}

/// Factor that undoes the mask's average dimming. Fixed to the slot mask - the
/// grille and shadow LUTs aren't shipped, so `mask_type` isn't really variable
/// here even though the reference branches on it.
fn get_mask_amplify() -> f32 {
    return 1.0 / mask_slot_avg_color;
}

/// Tile uv of the first sample and its unscaled distance from this output
/// texel, packed as (uv, dist). `vertical` picks which axis to report; the
/// reference does the same with a `static const bool` parameter.
fn get_first_texel_tile_uv_and_dist(
    tex_uv: vec2<f32>,
    tex_size: vec2<f32>,
    dr: f32,
    input_tiles_per_texture_r: f32,
    samples: f32,
    vertical: bool,
) -> vec2<f32> {
    let curr_texel = tex_uv * tex_size;
    let prev_texel = floor(curr_texel - vec2<f32>(under_half)) + vec2<f32>(0.5);
    let first_texel = prev_texel - vec2<f32>(samples / 2.0 - 1.0);
    let first_texel_uv_wrap_2d = first_texel * dr;
    let first_texel_dist_2d = curr_texel - first_texel;
    let first_texel_tile_uv_wrap_2d = first_texel_uv_wrap_2d * input_tiles_per_texture_r;
    // fract() of a negative coordinate lands in [0, 1) already in WGSL/GLSL,
    // but the reference adds 1 back for negatives so the tile index it pairs
    // with stays consistent.
    let coord_negative = vec2<f32>(
        f32(first_texel_tile_uv_wrap_2d.x < 0.0),
        f32(first_texel_tile_uv_wrap_2d.y < 0.0),
    );
    let first_texel_tile_uv_2d = fract(first_texel_tile_uv_wrap_2d) + coord_negative;

    if (vertical) {
        return vec2<f32>(first_texel_tile_uv_2d.y, first_texel_dist_2d.y);
    }
    return vec2<f32>(first_texel_tile_uv_2d.x, first_texel_dist_2d.x);
}

/// Lanczos-windowed sinc weights for four samples at the given distances.
/// PHOSPHOR_MASK_RESIZE_LANCZOS_WINDOW is on, so the plain unwindowed sinc is
/// not ported.
fn sinc_resample_weights(dist: vec4<f32>) -> vec4<f32> {
    let pi_dist = pi * dist;
    let pi_dist_over_lobes = pi_over_lobes * dist;
    let raw = sin(pi_dist) * sin(pi_dist_over_lobes)
        / fix_zero_vec4(pi_dist * pi_dist_over_lobes);
    // A sample landing exactly on the output texel centre makes the reference
    // evaluate 0/0 and lean on min(NaN, 1.0) yielding 1.0, which isn't
    // guaranteed. Both factors tend to 1 there, so say so.
    let at_centre = dist < vec4<f32>(1e-6);
    return min(select(raw, vec4<f32>(1.0), at_centre), vec4<f32>(1.0));
}

/// Texel size of one resized mask tile.
///
/// `solemnly_swear_same_inputs_for_every_pass` is the reference's own name for
/// "every pass that calls this agreed on the inputs". Passes 9-12 all pass
/// false, which is the conservative branch, so that's kept even though feeding
/// the true viewport size makes their inputs agree in practice.
fn get_resized_mask_tile_size(
    estimated_viewport_size: vec2<f32>,
    estimated_mask_resize_output_size: vec2<f32>,
    solemnly_swear_same_inputs_for_every_pass: bool,
) -> vec2<f32> {
    let tile_aspect_ratio_inv = mask_resize_src_lut_size.y / mask_resize_src_lut_size.x;
    let tile_aspect_ratio = 1.0 / tile_aspect_ratio_inv;
    let tile_aspect = vec2<f32>(1.0, tile_aspect_ratio_inv);

    let desired_tile_size_x = mask_triads_per_tile * mix(
        global.mask_triad_size_desired,
        estimated_viewport_size.x / global.mask_num_triads_desired,
        global.mask_specify_num_triads,
    );
    if (get_mask_sample_mode() > 0.5) {
        return desired_tile_size_x * tile_aspect;
    }

    let temp_tile_size_x = min(desired_tile_size_x, mask_resize_src_lut_size.x);
    let temp_tile_size = temp_tile_size_x * tile_aspect;
    let min_tile_size = mask_min_allowed_tile_size * tile_aspect;
    let max_tile_size = estimated_mask_resize_output_size / mask_resize_num_tiles;
    let clamped_tile_size = clamp(temp_tile_size, min_tile_size, max_tile_size);

    let x_tile_size_from_y = clamped_tile_size.y * tile_aspect_ratio;
    let y_tile_size_from_x = mix(
        clamped_tile_size.y,
        clamped_tile_size.x * tile_aspect_ratio_inv,
        f32(solemnly_swear_same_inputs_for_every_pass),
    );
    let reclamped_tile_size = vec2<f32>(
        min(clamped_tile_size.x, x_tile_size_from_y),
        min(clamped_tile_size.y, y_tile_size_from_x),
    );
    return floor(reclamped_tile_size + vec2<f32>(fix_zero(0.0)));
}
