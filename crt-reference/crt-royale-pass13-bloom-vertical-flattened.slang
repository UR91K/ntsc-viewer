// ============================================================================
// FLATTENED SOURCE for crt-royale pass 13:
//   crt-royale-bloom-vertical.slang
//
// HEADERS ALREADY COVERED: compat_macros.inc, user-settings.h,
// derived-settings-and-constants.h, bind-shader-params.h, gamma-management.h,
// phosphor-mask-resizing.h (get_resized_mask_tile_size, reused from pass 9),
// get_min_sigma_to_blur_triad() (redeclared locally again, same as pass 12),
// get_final_bloom_sigma() (from pass 12's file), get_fast_gaussian_weight_sum_inv()
// (from pass 12's file).
//
// NEW FOR THIS PASS: tex2DblurNfast() and tex2Dblur17fast() from
// bloom-functions.h / blur-functions.h.
//
// *** IMPORTANT RESOLUTION: tex2DblurNfast() is PINNED to the 17x blur ***
// tex2DblurNfast() is meant to dynamically pick the smallest sufficient blur
// size (9/17/25/31/43x) based on the runtime sigma -- but that dynamic
// selection requires either RUNTIME_PHOSPHOR_BLOOM_SIGMA to be OFF, or
// DRIVERS_ALLOW_DYNAMIC_BRANCHES to be ON. In this preset,
// RUNTIME_PHOSPHOR_BLOOM_SIGMA is ON and DRIVERS_ALLOW_DYNAMIC_BRANCHES is
// OFF, so PHOSPHOR_BLOOM_BRANCH_FOR_BLUR_SIZE never gets defined, and
// tex2DblurNfast() falls all the way to the static #else fallback -- which
// picks its blur size from the PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_* macros,
// NOT from the actual sigma value at runtime. Since
// PHOSPHOR_BLOOM_TRIADS_LARGER_THAN_3_PIXELS is the only one of those ON
// (see pass 4 notes), tex2DblurNfast() ALWAYS calls tex2Dblur17fast() for
// this pass, regardless of what bloom_sigma_runtime actually computes to.
// I've included only tex2Dblur17fast() below (not the 9/25/31/43-tap
// variants) since the others are unreachable dead code for this preset.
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

float bloom_approx_scale_x = params.OutputSize.x / params.SourceSize.y;
const float max_viewport_size_x = 1080.0*1024.0*(4.0/3.0);
const float bloom_diff_thresh_ = 1.0/256.0;


// ----------------------------------------------------------------------------
// include/blur-functions.h -- NEW piece for this pass
// (get_fast_gaussian_weight_sum_inv already available from pass 12's file)
// ----------------------------------------------------------------------------

float3 tex2Dblur17fast(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy, const float sigma)
{
    //  1D 17x Gaussian blur using 1 nearest neighbor + 8 linear taps.
    const float denom_inv = 0.5/(sigma*sigma);
    const float w0 = 1.0;
    const float w1 = exp(-1.0 * denom_inv);
    const float w2 = exp(-4.0 * denom_inv);
    const float w3 = exp(-9.0 * denom_inv);
    const float w4 = exp(-16.0 * denom_inv);
    const float w5 = exp(-25.0 * denom_inv);
    const float w6 = exp(-36.0 * denom_inv);
    const float w7 = exp(-49.0 * denom_inv);
    const float w8 = exp(-64.0 * denom_inv);
    const float weight_sum_inv = get_fast_gaussian_weight_sum_inv(sigma);
    const float w1_2 = w1 + w2;
    const float w3_4 = w3 + w4;
    const float w5_6 = w5 + w6;
    const float w7_8 = w7 + w8;
    const float w1_2_ratio = w2/w1_2;
    const float w3_4_ratio = w4/w3_4;
    const float w5_6_ratio = w6/w5_6;
    const float w7_8_ratio = w8/w7_8;
    float3 sum = float3(0.0,0.0,0.0);
    sum += w7_8 * tex2D_linearize(tex, tex_uv - (7.0 + w7_8_ratio) * dxdy).rgb;
    sum += w5_6 * tex2D_linearize(tex, tex_uv - (5.0 + w5_6_ratio) * dxdy).rgb;
    sum += w3_4 * tex2D_linearize(tex, tex_uv - (3.0 + w3_4_ratio) * dxdy).rgb;
    sum += w1_2 * tex2D_linearize(tex, tex_uv - (1.0 + w1_2_ratio) * dxdy).rgb;
    sum += w0 * tex2D_linearize(tex, tex_uv).rgb;
    sum += w1_2 * tex2D_linearize(tex, tex_uv + (1.0 + w1_2_ratio) * dxdy).rgb;
    sum += w3_4 * tex2D_linearize(tex, tex_uv + (3.0 + w3_4_ratio) * dxdy).rgb;
    sum += w5_6 * tex2D_linearize(tex, tex_uv + (5.0 + w5_6_ratio) * dxdy).rgb;
    sum += w7_8 * tex2D_linearize(tex, tex_uv + (7.0 + w7_8_ratio) * dxdy).rgb;
    return sum * weight_sum_inv;
}

//  ACTIVE for this preset: always resolves to tex2Dblur17fast (see notes above).
inline float3 tex2DblurNfast(const sampler2D texture, const float2 tex_uv,
    const float2 dxdy, const float sigma)
{
    return tex2Dblur17fast(texture, tex_uv, dxdy, sigma);
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 13 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-bloom-vertical.slang
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 tex_uv;
layout(location = 1) out vec2 bloom_dxdy;
layout(location = 2) out float bloom_sigma_runtime;

//  Copied from bloom-functions.h in the original source (same as pass 12):
inline float get_min_sigma_to_blur_triad(const float triad_size,
    const float thresh)
{
    return -0.05168 + 0.6113*triad_size -
        1.122*triad_size*sqrt(0.000416 + thresh);
}

void main()
{
   gl_Position = global.MVP * Position;
   tex_uv = TexCoord * 1.0001;

	//  Get the uv sample distance between output pixels.  Calculate dxdy like
    //  blurs/shaders/vertex-shader-blur-fast-vertical.h.
    const float2 dxdy_scale = IN.video_size/IN.output_size;
    const float2 dxdy = dxdy_scale/IN.texture_size;
    //  This blur is vertical-only, so zero out the horizontal offset:
    bloom_dxdy = float2(0.0, dxdy.y);

    //  Calculate a runtime bloom_sigma (feeds into get_final_bloom_sigma() in
    //  the fragment shader -- note per the file-level comment above, this
    //  value doesn't actually change which blur width gets used, only its
    //  Gaussian falloff shape within the fixed 17-tap kernel):
    const float mask_tile_size_x = get_resized_mask_tile_size(
        IN.output_size, IN.output_size * mask_resize_viewport_scale, false).x;
    bloom_sigma_runtime = get_min_sigma_to_blur_triad(
        mask_tile_size_x / mask_triads_per_tile, bloom_diff_thresh_);
}

#pragma stage fragment
#pragma format R8G8B8A8_SRGB
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec2 bloom_dxdy;
layout(location = 2) in float bloom_sigma_runtime;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
#define input_texture Source

void main()
{
    //  Blur the brightpass vertically with a (nominally 9/17/25/43x, but
    //  pinned to 17x for this preset -- see notes above) blur:
    const float bloom_sigma = get_final_bloom_sigma(bloom_sigma_runtime);
    const float3 color = tex2DblurNfast(input_texture, tex_uv,
        bloom_dxdy, bloom_sigma);
    //  Encode and output the blurred image:
    FragColor = encode_output(float4(color, 1.0));
}
