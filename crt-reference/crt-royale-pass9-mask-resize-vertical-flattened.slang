// ============================================================================
// FLATTENED SOURCE for crt-royale pass 9:
//   crt-royale-mask-resize-vertical.slang
//
// HEADERS ALREADY COVERED: compat_macros.inc, user-settings.h,
// derived-settings-and-constants.h, bind-shader-params.h (reuse from
// pass4's flattened file).
//
// NEW FOR THIS PASS: crt-royale/src/phosphor-mask-resizing.h. Only the
// pieces THIS pass calls are included below: get_resized_mask_tile_size()
// and downsample_vertical_sinc_tiled() (+ their shared helpers/macros).
// downsample_horizontal_sinc_tiled(), get_mask_sampling_parameters(), and
// convert_phosphor_tile_uv_wrap_to_tex_uv() belong to passes 10/11 and are
// omitted here.
//
// RESOLUTION NOTES:
//
//   - DRIVERS_ALLOW_DYNAMIC_BRANCHES is off, and ACCOMODATE_POSSIBLE_
//     DYNAMIC_LOOPS is never #defined -> USE_SINGLE_STATIC_LOOP is the
//     ACTIVE looping strategy. In downsample_vertical_sinc_tiled(), that
//     means `samples` is a compile-time constant
//     (int(max_sinc_resize_samples_m4)), NOT the dynamic
//     get_dynamic_loop_size() call -- so get_dynamic_loop_size() is dead
//     code for this preset and is omitted below.
//   - BREAK_LOOPS_INTO_PIECES is consequently also never defined -> the
//     flat `for(int i = 0; i < samples; i += 4)` loop is ACTIVE; the
//     64/32/16/8/4-piece branching version (for simulating loops via
//     branches) is DEAD and omitted.
//   - PHOSPHOR_MASK_RESIZE_LANCZOS_WINDOW is ON (default) -> the windowed
//     Lanczos sinc weight calculation is ACTIVE; the plain (non-windowed)
//     sinc formula is dead and omitted.
//   - DRIVERS_ALLOW_TEX2DLOD and DRIVERS_ALLOW_TEX2DBIAS are both off ->
//     ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD/TEX2DBIAS are both undefined
//     -> tex2Dlod0try() falls all the way to the final `texture(tex, tex_uv)`
//     plain-sample fallback.
//   - PHOSPHOR_MASK_RESIZE_MIPMAPPED_LUT is NOT defined (only gets defined
//     when DRIVERS_ALLOW_TEX2DLOD is on, which it isn't) -> the fragment
//     shader binds/uses the *_small mask textures (bindings 3-5), not the
//     *_large ones. The #else branch below is the live one.
//   - PHOSPHOR_MASK_MANUALLY_RESIZE is ON (default) -> the manual-resize
//     fragment shader body is ACTIVE; the bare `discard;` fallback is dead.
//   - get_mask_sample_mode() returns `mask_sample_mode_desired`, a runtime
//     uniform defaulting to 0.0 (sinc-resize mode) -- so by default,
//     `get_mask_sample_mode() < 0.5` is TRUE and fragments within
//     mask_resize_num_tiles are NOT discarded. This is a genuine runtime
//     branch though (user can change Mask - Sample Mode), unlike the
//     compile-time-dead branches above.
//   - mask_type defaults to 1.0 (runtime uniform, "Mask - Type" pragma
//     parameter default) -> by default `mask_type < 1.5` is true, so the
//     SLOT MASK branch is what actually renders out of the box (grille/
//     shadow mask branches are reachable at runtime, not compile-time dead).
// ============================================================================

#version 450

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
} params;


// ----------------------------------------------------------------------------
// crt-royale/src/phosphor-mask-resizing.h -- only what this pass needs
// ----------------------------------------------------------------------------

//  CODEPATH SELECTION (resolved above): USE_SINGLE_STATIC_LOOP is active.

//  Larger resized tiles need fewer downsizing samples:
static const float mask_min_allowed_tile_size = ceil(
    mask_min_allowed_triad_size * mask_triads_per_tile);
static const float mask_min_expected_tile_size =
        mask_min_allowed_tile_size;
static const float pi_over_lobes = pi/mask_sinc_lobes;
static const float max_sinc_resize_samples_float = 2.0 * mask_sinc_lobes *
    mask_resize_src_lut_size.x/mask_min_expected_tile_size;
static const float max_sinc_resize_samples_m4 = ceil(
    max_sinc_resize_samples_float * 0.25) * 4.0;

float2 get_first_texel_tile_uv_and_dist(const float2 tex_uv,
    const float2 tex_size, const float dr,
    const float input_tiles_per_texture_r, const float samples,
    static const bool vertical)
{
    const float2 curr_texel = tex_uv * tex_size;
    const float2 prev_texel =
        floor(curr_texel - float2(under_half)) + float2(0.5);
    const float2 first_texel = prev_texel - float2(samples/2.0 - 1.0);
    const float2 first_texel_uv_wrap_2D = first_texel * dr;
    const float2 first_texel_dist_2D = curr_texel - first_texel;
    const float2 first_texel_tile_uv_wrap_2D =
        first_texel_uv_wrap_2D * input_tiles_per_texture_r;
    const float2 coord_negative =
        float2((first_texel_tile_uv_wrap_2D.x < 0.),(first_texel_tile_uv_wrap_2D.y < 0.));
    const float2 first_texel_tile_uv_2D =
        frac(first_texel_tile_uv_wrap_2D) + coord_negative;
    const float2 tile_u_and_dist =
        float2(first_texel_tile_uv_2D.x, first_texel_dist_2D.x);
    const float2 tile_v_and_dist =
        float2(first_texel_tile_uv_2D.y, first_texel_dist_2D.y);
    return vertical ? tile_v_and_dist : tile_u_and_dist;
}

//  ACTIVE fallback (ANISOTROPIC_RESAMPLING_COMPAT_TEX2DLOD/TEX2DBIAS both undefined):
inline float4 tex2Dlod0try(const sampler2D tex, const float2 tex_uv)
{
    return texture(tex, tex_uv);
}

//  LOOP BODY MACROS (resolved: Lanczos-windowed weights ACTIVE):

    #define CALCULATE_R_COORD_FOR_4_SAMPLES                                    \
        const float4 true_i = float4(i_base + i) + float4(0.0, 1.0, 2.0, 3.0); \
        const float4 tile_uv_r = frac(                                         \
            first_texel_tile_uv_rrrr + true_i * tile_dr);                      \
        const float4 tex_uv_r = tile_uv_r * tile_size_uv_r;

    #define CALCULATE_SINC_RESAMPLE_WEIGHTS                                \
        const float4 pi_dist_over_lobes = pi_over_lobes * dist;            \
        const float4 weights = min(sin(pi_dist) * sin(pi_dist_over_lobes) /\
            (pi_dist*pi_dist_over_lobes), float4(1.0));

    #define UPDATE_COLOR_AND_WEIGHT_SUMS                                       \
        const float4 dist = magnification_scale *                              \
            abs(first_dist_unscaled - true_i);                                 \
        const float4 pi_dist = pi * dist;                                      \
        CALCULATE_SINC_RESAMPLE_WEIGHTS;                                       \
        pixel_color += new_sample0 * weights.xxx;                              \
        pixel_color += new_sample1 * weights.yyy;                              \
        pixel_color += new_sample2 * weights.zzz;                              \
        pixel_color += new_sample3 * weights.www;                              \
        weight_sum += weights;

    #define VERTICAL_SINC_RESAMPLE_LOOP_BODY                                   \
        CALCULATE_R_COORD_FOR_4_SAMPLES;                                       \
        const float3 new_sample0 = tex2Dlod0try(tex,                       \
            float2(tex_uv.x, tex_uv_r.x)).rgb;                                 \
        const float3 new_sample1 = tex2Dlod0try(tex,                       \
            float2(tex_uv.x, tex_uv_r.y)).rgb;                                 \
        const float3 new_sample2 = tex2Dlod0try(tex,                       \
            float2(tex_uv.x, tex_uv_r.z)).rgb;                                 \
        const float3 new_sample3 = tex2Dlod0try(tex,                       \
            float2(tex_uv.x, tex_uv_r.w)).rgb;                                 \
        UPDATE_COLOR_AND_WEIGHT_SUMS;

float3 downsample_vertical_sinc_tiled(const sampler2D tex,
    const float2 tex_uv, const float2 tex_size, static const float dr,
    const float magnification_scale, static const float tile_size_uv_r)
{
    //  ACTIVE (USE_SINGLE_STATIC_LOOP): samples is a compile-time constant.
    static const int samples = int(max_sinc_resize_samples_m4);

    static const float input_tiles_per_texture_r = 1.0/tile_size_uv_r;
    const float2 first_texel_tile_r_and_dist = get_first_texel_tile_uv_and_dist(
        tex_uv, tex_size, dr, input_tiles_per_texture_r, samples, true);
    const float4 first_texel_tile_uv_rrrr = first_texel_tile_r_and_dist.xxxx;
    const float4 first_dist_unscaled = first_texel_tile_r_and_dist.yyyy;
    static const float tile_dr = dr * input_tiles_per_texture_r;

    int i_base = 0;
    float4 weight_sum = float4(0.0);
    float3 pixel_color = float3(0.0);
    static const int i_step = 4;
    //  ACTIVE (BREAK_LOOPS_INTO_PIECES undefined -- flat loop):
    for(int i = 0; i < samples; i += i_step)
    {
        VERTICAL_SINC_RESAMPLE_LOOP_BODY;
    }
    const float2 weight_sum_reduce = weight_sum.xy + weight_sum.zw;
    const float3 scalar_weight_sum = float3(weight_sum_reduce.x +
        weight_sum_reduce.y);
    return (pixel_color/scalar_weight_sum);
}

float2 get_resized_mask_tile_size(const float2 estimated_viewport_size,
    const float2 estimated_mask_resize_output_size,
    const bool solemnly_swear_same_inputs_for_every_pass)
{
    static const float tile_aspect_ratio_inv =
        mask_resize_src_lut_size.y/mask_resize_src_lut_size.x;
    static const float tile_aspect_ratio = 1.0/tile_aspect_ratio_inv;
    static const float2 tile_aspect = float2(1.0, tile_aspect_ratio_inv);
    const float desired_tile_size_x = mask_triads_per_tile * lerp(
        global.mask_triad_size_desired,
        estimated_viewport_size.x / global.mask_num_triads_desired,
        global.mask_specify_num_triads);
    //  RUNTIME branch (mask_sample_mode_desired defaults to 0.0, so this is
    //  false by default -- not compile-time dead, user-adjustable):
    if(get_mask_sample_mode() > 0.5)
    {
        return desired_tile_size_x * tile_aspect;
    }
    const float temp_tile_size_x =
        min(desired_tile_size_x, mask_resize_src_lut_size.x);
    const float2 temp_tile_size = temp_tile_size_x * tile_aspect;
    static const float2 min_tile_size =
        mask_min_allowed_tile_size * tile_aspect;
    const float2 max_tile_size =
        estimated_mask_resize_output_size / mask_resize_num_tiles;
    const float2 clamped_tile_size =
        clamp(temp_tile_size, min_tile_size, max_tile_size);
    const float x_tile_size_from_y =
        clamped_tile_size.y * tile_aspect_ratio;
    const float y_tile_size_from_x = lerp(clamped_tile_size.y,
        clamped_tile_size.x * tile_aspect_ratio_inv,
        float(solemnly_swear_same_inputs_for_every_pass));
    const float2 reclamped_tile_size = float2(
        min(clamped_tile_size.x, x_tile_size_from_y),
        min(clamped_tile_size.y, y_tile_size_from_x));
    const float2 final_resized_tile_size =
        floor(reclamped_tile_size + float2(FIX_ZERO(0.0)));
    return final_resized_tile_size;
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 9 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-mask-resize-vertical.slang
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 src_tex_uv_wrap;
layout(location = 1) out vec2 resize_magnification_scale;

void main()
{
   gl_Position = global.MVP * Position;
   float2 tex_uv = TexCoord;
	//  First estimate the viewport size (the user will get the wrong number of
    //  triads if it's wrong and mask_specify_num_triads is 1.0/true).
    const float viewport_y = IN.output_size.y / mask_resize_viewport_scale.y;
    const float aspect_ratio = geom_aspect_ratio_x / geom_aspect_ratio_y;
    const float2 estimated_viewport_size =
        float2(viewport_y * aspect_ratio, viewport_y);
    const float2 estimated_mask_resize_output_size =
        float2(IN.output_size.y * aspect_ratio, IN.output_size.y);
    float2 mask_resize_tile_size = get_resized_mask_tile_size(
        estimated_viewport_size, estimated_mask_resize_output_size, false);
    float2 pass_output_tile_size = float2(min(
        mask_resize_src_lut_size.x, IN.output_size.x), mask_resize_tile_size.y);

    const float2 output_tiles_this_pass = IN.output_size / pass_output_tile_size;
    const float2 output_video_uv = tex_uv * IN.texture_size / IN.video_size;
    const float2 tile_uv_wrap = output_video_uv * output_tiles_this_pass;

    src_tex_uv_wrap = tile_uv_wrap;
    resize_magnification_scale =
        pass_output_tile_size / mask_resize_src_lut_size;
}

#pragma stage fragment
layout(location = 0) in vec2 src_tex_uv_wrap;
layout(location = 1) in vec2 resize_magnification_scale;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
//  ACTIVE: *_small textures (PHOSPHOR_MASK_RESIZE_MIPMAPPED_LUT undefined):
layout(set = 0, binding = 3) uniform sampler2D mask_grille_texture_small;
layout(set = 0, binding = 4) uniform sampler2D mask_slot_texture_small;
layout(set = 0, binding = 5) uniform sampler2D mask_shadow_texture_small;

void main()
{
    //  ACTIVE (PHOSPHOR_MASK_MANUALLY_RESIZE is on):
    //  Discard unneeded fragments in case our profile allows real branches.
    const float2 tile_uv_wrap = src_tex_uv_wrap;
    if(get_mask_sample_mode() < 0.5 &&
        tile_uv_wrap.y <= mask_resize_num_tiles)
    {
        static const float src_dy = 1.0/mask_resize_src_lut_size.y;
        const float2 src_tex_uv = frac(src_tex_uv_wrap);
        float3 pixel_color;
        //  mask_type is a runtime uniform (default 1.0 -> slot mask branch
        //  is what actually renders by default, but all three are reachable):
        if(mask_type < 0.5)
        {
            pixel_color = downsample_vertical_sinc_tiled(
                mask_grille_texture_small, src_tex_uv, mask_resize_src_lut_size,
                src_dy, resize_magnification_scale.y, 1.0);
        }
        else if(mask_type < 1.5)
        {
            pixel_color = downsample_vertical_sinc_tiled(
                mask_slot_texture_small, src_tex_uv, mask_resize_src_lut_size,
                src_dy, resize_magnification_scale.y, 1.0);
        }
        else
        {
            pixel_color = downsample_vertical_sinc_tiled(
                mask_shadow_texture_small, src_tex_uv, mask_resize_src_lut_size,
                src_dy, resize_magnification_scale.y, 1.0);
        }
        //  The input LUT was linear RGB, and so is our output:
        FragColor = float4(pixel_color, 1.0);
    }
    else
    {
        discard;
    }
}
