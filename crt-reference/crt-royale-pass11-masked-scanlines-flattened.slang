// ============================================================================
// FLATTENED SOURCE for crt-royale pass 11:
//   crt-royale-scanlines-horizontal-apply-mask.slang -> ....h
//   (alias MASKED_SCANLINES)
//
// HEADERS ALREADY COVERED: compat_macros.inc, user-settings.h,
// derived-settings-and-constants.h, bind-shader-params.h, scanline-functions.h
// (get_convergence_offsets_x_vector, sample_rgb_scanline_horizontal, etc.),
// gamma-management.h. Also reusing get_resized_mask_tile_size(),
// tex2Dlod0try(), and the sinc-resize constants from pass 9's flattened file
// (get_mask_sampling_parameters() below calls get_resized_mask_tile_size()).
//
// NEW FOR THIS PASS: get_mask_sampling_parameters() and
// convert_phosphor_tile_uv_wrap_to_tex_uv() from phosphor-mask-resizing.h.
// bloom-functions.h is #included by the original source but is NOT included
// below -- see the PHOSPHOR_BLOOM_FAKE note below for why it's entirely dead
// weight for this pass.
//
// *** BIG SIMPLIFICATION FOR THIS PRESET ***
// PHOSPHOR_BLOOM_FAKE is never #defined anywhere your loaded preset touches
// -- it's only used by the alternate "*-fake-bloom.slang" pass variants
// (crt-royale-scanlines-horizontal-apply-mask-fake-bloom.slang etc.), which
// crt-royale-ntsc-composite.slangp does NOT reference. That means the ENTIRE
// fake-bloom blend block in main() below (roughly lines 228-306 of the
// original source -- blend_ratio math, phosphor_blur_approx, halation-based
// diffusion blending, the works) is DEAD CODE for this preset. The live
// fragment shader is just:
//     pixel_color = phosphor_emission_dim;
//     FragColor = encode_output(float4(pixel_color, 1.0));
// I've kept the dead block in below (marked) in case you ever want to
// compare against the fake-bloom variant, but you can delete it outright.
// Since it's dead, get_mask_amplify()/get_min_sigma_to_blur_triad()/
// get_center_weight() (all from bloom-functions.h, only called inside that
// dead block) are never called either -- that's why bloom-functions.h isn't
// pulled in here at all.
//
// OTHER RESOLUTION NOTES:
//
//   - INTEGRATED_GRAPHICS_COMPATIBILITY_MODE is off -> MASK_RESIZEtexture
//     resolves to the MASK_RESIZE alias (pass 10's output), not Source.
//   - tex2Dtiled_mask_linearize(): PHOSPHOR_MASK_MANUALLY_RESIZE is on, and
//     both ANISOTROPIC_TILING_COMPAT_TEX2DLOD/TEX2DBIAS are undefined (same
//     as always in this preset) -> it always resolves to a plain
//     tex2D_linearize(tex, tex_uv) call. I inlined that directly below
//     instead of keeping the wrapper, since every branch collapses to the
//     same thing.
//   - PHOSPHOR_MASK_MANUALLY_RESIZE is on -> the vertex shader's
//     mask_resize_texture_size/mask_resize_video_size come from the
//     get_mask_sample_mode()-branched ACTIVE path (not the static
//     mask_texture_large_size fallback), and the MASK_RESIZE texture
//     binding (9) IS declared.
//   - sample_orig_luts = get_mask_sample_mode() > 0.5 -- a RUNTIME uniform
//     comparison (mask_sample_mode_desired defaults to 0.0), so by default
//     this is FALSE: the fragment shader samples the RESIZED mask
//     (MASK_RESIZE, pass 10's output) via tex2D_linearize, not the original
//     large LUT directly. Both branches are reachable at runtime though
//     (user can change Mask - Sample Mode), so neither is compile-time dead.
//   - mask_type defaults to 1.0 -> slot mask branch runs by default when
//     sample_orig_luts IS true (same as pass 9).
// ============================================================================

#version 450

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	vec4 VERTICAL_SCANLINESSize;
	vec4 BLOOM_APPROXSize;
	vec4 HALATION_BLURSize;
	vec4 MASK_RESIZESize;
} params;

#define VERTICAL_SCANLINEStexture VERTICAL_SCANLINES
#define VERTICAL_SCANLINEStexture_size params.VERTICAL_SCANLINESSize.xy
#define VERTICAL_SCANLINESvideo_size params.VERTICAL_SCANLINESSize.xy
#define BLOOM_APPROXtexture BLOOM_APPROX
#define BLOOM_APPROXtexture_size params.BLOOM_APPROXSize.xy
#define BLOOM_APPROXvideo_size params.BLOOM_APPROXSize.xy
#define HALATION_BLURtexture HALATION_BLUR
#define HALATION_BLURtexture_size params.HALATION_BLURSize.xy
#define HALATION_BLURvideo_size params.HALATION_BLURSize.xy
//  ACTIVE (INTEGRATED_GRAPHICS_COMPATIBILITY_MODE is off):
#define MASK_RESIZEtexture MASK_RESIZE
#define MASK_RESIZEtexture_size params.MASK_RESIZESize.xy
#define MASK_RESIZEvideo_size params.MASK_RESIZESize.xy

float bloom_approx_scale_x = params.OutputSize.x / params.SourceSize.y;
const float max_viewport_size_x = 1080.0*1024.0*(4.0/3.0);


// ----------------------------------------------------------------------------
// crt-royale/src/phosphor-mask-resizing.h -- NEW pieces for this pass
// (get_resized_mask_tile_size() itself is reused from pass 9's file)
// ----------------------------------------------------------------------------

float4 get_mask_sampling_parameters(const float2 mask_resize_texture_size,
    const float2 mask_resize_video_size, const float2 true_viewport_size,
    out float2 mask_tiles_per_screen)
{
    const float mask_sample_mode = get_mask_sample_mode();
    const float2 mask_resize_tile_size = get_resized_mask_tile_size(
        true_viewport_size, mask_resize_video_size, false);
    if(mask_sample_mode < 0.5)
    {
        //  Sample MASK_RESIZE: The resized tile is a fraction of the texture
        //  size and starts at a nonzero offset to allow for border texels:
        const float2 mask_tile_uv_size = mask_resize_tile_size /
            mask_resize_texture_size;
        const float2 skipped_tiles = mask_start_texels/mask_resize_tile_size;
        const float2 mask_tile_start_uv = skipped_tiles * mask_tile_uv_size;
        mask_tiles_per_screen = true_viewport_size / mask_resize_tile_size;
        return float4(mask_tile_start_uv, mask_tile_uv_size);
    }
    else
    {
        static const float2 mask_tile_uv_size = float2(1.0);
        static const float2 mask_tile_start_uv = float2(0.0);
        if(mask_sample_mode > 1.5)
        {
            mask_tiles_per_screen = true_viewport_size/mask_texture_large_size;
        }
        else
        {
            mask_tiles_per_screen = true_viewport_size / mask_resize_tile_size;
        }
        return float4(mask_tile_start_uv, mask_tile_uv_size);
    }
}

float2 convert_phosphor_tile_uv_wrap_to_tex_uv(const float2 tile_uv_wrap,
    const float4 mask_tile_start_uv_and_size)
{
    //  ACTIVE (get_mask_sample_mode() < 0.5 by default -> this branch):
    if(get_mask_sample_mode() < 0.5)
    {
        //  ANISOTROPIC_TILING_COMPAT_TILE_FLAT_TWICE is the only surviving
        //  tiling strategy in this preset (see pass 4 notes) -> ACTIVE:
        float2 tile_uv = frac(tile_uv_wrap * 0.5) * 2.0;
        //  ANISOTROPIC_TILING_COMPAT_FIX_DISCONTINUITIES is undefined in
        //  this preset, so the ddx/ddy discontinuity-fix block is DEAD and
        //  omitted here.
        const float2 mask_tex_uv = mask_tile_start_uv_and_size.xy +
            tile_uv * mask_tile_start_uv_and_size.zw;
        return mask_tex_uv;
    }
    else
    {
        return tile_uv_wrap;
    }
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 11 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-scanlines-horizontal-apply-mask.h
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 video_uv;
layout(location = 1) out vec2 scanline_tex_uv;
layout(location = 2) out vec2 blur3x3_tex_uv;
layout(location = 3) out vec2 halation_tex_uv;
layout(location = 4) out vec2 scanline_texture_size_inv;
layout(location = 5) out vec4 mask_tile_start_uv_and_size;
layout(location = 6) out vec2 mask_tiles_per_screen;

void main()
{
   gl_Position = global.MVP * Position;
   float2 tex_uv = TexCoord;
	//  Our various input textures use different coords.
    video_uv = tex_uv * IN.texture_size/IN.video_size;
    scanline_texture_size_inv =
        float2(1.0, 1.0)/VERTICAL_SCANLINEStexture_size;
    scanline_tex_uv = video_uv * VERTICAL_SCANLINESvideo_size *
        scanline_texture_size_inv;
    blur3x3_tex_uv = video_uv * BLOOM_APPROXvideo_size /
        BLOOM_APPROXtexture_size;
    halation_tex_uv = video_uv * HALATION_BLURvideo_size /
        HALATION_BLURtexture_size;

    //  Get a consistent name for the final mask texture size. Sample mode 0
    //  uses the manually resized mask; ACTIVE branch (PHOSPHOR_MASK_MANUALLY_RESIZE on):
    const float mask_sample_mode = get_mask_sample_mode();
    const float2 mask_resize_texture_size = mask_sample_mode < 0.5 ?
        MASK_RESIZEtexture_size : mask_texture_large_size;
    const float2 mask_resize_video_size = mask_sample_mode < 0.5 ?
        MASK_RESIZEvideo_size : mask_texture_large_size;
    //  Compute mask tile dimensions, starting points, etc.:
    mask_tile_start_uv_and_size = get_mask_sampling_parameters(
        mask_resize_texture_size, mask_resize_video_size, IN.output_size,
        mask_tiles_per_screen);
}

#pragma stage fragment
layout(location = 0) in vec2 video_uv;
layout(location = 1) in vec2 scanline_tex_uv;
layout(location = 2) in vec2 blur3x3_tex_uv;
layout(location = 3) in vec2 halation_tex_uv;
layout(location = 4) in vec2 scanline_texture_size_inv;
layout(location = 5) in vec4 mask_tile_start_uv_and_size;
layout(location = 6) in vec2 mask_tiles_per_screen;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
layout(set = 0, binding = 3) uniform sampler2D mask_grille_texture_large;
layout(set = 0, binding = 4) uniform sampler2D mask_slot_texture_large;
layout(set = 0, binding = 5) uniform sampler2D mask_shadow_texture_large;
layout(set = 0, binding = 6) uniform sampler2D VERTICAL_SCANLINES;
layout(set = 0, binding = 7) uniform sampler2D BLOOM_APPROX;
layout(set = 0, binding = 8) uniform sampler2D HALATION_BLUR;
//  ACTIVE binding (PHOSPHOR_MASK_MANUALLY_RESIZE is on):
layout(set = 0, binding = 9) uniform sampler2D MASK_RESIZE;

void main()
{
    //  This pass: Sample (misconverged?) scanlines to the final horizontal
    //  resolution, apply halation (bouncing electrons), and apply the
    //  phosphor mask. Output is dim from scanline auto-dim, mask dimming,
    //  and low gamma (no fake-bloom compensation -- see notes above).

    const float3 scanline_color_dim = sample_rgb_scanline_horizontal(
        VERTICAL_SCANLINEStexture, scanline_tex_uv,
        VERTICAL_SCANLINEStexture_size, scanline_texture_size_inv);
    const float auto_dim_factor = levels_autodim_temp;

    //  Sample the phosphor mask:
    const float2 tile_uv_wrap = video_uv * mask_tiles_per_screen;
    const float2 mask_tex_uv = convert_phosphor_tile_uv_wrap_to_tex_uv(
        tile_uv_wrap, mask_tile_start_uv_and_size);
    float3 phosphor_mask_sample;
    //  RUNTIME branch (mask_sample_mode_desired defaults to 0.0 -> FALSE by
    //  default; both sides are reachable via the Mask - Sample Mode param):
    const bool sample_orig_luts = get_mask_sample_mode() > 0.5;
    if(sample_orig_luts)
    {
        if(mask_type < 0.5)
        {
            phosphor_mask_sample = tex2D_linearize(
                mask_grille_texture_large, mask_tex_uv).rgb;
        }
        else if(mask_type < 1.5)
        {
            phosphor_mask_sample = tex2D_linearize(
                mask_slot_texture_large, mask_tex_uv).rgb;
        }
        else
        {
            phosphor_mask_sample = tex2D_linearize(
                mask_shadow_texture_large, mask_tex_uv).rgb;
        }
    }
    else
    {
        //  ACTIVE by default: sample the resized mask (tex2Dtiled_mask_linearize
        //  collapses to a plain tex2D_linearize for this preset -- see notes):
        phosphor_mask_sample = tex2D_linearize(
            MASK_RESIZEtexture, mask_tex_uv).rgb;
    }

    //  Sample the halation texture (auto-dim to match the scanlines), and
    //  account for convergence offsets already baked into halation_tex_uv:
    const float3 halation_color = tex2D_linearize(
        HALATION_BLURtexture, halation_tex_uv).rgb;

    //  Apply halation: desaturate and blend based on global.halation_weight
    //  (default 0.0 -> halation contributes nothing by default, but it's a
    //  runtime uniform, not compile-time dead):
    const float3 halation_intensity_dim =
        float3(dot(halation_color, float3(auto_dim_factor/3.0)));
    const float3 electron_intensity_dim = lerp(scanline_color_dim,
        halation_intensity_dim, global.halation_weight);

    //  Apply the phosphor mask:
    const float3 phosphor_emission_dim = electron_intensity_dim *
        phosphor_mask_sample;

    //  DEAD BLOCK for this preset (PHOSPHOR_BLOOM_FAKE never #defined --
    //  see notes at top). Kept for reference only; delete when porting.
    #ifdef PHOSPHOR_BLOOM_FAKE
		#define PHOSPHOR_BLOOM_FAKE_WITH_SIMPLE_BLEND
        #ifdef PHOSPHOR_BLOOM_FAKE_WITH_SIMPLE_BLEND
            static const float blur_contrast = 1.05;
        #else
            static const float blur_contrast = 1.0;
        #endif
        const float mask_amplify = get_mask_amplify();
        const float undim_factor = 1.0/auto_dim_factor;
        const float3 phosphor_emission =
            phosphor_emission_dim * undim_factor * mask_amplify;
        const float3 electron_intensity = electron_intensity_dim * undim_factor;
        const float3 phosphor_blur_approx_soft = tex2D_linearize(
            BLOOM_APPROXtexture, blur3x3_tex_uv).rgb;
        const float3 phosphor_blur_approx = lerp(phosphor_blur_approx_soft,
            electron_intensity, 0.1) * blur_contrast;
        const float3 phosphor_blur_underestimate =
            phosphor_blur_approx * bloom_underestimate_levels;
        const float3 area_max_underestimate =
            phosphor_blur_underestimate * mask_amplify;
        #ifdef PHOSPHOR_BLOOM_FAKE_WITH_SIMPLE_BLEND
            const float3 blend_ratio_temp =
                (area_max_underestimate - float3(1.0, 1.0, 1.0)) /
                (area_max_underestimate - phosphor_blur_underestimate);
        #else
            const float desired_triad_size = lerp(global.mask_triad_size_desired,
                IN.output_size.x/global.mask_num_triads_desired,
                global.mask_specify_num_triads);
            const float bloom_sigma = get_min_sigma_to_blur_triad(
                desired_triad_size, bloom_diff_thresh);
            const float center_weight = get_center_weight(bloom_sigma);
            const float3 max_area_contribution_approx =
                max(float3(0.0, 0.0, 0.0), phosphor_blur_approx -
                center_weight * phosphor_emission);
            const float3 area_contrib_underestimate =
                bloom_underestimate_levels * max_area_contribution_approx;
            const float3 blend_ratio_temp =
                ((float3(1.0, 1.0, 1.0) - area_contrib_underestimate) /
                area_max_underestimate - float3(1.0, 1.0, 1.0)) / (center_weight - 1.0);
        #endif
        const float3 blend_ratio_clamped = max(clamp(blend_ratio_temp, 0.0, 1.0), 0.0);
        const float3 blend_ratio = lerp(blend_ratio_clamped, float3(1.0,1.0,1.0), global.bloom_excess);
        const float3 phosphor_emission_unclipped =
            lerp(phosphor_emission, phosphor_blur_approx, blend_ratio);
        const float3 pixel_color = lerp(phosphor_emission_unclipped,
            halation_color, global.diffusion_weight);
    #else
        //  ACTIVE for this preset:
        const float3 pixel_color = phosphor_emission_dim;
    #endif
    //  Encode if necessary, and output.
    FragColor = encode_output(float4(pixel_color, 1.0));
}
