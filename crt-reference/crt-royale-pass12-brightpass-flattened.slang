// ============================================================================
// FLATTENED SOURCE for crt-royale pass 12:
//   crt-royale-brightpass.slang (alias BRIGHTPASS)
//
// HEADERS ALREADY COVERED: compat_macros.inc, user-settings.h,
// derived-settings-and-constants.h, bind-shader-params.h (get_mask_amplify),
// gamma-management.h, scanline-functions.h. Reusing get_resized_mask_tile_size()
// from pass 9, and get_min_sigma_to_blur_triad()/get_bloom_approx_sigma() are
// already known from pass 6 (this pass redeclares get_min_sigma_to_blur_triad
// locally in its own vertex shader -- the original source has a comment
// "copied from bloom-functions.h" confirming it's an intentional duplicate,
// not something to dedupe away when you port).
//
// NEW FOR THIS PASS: get_center_weight() and get_final_bloom_sigma() from
// bloom-functions.h, plus get_fast_gaussian_weight_sum_inv() from
// blur-functions.h (a dependency of get_center_weight()).
//
// RESOLUTION NOTES:
//
//   - RUNTIME_PHOSPHOR_BLOOM_SIGMA is ON (default) ->
//       get_center_weight(): the get_fast_gaussian_weight_sum_inv() branch
//         is ACTIVE; the entire hand-unrolled 43-tap weight-sum computation
//         (with its PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_* cascade) is DEAD and
//         omitted below.
//       get_final_bloom_sigma(): returns bloom_sigma_runtime directly
//         (ACTIVE); bloom_sigma_optimistic is still computed unconditionally
//         (it's outside the #ifdef) but its result is unused for this preset
//         -- I kept the computation since it's cheap and harmless, but its
//         value only matters in the dead branch.
//   - BRIGHTPASS_AREA_BASED is never #defined anywhere in this codebase (it
//     has no companion "#define" site at all, unlike PHOSPHOR_BLOOM_FAKE
//     which at least has fake-bloom pass variants) -> the area-based
//     blur_ratio_temp calculation is DEAD CODE; the plain intensity-based
//     #else is ACTIVE.
// ============================================================================

#version 450

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
	vec4 MASKED_SCANLINESSize;
	vec4 BLOOM_APPROXSize;
} params;

#define MASKED_SCANLINEStexture MASKED_SCANLINES
#define MASKED_SCANLINEStexture_size params.MASKED_SCANLINESSize.xy
#define MASKED_SCANLINESvideo_size params.MASKED_SCANLINESSize.xy
#define BLOOM_APPROXtexture BLOOM_APPROX
#define BLOOM_APPROXtexture_size params.BLOOM_APPROXSize.xy
#define BLOOM_APPROXvideo_size params.BLOOM_APPROXSize.xy

float bloom_approx_scale_x = params.OutputSize.x / params.SourceSize.y;
const float max_viewport_size_x = 1080.0*1024.0*(4.0/3.0);
const float bloom_diff_thresh_ = 1.0/256.0;


// ----------------------------------------------------------------------------
// include/blur-functions.h -- NEW piece for this pass
// ----------------------------------------------------------------------------

inline float get_fast_gaussian_weight_sum_inv(const float sigma)
{
    //  Curve-fit approximation of the asymptotic Gaussian center-pixel
    //  weight; max error 0.0031793913.
    return min(exp(exp(0.348348412457428/
        (sigma - 0.0860587260734721))), 0.399334576340352/sigma);
}


// ----------------------------------------------------------------------------
// crt-royale/src/bloom-functions.h -- NEW pieces for this pass
// ----------------------------------------------------------------------------

static const float bloom_diff_thresh = 1.0/256.0;

inline float get_center_weight(const float sigma)
{
    //  ACTIVE (RUNTIME_PHOSPHOR_BLOOM_SIGMA is on): the 43-tap hand-unrolled
    //  static weight-sum fallback (gated behind PHOSPHOR_BLOOM_TRIADS_LARGER_
    //  THAN_* macros) is dead code for this preset and omitted.
    return get_fast_gaussian_weight_sum_inv(sigma);
}

inline float get_final_bloom_sigma(const float bloom_sigma_runtime)
{
    //  bloom_sigma_optimistic is used only by the dead (non-runtime) branch,
    //  but it's cheap and unconditionally computed in the original source:
    const float bloom_sigma_optimistic = get_min_sigma_to_blur_triad(
        mask_triad_size_desired_static, bloom_diff_thresh);
    //  ACTIVE (RUNTIME_PHOSPHOR_BLOOM_SIGMA is on):
    return bloom_sigma_runtime;
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 12 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-brightpass.slang
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 scanline_tex_uv;
layout(location = 1) out vec2 blur3x3_tex_uv;
layout(location = 2) out float bloom_sigma_runtime;

//  Copied from bloom-functions.h in the original source (see notes above):
inline float get_min_sigma_to_blur_triad(const float triad_size,
    const float thresh)
{
    return -0.05168 + 0.6113*triad_size -
        1.122*triad_size*sqrt(0.000416 + thresh);
}

void main()
{
   gl_Position = global.MVP * Position;
   float2 tex_uv = TexCoord;
    //  Our various input textures use different coords:
    float2 video_uv = tex_uv * IN.texture_size/IN.video_size;
    scanline_tex_uv = video_uv * MASKED_SCANLINESvideo_size /
        MASKED_SCANLINEStexture_size;
    blur3x3_tex_uv = video_uv * BLOOM_APPROXvideo_size / BLOOM_APPROXtexture_size;

    //  Calculate a runtime bloom_sigma in case it's needed:
    const float mask_tile_size_x = get_resized_mask_tile_size(
        IN.output_size, IN.output_size * mask_resize_viewport_scale, false).x;
    bloom_sigma_runtime = get_min_sigma_to_blur_triad(
        mask_tile_size_x / mask_triads_per_tile, bloom_diff_thresh_);
}

#pragma stage fragment
layout(location = 0) in vec2 scanline_tex_uv;
layout(location = 1) in vec2 blur3x3_tex_uv;
layout(location = 2) in float bloom_sigma_runtime;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D MASKED_SCANLINES;
layout(set = 0, binding = 3) uniform sampler2D BLOOM_APPROX;

void main()
{
    //  Sample the masked scanlines:
    const float3 intensity_dim =
        tex2D_linearize(MASKED_SCANLINEStexture, scanline_tex_uv).rgb;
    //  Get the full intensity, including auto-undimming, and mask compensation:
    const float auto_dim_factor = levels_autodim_temp;
    const float undim_factor = 1.0/auto_dim_factor;
    const float mask_amplify = get_mask_amplify();
    const float3 intensity = intensity_dim * undim_factor * mask_amplify *
        levels_contrast;

    //  Sample BLOOM_APPROX to estimate what a straight blur of masked
    //  scanlines would look like, so we can estimate how much energy we'll
    //  receive from blooming neighbors:
    const float3 phosphor_blur_approx = levels_contrast * tex2D_linearize(
        BLOOM_APPROXtexture, blur3x3_tex_uv).rgb;

    //  Compute the blur weight for the center texel and the maximum energy
    //  we expect to receive from neighbors:
    const float bloom_sigma = get_final_bloom_sigma(bloom_sigma_runtime);
    const float center_weight = get_center_weight(bloom_sigma);
    const float3 max_area_contribution_approx =
        max(float3(0.0, 0.0, 0.0), phosphor_blur_approx - center_weight * intensity);
    const float3 area_contrib_underestimate =
        bloom_underestimate_levels * max_area_contribution_approx;
    const float3 intensity_underestimate =
        bloom_underestimate_levels * intensity;
    //  DEAD (BRIGHTPASS_AREA_BASED is never #defined anywhere) / ACTIVE split:
    #ifdef BRIGHTPASS_AREA_BASED
        const float3 phosphor_blur_underestimate = bloom_underestimate_levels *
            phosphor_blur_approx;
        const float3 soft_intensity = max(intensity_underestimate,
            phosphor_blur_underestimate * mask_amplify);
        const float3 blur_ratio_temp =
            ((float3(1.0, 1.0, 1.0) - area_contrib_underestimate) /
            soft_intensity - float3(1.0, 1.0, 1.0)) / (center_weight - 1.0);
    #else
        //  ACTIVE:
        const float3 blur_ratio_temp =
            ((float3(1.0, 1.0, 1.0) - area_contrib_underestimate) /
            intensity_underestimate - float3(1.0, 1.0, 1.0)) / (center_weight - 1.0);
    #endif
    const float3 blur_ratio = clamp(blur_ratio_temp, 0.0, 1.0);
    //  Calculate the brightpass based on the auto-dimmed, unamplified,
    //  masked scanlines, encode if necessary, and return!
    const float3 brightpass = intensity_dim *
        lerp(blur_ratio, float3(1.0, 1.0, 1.0), global.bloom_excess);
    FragColor = encode_output(float4(brightpass, 1.0));
}
