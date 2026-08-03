// ============================================================================
// FLATTENED SOURCE for crt-royale pass 10:
//   crt-royale-mask-resize-horizontal.slang (alias MASK_RESIZE)
//
// HEADERS ALREADY COVERED: everything from pass 4 (compat_macros.inc,
// user-settings.h, derived-settings-and-constants.h, bind-shader-params.h)
// PLUS from pass 9: get_resized_mask_tile_size(), tex2Dlod0try(), the
// max_sinc_resize_samples_m4/mask_min_allowed_tile_size constants, and the
// CALCULATE_R_COORD_FOR_4_SAMPLES / CALCULATE_SINC_RESAMPLE_WEIGHTS /
// UPDATE_COLOR_AND_WEIGHT_SUMS macros (all reusable verbatim -- same
// resolved config: USE_SINGLE_STATIC_LOOP active, Lanczos window active).
//
// NEW FOR THIS PASS: downsample_horizontal_sinc_tiled() -- the horizontal
// twin of pass 9's downsample_vertical_sinc_tiled(), plus its
// HORIZONTAL_SINC_RESAMPLE_LOOP_BODY macro (vertical one from pass 9 doesn't
// apply here).
//
// RESOLUTION NOTES (same reasoning as pass 9, repeated because it changes
// the branch taken):
//
//   - PHOSPHOR_MASK_MANUALLY_RESIZE is ON -> the manual-resize fragment body
//     is ACTIVE; the bare `discard;` fallback is dead.
//   - get_mask_sample_mode() defaults to 0.0 (runtime uniform) -> fragments
//     within mask_resize_num_tiles are NOT discarded by default. Runtime-
//     adjustable, not compile-time dead.
//   - Unlike pass 9, this pass does NOT branch on mask_type at all -- it
//     just resizes whatever MASK_RESIZE-vertical (pass 9) already wrote
//     horizontally. The mask-type selection only happens once, in pass 9.
//   - This pass reads directly from `Source` (pass 9's output), single
//     texture binding -- no separate small/large LUT bindings here, since
//     pass 9 already picked and sampled the LUT.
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
// crt-royale/src/phosphor-mask-resizing.h -- NEW piece for this pass
// ----------------------------------------------------------------------------

//  Horizontal twin of pass 9's VERTICAL_SINC_RESAMPLE_LOOP_BODY:
    #define HORIZONTAL_SINC_RESAMPLE_LOOP_BODY                                 \
        CALCULATE_R_COORD_FOR_4_SAMPLES;                                       \
        const float3 new_sample0 = tex2Dlod0try(tex,                       \
            float2(tex_uv_r.x, tex_uv.y)).rgb;                                 \
        const float3 new_sample1 = tex2Dlod0try(tex,                       \
            float2(tex_uv_r.y, tex_uv.y)).rgb;                                 \
        const float3 new_sample2 = tex2Dlod0try(tex,                       \
            float2(tex_uv_r.z, tex_uv.y)).rgb;                                 \
        const float3 new_sample3 = tex2Dlod0try(tex,                       \
            float2(tex_uv_r.w, tex_uv.y)).rgb;                                 \
        UPDATE_COLOR_AND_WEIGHT_SUMS;

float3 downsample_horizontal_sinc_tiled(const sampler2D tex,
    const float2 tex_uv, const float2 tex_size, const float dr,
    const float magnification_scale, const float tile_size_uv_r)
{
    //  Differences from downsample_vertical_sinc_tiled (pass 9):
    //  1.) dr and tile_size_uv_r are NOT static consts here (they vary with
    //      runtime video/texture size in the horizontal dimension).
    //  2.) "vertical" param to get_first_texel_tile_uv_and_dist is false.
    //  3.) Uses the horizontal loop body above.
    //  ACTIVE (USE_SINGLE_STATIC_LOOP): samples is a compile-time constant.
    static const int samples = int(max_sinc_resize_samples_m4);

    const float input_tiles_per_texture_r = 1.0/tile_size_uv_r;
    const float2 first_texel_tile_r_and_dist = get_first_texel_tile_uv_and_dist(
        tex_uv, tex_size, dr, input_tiles_per_texture_r, samples, false);
    const float4 first_texel_tile_uv_rrrr = first_texel_tile_r_and_dist.xxxx;
    const float4 first_dist_unscaled = first_texel_tile_r_and_dist.yyyy;
    const float tile_dr = dr * input_tiles_per_texture_r;

    int i_base = 0;
    float4 weight_sum = float4(0.0);
    float3 pixel_color = float3(0.0);
    static const int i_step = 4;
    //  ACTIVE (BREAK_LOOPS_INTO_PIECES undefined -- flat loop):
    for(int i = 0; i < samples; i += i_step)
    {
        HORIZONTAL_SINC_RESAMPLE_LOOP_BODY;
    }
    const float2 weight_sum_reduce = weight_sum.xy + weight_sum.zw;
    const float3 scalar_weight_sum = float3(weight_sum_reduce.x +
        weight_sum_reduce.y);
    return (pixel_color/scalar_weight_sum);
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 10 SHADER BODY
// crt/shaders/crt-royale/src/crt-royale-mask-resize-horizontal.slang
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 src_tex_uv_wrap;
layout(location = 1) out vec2 tile_uv_wrap;
layout(location = 2) out vec2 resize_magnification_scale;
layout(location = 3) out vec2 src_dxdy;
layout(location = 4) out vec2 tile_size_uv;
layout(location = 5) out vec2 input_tiles_per_texture;

void main()
{
   gl_Position = global.MVP * Position;
   float2 tex_uv = TexCoord.xy;
	//  First estimate the viewport size (the user will get the wrong number of
    //  triads if it's wrong and mask_specify_num_triads is 1.0/true).
    const float2 estimated_viewport_size =
        IN.output_size / mask_resize_viewport_scale;
    //  We probably estimated the viewport size and MASK_RESIZE output size
    //  differently last pass, so do not swear they were the same.
    const float2 mask_resize_tile_size = get_resized_mask_tile_size(
        estimated_viewport_size, IN.output_size, false);

    const float2 output_tiles_this_pass = IN.output_size / mask_resize_tile_size;
    const float2 output_video_uv = tex_uv * IN.texture_size / IN.video_size;
    tile_uv_wrap = output_video_uv * output_tiles_this_pass;

    //  Get the texel size of an input tile and related values:
    const float2 input_tile_size = float2(min(
        mask_resize_src_lut_size.x, IN.video_size.x), mask_resize_tile_size.y);
    tile_size_uv = input_tile_size / IN.texture_size;
    input_tiles_per_texture = IN.texture_size / input_tile_size;

    //  Derive [wrapped] texture uv coords from [wrapped] tile uv coords:
    src_tex_uv_wrap = tile_uv_wrap * tile_size_uv;

    resize_magnification_scale = mask_resize_tile_size / input_tile_size;
    src_dxdy = float2(1.0/IN.texture_size.x, 0.0);
}

#pragma stage fragment
layout(location = 0) in vec2 src_tex_uv_wrap;
layout(location = 1) in vec2 tile_uv_wrap;
layout(location = 2) in vec2 resize_magnification_scale;
layout(location = 3) in vec2 src_dxdy;
layout(location = 4) in vec2 tile_size_uv;
layout(location = 5) in vec2 input_tiles_per_texture;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
#define input_texture Source

void main()
{
    //  ACTIVE (PHOSPHOR_MASK_MANUALLY_RESIZE is on):
    //  Discard unneeded fragments in case our profile allows real branches.
    const float2 tile_uv_wrap = tile_uv_wrap;
    if(get_mask_sample_mode() < 0.5 &&
        max(tile_uv_wrap.x, tile_uv_wrap.y) <= mask_resize_num_tiles)
    {
        const float src_dx = src_dxdy.x;
        const float2 src_tex_uv = frac(src_tex_uv_wrap);
        const float3 pixel_color = downsample_horizontal_sinc_tiled(input_texture,
            src_tex_uv, IN.texture_size, src_dxdy.x,
            resize_magnification_scale.x, tile_size_uv.x);
        //  The input LUT was linear RGB, and so is our output:
        FragColor = float4(pixel_color, 1.0);
    }
    else
    {
        discard;
    }
}
