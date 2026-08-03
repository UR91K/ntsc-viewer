// ============================================================================
// FLATTENED SOURCE for crt-royale pass 5:
//   crt-royale-scanlines-vertical-interlacing.slang
//
// HEADERS OMITTED per your request -- this pass pulls in the exact same
// chain as pass 4 (compat_macros.inc, user-settings.h,
// derived-settings-and-constants.h [+ user-cgp-constants.h],
// bind-shader-params.h, scanline-functions.h [+ special-functions.h],
// gamma-management.h), just in a different #include order. Header guards
// mean the resolved content is identical either way -- reuse what you
// already have from crt-royale-pass4-linearize-flattened.slang.
//
// Pass-specific resolution notes (things that differ from pass 4):
//
//   - This pass does NOT #define FIRST_PASS or LAST_PASS. In
//     gamma-management.h that means:
//       linearize_input      = false   (tex2D_linearize() is now a plain
//                                        texture fetch, no gamma decode --
//                                        pass 4 already linearized the input)
//       gamma_encode_output   = false   (encode_output() is a passthrough)
//     So both tex2D_linearize() and encode_output() in this pass are
//     effectively no-ops on gamma; only the actual math matters.
//
//   - `beam_num_scanlines` is a plain `static const float = 3.0` from
//     user-settings.h -- it's NOT one of the uniforms bound in
//     bind-shader-params.h (unlike beam_min_sigma/beam_max_sigma/etc, which
//     ARE runtime uniforms). So of the five `beam_num_scanlines > N.5`
//     branches in the fragment shader below, only the
//     `beam_num_scanlines > 2.5` branch (the "3 scanlines: sample 1-or-4"
//     case) is ever live for this preset. The 4/5/6-scanline branches are
//     dead code you can delete outright when porting.
//
//   - `is_interlaced()` (called in the vertex shader) is gated on
//     `interlace_detect`, which IS a runtime uniform
//     (`global.interlace_detect_toggle`, default 1.0/true) -- so don't treat
//     that one as compile-time-constant like beam_num_scanlines.
// ============================================================================

#version 450

//  Pass settings (neither FIRST_PASS nor LAST_PASS defined for this pass):

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
} params;

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 tex_uv;
layout(location = 1) out vec2 uv_step;                     //  uv size of a texel (x) and scanline (y)
layout(location = 2) out vec2 il_step_multiple;            //  (1, 1) = progressive, (1, 2) = interlaced
layout(location = 3) out float pixel_height_in_scanlines;  //  Height of an output pixel in scanlines

void main()
{
   gl_Position = global.MVP * Position;
   tex_uv = TexCoord * 1.00001;

	//  Detect interlacing: il_step_multiple indicates the step multiple between
    //  lines: 1 is for progressive sources, and 2 is for interlaced sources.
    float2 video_size_ = IN.video_size.xy;
    //  is_interlaced() branches on `interlace_detect`, which IS a runtime
    //  uniform (global.interlace_detect_toggle, default on) -- unlike
    //  beam_num_scanlines below, this is a genuine runtime toggle, not a
    //  compile-time-dead branch.
    const float y_step = 1.0 + float(is_interlaced(video_size_.y));
    il_step_multiple = float2(1.0, y_step);
    //  Get the uv tex coords step between one texel (x) and scanline (y):
    uv_step = il_step_multiple / IN.texture_size;

    //  We need the pixel height in scanlines for antialiased/integral sampling:
    const float ph = (video_size_.y / IN.output_size.y) /
        il_step_multiple.y;
    pixel_height_in_scanlines = ph;
}

#pragma stage fragment
#pragma format R8G8B8A8_SRGB
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec2 uv_step;                      //  uv size of a texel (x) and scanline (y)
layout(location = 2) in vec2 il_step_multiple;             //  (1, 1) = progressive, (1, 2) = interlaced
layout(location = 3) in float pixel_height_in_scanlines;   //  Height of an output pixel in scanlines
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
#define input_texture Source

void main()
{
    //  This pass: Sample multiple (misconverged?) scanlines to the final
    //  vertical resolution.  Temporarily auto-dim the output to avoid clipping.

    //  Read some attributes into local variables:
    float2 texture_size_ = IN.texture_size;
    float2 texture_size_inv = 1.0/texture_size_;
    float frame_count = float(IN.frame_count);
    const float ph = pixel_height_in_scanlines;

    //  Get the uv coords of the previous scanline (in this field), and the
    //  scanline's distance from this sample, in scanlines.
    float dist;
    const float2 scanline_uv = get_last_scanline_uv(tex_uv, texture_size_,
        texture_size_inv, il_step_multiple, frame_count, dist);
    //  Consider 2, 3, 4, or 6 scanlines numbered 0-5: The previous and next
    //  scanlines are numbered 2 and 3.  Get scanline colors colors (ignore
    //  horizontal sampling, since since IN.output_size.x = video_size.x).
    //  NOTE: Anisotropic filtering creates interlacing artifacts, which is why
    //  ORIG_LINEARIZED bobbed any interlaced input before this pass.
    const float2 v_step = float2(0.0, uv_step.y);
    //  tex2D_linearize() is a plain texture fetch here, no gamma decode:
    //  linearize_input == false for this pass (FIRST_PASS isn't #defined),
    //  since pass 4 (ORIG_LINEARIZED) already did the CRT gamma decode.
    const float3 scanline2_color = tex2D_linearize(input_texture, scanline_uv).rgb;
    const float3 scanline3_color =
        tex2D_linearize(input_texture, scanline_uv + v_step).rgb;
    float3 scanline0_color, scanline1_color, scanline4_color, scanline5_color,
        scanline_outside_color;
    float dist_round;

    //  beam_num_scanlines is a static const (=3.0 from user-settings.h), NOT
    //  one of the runtime uniforms in bind-shader-params.h -- so this branch
    //  selection is fixed at flatten time, not something the user can change
    //  live. Only the `> 2.5` branch below is ever taken; the three branches
    //  above it (4/5/6-scanline cases) are dead code for this preset.
    //  DEAD (needs beam_num_scanlines > 5.5, always false @ 3.0):
    if(beam_num_scanlines > 5.5)
    {
        scanline1_color =
            tex2D_linearize(input_texture, scanline_uv - v_step).rgb;
        scanline4_color =
            tex2D_linearize(input_texture, scanline_uv + 2.0 * v_step).rgb;
        scanline0_color =
            tex2D_linearize(input_texture, scanline_uv - 2.0 * v_step).rgb;
        scanline5_color =
            tex2D_linearize(input_texture, scanline_uv + 3.0 * v_step).rgb;
    }
    //  DEAD (needs beam_num_scanlines > 4.5, always false @ 3.0):
    else if(beam_num_scanlines > 4.5)
    {
        scanline1_color =
            tex2D_linearize(input_texture, scanline_uv - v_step).rgb;
        scanline4_color =
            tex2D_linearize(input_texture, scanline_uv + 2.0 * v_step).rgb;
        dist_round = round(dist);
        const float2 sample_0_or_5_uv_off =
            lerp(-2.0 * v_step, 3.0 * v_step, dist_round);
        scanline_outside_color = tex2D_linearize(
            input_texture, scanline_uv + sample_0_or_5_uv_off).rgb;
    }
    //  DEAD (needs beam_num_scanlines > 3.5, always false @ 3.0):
    else if(beam_num_scanlines > 3.5)
    {
        scanline1_color =
            tex2D_linearize(input_texture, scanline_uv - v_step).rgb;
        scanline4_color =
            tex2D_linearize(input_texture, scanline_uv + 2.0 * v_step).rgb;
    }
    //  ACTIVE (3.0 > 2.5 is true -- this is the only branch that runs):
    else if(beam_num_scanlines > 2.5)
    {
        //  dist is in [0, 1]
        dist_round = round(dist);
        const float2 sample_1or4_uv_off =
            lerp(-v_step, 2.0 * v_step, dist_round);
        scanline_outside_color = tex2D_linearize(
            input_texture, scanline_uv + sample_1or4_uv_off).rgb;
    }

    //  Compute scanline contributions, accounting for vertical convergence.
    //  Vertical convergence offsets are in units of current-field scanlines.
    //  dist2 means "positive sample distance from scanline 2, in scanlines:"
    float3 dist2 = float3(dist);
    if(beam_misconvergence)   // static const bool = true -> ACTIVE
    {
        const float3 convergence_offsets_vert_rgb =
            get_convergence_offsets_y_vector();
        dist2 = float3(dist) - convergence_offsets_vert_rgb;
    }
    //  Calculate {sigma, shape}_range outside of scanline_contrib so it's only
    //  done once per pixel (not 6 times) with runtime params.
	const float sigma_range = max(beam_max_sigma, beam_min_sigma) -
        beam_min_sigma;
	const float shape_range = max(beam_max_shape, beam_min_shape) -
        beam_min_shape;
    //  Calculate and sum final scanline contributions, starting with lines 2/3.
    const float3 scanline2_contrib = scanline_contrib(dist2,
        scanline2_color, ph, sigma_range, shape_range);
    const float3 scanline3_contrib = scanline_contrib(abs(float3(1.0,1.0,1.0) - dist2),
        scanline3_color, ph, sigma_range, shape_range);
    float3 scanline_intensity = scanline2_contrib + scanline3_contrib;

    //  Same dead/active split as above -- beam_num_scanlines == 3.0 (static),
    //  so only the `> 2.5` branch at the bottom ever executes.
    //  DEAD:
    if(beam_num_scanlines > 5.5)
    {
        const float3 scanline0_contrib =
            scanline_contrib(dist2 + float3(2.0,2.0,2.0), scanline0_color,
                ph, sigma_range, shape_range);
        const float3 scanline1_contrib =
            scanline_contrib(dist2 + float3(1.0,1.0,1.0), scanline1_color,
                ph, sigma_range, shape_range);
        const float3 scanline4_contrib =
            scanline_contrib(abs(float3(2.0,2.0,2.0) - dist2), scanline4_color,
                ph, sigma_range, shape_range);
        const float3 scanline5_contrib =
            scanline_contrib(abs(float3(3.0) - dist2), scanline5_color,
                ph, sigma_range, shape_range);
        scanline_intensity += scanline0_contrib + scanline1_contrib +
            scanline4_contrib + scanline5_contrib;
    }
    //  DEAD:
    else if(beam_num_scanlines > 4.5)
    {
        const float3 scanline1_contrib =
            scanline_contrib(dist2 + float3(1.0,1.0,1.0), scanline1_color,
                ph, sigma_range, shape_range);
        const float3 scanline4_contrib =
            scanline_contrib(abs(float3(2.0,2.0,2.0) - dist2), scanline4_color,
                ph, sigma_range, shape_range);
        const float3 dist0or5 = lerp(
            dist2 + float3(2.0,2.0,2.0), float3(3.0,3.0,3.0) - dist2, dist_round);
        const float3 scanline0or5_contrib = scanline_contrib(
            dist0or5, scanline_outside_color, ph, sigma_range, shape_range);
        scanline_intensity += scanline1_contrib + scanline4_contrib +
            scanline0or5_contrib;
    }
    //  DEAD:
    else if(beam_num_scanlines > 3.5)
    {
        const float3 scanline1_contrib =
            scanline_contrib(dist2 + float3(1.0,1.0,1.0), scanline1_color,
                ph, sigma_range, shape_range);
        const float3 scanline4_contrib =
            scanline_contrib(abs(float3(2.0,2.0,2.0) - dist2), scanline4_color,
                ph, sigma_range, shape_range);
        scanline_intensity += scanline1_contrib + scanline4_contrib;
    }
    //  ACTIVE:
    else if(beam_num_scanlines > 2.5)
    {
        const float3 dist1or4 = lerp(
            dist2 + float3(1.0,1.0,1.0), float3(2.0,2.0,2.0) - dist2, dist_round);
        const float3 scanline1or4_contrib = scanline_contrib(
            dist1or4, scanline_outside_color, ph, sigma_range, shape_range);
        scanline_intensity += scanline1or4_contrib;
    }

    //  Auto-dim the image to avoid clipping, encode if necessary, and output.
    //  levels_autodim_temp = 0.5 (static const, not a runtime param).
    //  encode_output() is a passthrough here: gamma_encode_output == false
    //  since LAST_PASS isn't #defined for this pass (this is pass 5 of 16).
    FragColor = encode_output(float4(scanline_intensity * levels_autodim_temp, 1.0));
}
