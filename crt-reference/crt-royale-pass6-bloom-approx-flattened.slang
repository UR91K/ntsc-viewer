// ============================================================================
// FLATTENED SOURCE for crt-royale pass 6:
//   crt-royale-bloom-approx.slang -> crt-royale-bloom-approx.h
//
// HEADERS ALREADY COVERED (reuse from pass4/pass5 flattened files, same
// header guards apply so nothing changes): compat_macros.inc, user-settings.h,
// user-cgp-constants.h, derived-settings-and-constants.h, special-functions.h,
// gamma-management.h, scanline-functions.h, bind-shader-params.h.
//
// NEW FOR THIS PASS (pulled in via bloom-functions.h, which itself pulls in
// include/blur-functions.h):
//   - include/blur-functions.h: this pass only actually calls
//     tex2Dblur3x3resize() (both overloads) out of the ~30 blur variants in
//     that 1900-line file -- everything else (tex2Dblur9fast,
//     tex2Dblur12x12shared, etc.) belongs to later passes and is omitted
//     here. Its LENGTH_SQ macro and blur3_std_dev constant are included since
//     tex2Dblur3x3resize needs them.
//   - include/quad-pixel-communication.h: #included by blur-functions.h but
//     nothing in it is actually called by anything this pass uses -- omitted
//     entirely.
//   - crt-royale/src/bloom-functions.h: only get_bloom_approx_sigma() and its
//     dependency get_min_sigma_to_blur_triad() are used here.
//     get_center_weight()/tex2DblurNfast()/get_final_bloom_sigma() from that
//     same file belong to later passes (brightpass, bloom-vertical) and are
//     omitted.
//
// RESOLUTION NOTES (this is the important part):
//
//   - bloom_approx_filter is a static const resolved to bloom_approx_filter_static
//     = 2.0 (from user-settings.h, since RADEON_FIX is never #defined). That
//     makes bloom_approx_filter > 1.5 TRUE, which means:
//       * In main() below: the tex2Dresize_gaussian4x4() branch is ACTIVE.
//         The tex2Dblur3x3resize() branch and the plain-bilinear
//         tex2D_linearize() branch are BOTH DEAD CODE for this preset.
//       * In get_bloom_approx_sigma(): the "4x4 true Gaussian resize" branch
//         is ACTIVE; the "3x3 blur resize" branch (the #else) is DEAD.
//     Net effect: tex2Dblur3x3resize() is never actually called anywhere in
//     this pass at runtime. It's included below for completeness (in case
//     you ever flip bloom_approx_filter), but you could delete it outright.
//
//   - beam_misconvergence is a static const bool = true (user-settings.h) ->
//     the misconvergence (3x offset-sampled r/g/b) branches are ACTIVE in
//     both the vertex shader setup and main(); the single-sample "else"
//     branches are dead.
//
//   - Same as pass 5: this pass does NOT #define FIRST_PASS or LAST_PASS, so
//     linearize_input == false and gamma_encode_output == false --
//     tex2D_linearize()/tex2D_linearize() inside the resize helpers are
//     doing plain (non-gamma-decoding) texture fetches, and encode_output()
//     at the bottom is a passthrough. Input here is already-linear from
//     pass 4 (ORIG_LINEARIZED).
//
//   - This pass reads from TWO textures: `Source` (the previous pass's
//     framebuffer, i.e. pass 5's scanlined output -- used only to derive
//     tex_uv indirectly via IN.texture_size etc, not sampled directly here)
//     and `ORIG_LINEARIZED` (an explicit alias binding back to pass 4's
//     output, since the bloom approximation must blur the UNSCANLINED
//     linearized image to avoid moire). There's also an `Original` binding
//     (raw, unprocessed input) declared but unused by this pass's code.
// ============================================================================

#version 450

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
	vec4 ORIG_LINEARIZEDSize;
} params;

#define ORIG_LINEARIZEDvideo_size params.SourceSize.xy
#define ORIG_LINEARIZEDtexture_size params.SourceSize.xy

float bloom_approx_scale_x = params.OutputSize.x / params.SourceSize.y;
const float max_viewport_size_x = 1080.0*1024.0*(4.0/3.0);


// ----------------------------------------------------------------------------
// include/blur-functions.h -- only what this pass needs
// ----------------------------------------------------------------------------

//  Make a length squared helper macro (for usage with static constants):
#define LENGTH_SQ(vec) (dot(vec, vec))

//  blurN_std_dev values, in units of dxdy strides. OVERRIDE_BLUR_STD_DEVS and
//  USE_BINOMIAL_BLUR_STD_DEVS are never #defined anywhere in this preset, so
//  these are the live defaults (only blur3_std_dev is actually needed here):
static const float blur3_std_dev = 0.62666015625;

////////////////////  ARBITRARILY RESIZABLE ONE-PASS BLURS  ////////////////////

//  DEAD for this preset (bloom_approx_filter == 2.0 > 1.5, so main() never
//  takes the branch that calls this) -- kept for completeness:
float3 tex2Dblur3x3resize(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy, const float sigma)
{
    const float denom_inv = 0.5/(sigma*sigma);
    const float2 sample4_uv = tex_uv;
    const float2 dx = float2(dxdy.x, 0.0);
    const float2 dy = float2(0.0, dxdy.y);
    const float2 sample1_uv = sample4_uv - dy;
    const float2 sample7_uv = sample4_uv + dy;
    const float3 sample0 = tex2D_linearize(tex, sample1_uv - dx).rgb;
    const float3 sample1 = tex2D_linearize(tex, sample1_uv).rgb;
    const float3 sample2 = tex2D_linearize(tex, sample1_uv + dx).rgb;
    const float3 sample3 = tex2D_linearize(tex, sample4_uv - dx).rgb;
    const float3 sample4 = tex2D_linearize(tex, sample4_uv).rgb;
    const float3 sample5 = tex2D_linearize(tex, sample4_uv + dx).rgb;
    const float3 sample6 = tex2D_linearize(tex, sample7_uv - dx).rgb;
    const float3 sample7 = tex2D_linearize(tex, sample7_uv).rgb;
    const float3 sample8 = tex2D_linearize(tex, sample7_uv + dx).rgb;
    const float w4 = 1.0;
    const float w1_3_5_7 = exp(-LENGTH_SQ(float2(1.0, 0.0)) * denom_inv);
    const float w0_2_6_8 = exp(-LENGTH_SQ(float2(1.0, 1.0)) * denom_inv);
    const float weight_sum_inv = 1.0/(w4 + 4.0 * (w1_3_5_7 + w0_2_6_8));
    const float3 sum = w4 * sample4 +
        w1_3_5_7 * (sample1 + sample3 + sample5 + sample7) +
        w0_2_6_8 * (sample0 + sample2 + sample6 + sample8);
    return sum * weight_sum_inv;
}

//  3-arg wrapper (also dead, same reason):
float3 tex2Dblur3x3resize(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy)
{
    return tex2Dblur3x3resize(tex, tex_uv, dxdy, blur3_std_dev);
}


// ----------------------------------------------------------------------------
// crt-royale/src/bloom-functions.h -- only what this pass needs
// ----------------------------------------------------------------------------

static const float bloom_diff_thresh = 1.0/256.0;

inline float get_min_sigma_to_blur_triad(const float triad_size,
    const float thresh)
{
    //  Closed-form curve fit: minimum sigma that fully blurs a phosphor triad
    //  to an even color, within thresh.
    return -0.05168 + 0.6113*triad_size -
        1.122*triad_size*sqrt(0.000416 + thresh);
}

inline float get_bloom_approx_sigma(const float output_size_x_runtime,
    const float estimated_viewport_size_x)
{
    static const float mask_num_triads_static =
        max(min_allowed_viewport_triads.x, mask_num_triads_desired_static);
    const float mask_num_triads_from_size =
        estimated_viewport_size_x/global.mask_triad_size_desired;
    const float mask_num_triads_runtime = max(min_allowed_viewport_triads.x,
        lerp(mask_num_triads_from_size, global.mask_num_triads_desired,
            global.mask_specify_num_triads));
    static const float max_viewport_size_x = 1080.0*1024.0*(4.0/3.0);
    //  ACTIVE branch (bloom_approx_filter == 2.0 > 1.5):
    if(bloom_approx_filter > 1.5)   //  4x4 true Gaussian resize
    {
        const float asymptotic_triad_size =
            max_viewport_size_x/mask_num_triads_runtime;
        const float asymptotic_sigma = get_min_sigma_to_blur_triad(
            asymptotic_triad_size, bloom_diff_thresh);
        const float bloom_approx_sigma =
            asymptotic_sigma * output_size_x_runtime/max_viewport_size_x;
        //  Account for the Gaussian scanline sigma from pass 5 too (this is
        //  why get_bloom_approx_sigma needs beam_max_sigma from
        //  bind-shader-params.h -- already have that binding):
        return length(float2(bloom_approx_sigma, beam_max_sigma));
    }
    //  DEAD branch (needs bloom_approx_filter <= 1.5):
    else    //  3x3 blur resize (the bilinear resize doesn't need a sigma)
    {
        #ifdef PHOSPHOR_BLOOM_FAKE
            static const float output_size_x_static =
                bloom_approx_size_x_for_fake;
        #else
            static const float output_size_x_static = bloom_approx_size_x;
        #endif
        static const float asymptotic_triad_size =
            max_viewport_size_x/mask_num_triads_static;
        const float asymptotic_sigma = get_min_sigma_to_blur_triad(
            asymptotic_triad_size, bloom_diff_thresh);
        const float bloom_approx_sigma =
            asymptotic_sigma * output_size_x_static/max_viewport_size_x;
        return length(float2(bloom_approx_sigma, beam_max_sigma_static));
    }
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 6 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-bloom-approx.h
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 tex_uv;
layout(location = 1) out vec2 blur_dxdy;
layout(location = 2) out vec2 uv_scanline_step;
layout(location = 3) out float estimated_viewport_size_x;
layout(location = 4) out vec2 texture_size_inv;
layout(location = 5) out vec2 tex_uv_to_pixel_scale;

void main()
{
   gl_Position = global.MVP * Position;
   float2 vTexCoord = TexCoord;
    const float2 video_uv = vTexCoord * IN.texture_size/IN.video_size;
    tex_uv = video_uv * ORIG_LINEARIZEDvideo_size /
        ORIG_LINEARIZEDtexture_size;
    //  The last pass (vertical scanlines) had a viewport y scale, so we can
    //  use it to calculate a better runtime sigma:
    estimated_viewport_size_x =
        IN.video_size.y * geom_aspect_ratio_x/geom_aspect_ratio_y;

    //  Get the uv sample distance between output pixels.
    const float2 dxdy_min_scale = ORIG_LINEARIZEDvideo_size/IN.output_size;
    texture_size_inv = float2(1.0)/ORIG_LINEARIZEDtexture_size;
    //  ACTIVE branch (bloom_approx_filter == 2.0 > 1.5, 4x4 true Gaussian resize):
    if(bloom_approx_filter > 1.5)
    {
        //  For upsizing, we'll snap to texels and sample the nearest 4.
        const float2 dxdy_scale = max(dxdy_min_scale, float2(1.0));
        blur_dxdy = dxdy_scale * texture_size_inv;
    }
    //  DEAD branch (needs bloom_approx_filter <= 1.5):
    else
    {
        const float2 dxdy_scale = dxdy_min_scale;
        blur_dxdy = dxdy_scale * texture_size_inv;
    }
    //  tex2Dresize_gaussian4x4 needs to know a bit more than the other filters:
    tex_uv_to_pixel_scale = IN.output_size *
        ORIG_LINEARIZEDtexture_size / ORIG_LINEARIZEDvideo_size;

    //  Detecting interlacing again here lets us apply convergence offsets in
    //  this pass. is_interlaced() gates on the same runtime `interlace_detect`
    //  uniform as passes 4/5.
    const float2 orig_video_size = ORIG_LINEARIZEDvideo_size;
    const float y_step = 1.0 + float(is_interlaced(orig_video_size.y));
    const float2 il_step_multiple = float2(1.0, y_step);
    //  Get the uv distance between (texels, same-field scanlines):
    uv_scanline_step = il_step_multiple / ORIG_LINEARIZEDtexture_size;
}

#pragma stage fragment
#pragma format R8G8B8A8_SRGB
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec2 blur_dxdy;
layout(location = 2) in vec2 uv_scanline_step;
layout(location = 3) in float estimated_viewport_size_x;
layout(location = 4) in vec2 texture_size_inv;
layout(location = 5) in vec2 tex_uv_to_pixel_scale;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
layout(set = 0, binding = 3) uniform sampler2D ORIG_LINEARIZED;
layout(set = 0, binding = 4) uniform sampler2D Original;   //  unused by this pass

///////////////////////////////////  HELPERS  //////////////////////////////////

//  This is the ACTIVE resize path for this preset (bloom_approx_filter == 2.0).
float3 tex2Dresize_gaussian4x4(sampler2D tex, float2 tex_uv, float2 dxdy, float2 tex_size, float2 texture_size_inv, float2 tex_uv_to_pixel_scale, float sigma)
{
    //  Requires sigma < ~0.66171875 so the first unused sample (outside the
    //  4x4 box) keeps a weight < 1.0/256.0.
    const float denom_inv = 0.5/(sigma*sigma);
    //  We're taking 4x4 samples, and we're snapping to texels for upsizing.
    const float2 curr_texel = tex_uv * tex_size;
    const float2 prev_texel =
        floor(curr_texel - float2(under_half)) + float2(0.5);
    const float2 prev_texel_uv = prev_texel * texture_size_inv;
    const float2 snap = float2((dxdy.x <= texture_size_inv.x), (dxdy.y <= texture_size_inv.y));
    const float2 sample5_downsize_uv = tex_uv - 0.5 * dxdy;
    const float2 sample5_uv = lerp(sample5_downsize_uv, prev_texel_uv, snap);
    //  Compute texture coords for other samples:
    const float2 dx = float2(dxdy.x, 0.0);
    const float2 sample0_uv = sample5_uv - dxdy;
    const float2 sample10_uv = sample5_uv + dxdy;
    const float2 sample15_uv = sample5_uv + 2.0 * dxdy;
    const float2 sample1_uv = sample0_uv + dx;
    const float2 sample2_uv = sample0_uv + 2.0 * dx;
    const float2 sample3_uv = sample0_uv + 3.0 * dx;
    const float2 sample4_uv = sample5_uv - dx;
    const float2 sample6_uv = sample5_uv + dx;
    const float2 sample7_uv = sample5_uv + 2.0 * dx;
    const float2 sample8_uv = sample10_uv - 2.0 * dx;
    const float2 sample9_uv = sample10_uv - dx;
    const float2 sample11_uv = sample10_uv + dx;
    const float2 sample12_uv = sample15_uv - 3.0 * dx;
    const float2 sample13_uv = sample15_uv - 2.0 * dx;
    const float2 sample14_uv = sample15_uv - dx;
    //  Load each sample. NOTE: sample2 below reads `dx` instead of
    //  `sample2_uv` in the original shipped source -- that looks like an
    //  upstream bug (every other sample uses its own *_uv), not something I
    //  introduced while flattening. Worth deciding whether to fix or
    //  preserve-for-parity when you port it.
    float3 sample0 = tex2D_linearize(tex, sample0_uv).rgb;
    float3 sample1 = tex2D_linearize(tex, sample1_uv).rgb;
    float3 sample2 = tex2D_linearize(tex, dx).rgb;
    float3 sample3 = tex2D_linearize(tex, sample3_uv).rgb;
    float3 sample4 = tex2D_linearize(tex, sample4_uv).rgb;
    float3 sample5 = tex2D_linearize(tex, sample5_uv).rgb;
    float3 sample6 = tex2D_linearize(tex, sample6_uv).rgb;
    float3 sample7 = tex2D_linearize(tex, sample7_uv).rgb;
    float3 sample8 = tex2D_linearize(tex, sample8_uv).rgb;
    float3 sample9 = tex2D_linearize(tex, sample9_uv).rgb;
    float3 sample10 = tex2D_linearize(tex, sample10_uv).rgb;
    float3 sample11 = tex2D_linearize(tex, sample11_uv).rgb;
    float3 sample12 = tex2D_linearize(tex, sample12_uv).rgb;
    float3 sample13 = tex2D_linearize(tex, sample13_uv).rgb;
    float3 sample14 = tex2D_linearize(tex, sample14_uv).rgb;
    float3 sample15 = tex2D_linearize(tex, sample15_uv).rgb;
    //  Compute destination pixel offsets for each sample:
    const float2 dest_pixel = tex_uv * tex_uv_to_pixel_scale;
    const float2 sample0_offset = sample0_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample1_offset = sample1_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample2_offset = sample2_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample3_offset = sample3_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample4_offset = sample4_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample5_offset = sample5_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample6_offset = sample6_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample7_offset = sample7_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample8_offset = sample8_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample9_offset = sample9_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample10_offset = sample10_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample11_offset = sample11_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample12_offset = sample12_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample13_offset = sample13_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample14_offset = sample14_uv * tex_uv_to_pixel_scale - dest_pixel;
    const float2 sample15_offset = sample15_uv * tex_uv_to_pixel_scale - dest_pixel;
    //  Compute Gaussian sample weights:
    const float w0 = exp(-LENGTH_SQ(sample0_offset) * denom_inv);
    const float w1 = exp(-LENGTH_SQ(sample1_offset) * denom_inv);
    const float w2 = exp(-LENGTH_SQ(sample2_offset) * denom_inv);
    const float w3 = exp(-LENGTH_SQ(sample3_offset) * denom_inv);
    const float w4 = exp(-LENGTH_SQ(sample4_offset) * denom_inv);
    const float w5 = exp(-LENGTH_SQ(sample5_offset) * denom_inv);
    const float w6 = exp(-LENGTH_SQ(sample6_offset) * denom_inv);
    const float w7 = exp(-LENGTH_SQ(sample7_offset) * denom_inv);
    const float w8 = exp(-LENGTH_SQ(sample8_offset) * denom_inv);
    const float w9 = exp(-LENGTH_SQ(sample9_offset) * denom_inv);
    const float w10 = exp(-LENGTH_SQ(sample10_offset) * denom_inv);
    const float w11 = exp(-LENGTH_SQ(sample11_offset) * denom_inv);
    const float w12 = exp(-LENGTH_SQ(sample12_offset) * denom_inv);
    const float w13 = exp(-LENGTH_SQ(sample13_offset) * denom_inv);
    const float w14 = exp(-LENGTH_SQ(sample14_offset) * denom_inv);
    const float w15 = exp(-LENGTH_SQ(sample15_offset) * denom_inv);
    const float weight_sum_inv = 1.0/(
        w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7 +
        w8 +w9 + w10 + w11 + w12 + w13 + w14 + w15);
    //  Weight and sum the samples:
    const float3 sum = w0 * sample0 + w1 * sample1 + w2 * sample2 + w3 * sample3 +
        w4 * sample4 + w5 * sample5 + w6 * sample6 + w7 * sample7 +
        w8 * sample8 + w9 * sample9 + w10 * sample10 + w11 * sample11 +
        w12 * sample12 + w13 * sample13 + w14 * sample14 + w15 * sample15;
    return sum * weight_sum_inv;
}

void main()
{
    const float2 texture_size_ = ORIG_LINEARIZEDtexture_size;
    float2 tex_uv_r, tex_uv_g, tex_uv_b;

    //  ACTIVE (beam_misconvergence == true, static const bool):
    if(beam_misconvergence)
    {
        const float2 uv_scanline_step = uv_scanline_step;
        const float2 convergence_offsets_r = get_convergence_offsets_r_vector();
        const float2 convergence_offsets_g = get_convergence_offsets_g_vector();
        const float2 convergence_offsets_b = get_convergence_offsets_b_vector();
        tex_uv_r = tex_uv - convergence_offsets_r * uv_scanline_step;
        tex_uv_g = tex_uv - convergence_offsets_g * uv_scanline_step;
        tex_uv_b = tex_uv - convergence_offsets_b * uv_scanline_step;
    }
    //  Get the blur sigma:
    const float bloom_approx_sigma = get_bloom_approx_sigma(IN.output_size.x,
        estimated_viewport_size_x);

    //  Sample the resized and blurred texture, and apply convergence offsets
    //  if necessary. Applying convergence offsets here triples our samples
    //  from 16/9/1 to 48/27/3, but faster than sampling BLOOM_APPROX and
    //  HALATION_BLUR 3 times at full resolution every time they're used.
    float3 color_r, color_g, color_b, color;
    //  ACTIVE (bloom_approx_filter == 2.0 > 1.5):
    if(bloom_approx_filter > 1.5)
    {
        //  Use a 4x4 Gaussian resize.  This is slower but technically correct.
        if(beam_misconvergence)   //  ACTIVE
        {
            color_r = tex2Dresize_gaussian4x4(ORIG_LINEARIZED, tex_uv_r,
                blur_dxdy, texture_size_, texture_size_inv,
                tex_uv_to_pixel_scale, bloom_approx_sigma);
            color_g = tex2Dresize_gaussian4x4(ORIG_LINEARIZED, tex_uv_g,
                blur_dxdy, texture_size_, texture_size_inv,
                tex_uv_to_pixel_scale, bloom_approx_sigma);
            color_b = tex2Dresize_gaussian4x4(ORIG_LINEARIZED, tex_uv_b,
                blur_dxdy, texture_size_, texture_size_inv,
                tex_uv_to_pixel_scale, bloom_approx_sigma);
        }
        else   //  DEAD (needs beam_misconvergence == false)
        {
            color = tex2Dresize_gaussian4x4(ORIG_LINEARIZED, tex_uv,
                blur_dxdy, texture_size_, texture_size_inv,
                tex_uv_to_pixel_scale, bloom_approx_sigma);
        }
    }
    //  DEAD (needs bloom_approx_filter in (0.5, 1.5]):
    else if(bloom_approx_filter > 0.5)
    {
        //  Use a 3x3 resize blur.
        if(beam_misconvergence)
        {
            color_r = tex2Dblur3x3resize(ORIG_LINEARIZED, tex_uv_r,
                blur_dxdy, bloom_approx_sigma);
            color_g = tex2Dblur3x3resize(ORIG_LINEARIZED, tex_uv_g,
                blur_dxdy, bloom_approx_sigma);
            color_b = tex2Dblur3x3resize(ORIG_LINEARIZED, tex_uv_b,
                blur_dxdy, bloom_approx_sigma);
        }
        else
        {
            color = tex2Dblur3x3resize(ORIG_LINEARIZED, tex_uv, blur_dxdy);
        }
    }
    //  DEAD (needs bloom_approx_filter <= 0.5):
    else
    {
        //  Use bilinear sampling.
        if(beam_misconvergence)
        {
            color_r = tex2D_linearize(ORIG_LINEARIZED, tex_uv_r).rgb;
            color_g = tex2D_linearize(ORIG_LINEARIZED, tex_uv_g).rgb;
            color_b = tex2D_linearize(ORIG_LINEARIZED, tex_uv_b).rgb;
        }
        else
        {
            color = tex2D_linearize(ORIG_LINEARIZED, tex_uv).rgb;
        }
    }
    //  Pack the colors from the red/green/blue beams into a single vector:
    if(beam_misconvergence)   //  ACTIVE
    {
        color = float3(color_r.r, color_g.g, color_b.b);
    }
    //  Encode and output the blurred image. encode_output() is a passthrough
    //  here (LAST_PASS isn't #defined for this pass, same as pass 5):
    FragColor = encode_output(float4(color, 1.0));
}
