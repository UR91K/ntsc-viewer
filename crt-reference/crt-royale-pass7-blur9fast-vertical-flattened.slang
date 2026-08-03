// ============================================================================
// FLATTENED SOURCE for crt-royale pass 7:
//   blurs/shaders/royale/blur9fast-vertical.slang
//   (+ vertex-shader-blur-fast-vertical.h)
//
// STRUCTURALLY DIFFERENT FROM PASSES 4-6: this pass does NOT include
// user-settings.h / derived-settings-and-constants.h / bind-shader-params.h
// at all. Its UBO is just `mat4 MVP` -- none of the ~40 tunable uniforms
// (crt_gamma, mask_type, geom_*, etc.) exist in this pass's binding set.
// That means:
//   - OVERRIDE_DEVICE_GAMMA is NOT defined here (that #define only happens
//     inside bind-shader-params.h, which this pass never includes). So in
//     gamma-management.h, get_crt_gamma()/get_lcd_gamma() would fall back to
//     the static crt_reference_gamma_high/lcd_office_gamma constants instead
//     of uniform values -- but it doesn't matter, because...
//   - This pass defines NONE of FIRST_PASS/LAST_PASS/SIMULATE_CRT_ON_LCD
//     (they're all left commented in the source, unlike pass 4 which
//     actually defines FIRST_PASS+SIMULATE_CRT_ON_LCD). So exactly like
//     passes 5 and 6: linearize_input == false, gamma_encode_output ==
//     false. tex2D_linearize() inside tex2Dblur9fast() is a plain texture
//     fetch, and encode_output() is a passthrough.
//
// This is simply a generic reusable 1D vertical blur pass (blurs/ is a
// shared library, not crt-royale-specific) -- it has no dependency on any of
// the mask/geometry/scanline machinery from the other passes at all.
//
// NEW FOR THIS PASS: tex2Dblur9fast() (both overloads) from
// include/blur-functions.h. This is a DIFFERENT function from
// tex2Dblur3x3resize (pass 6) -- it's a "fast" 1D separable blur that
// exploits bilinear filtering to turn a 9-tap Gaussian into 5 texture reads
// (1 nearest + 4 linear), rather than a resize-capable one-pass 2D blur.
// blur9_std_dev = 1.7533203125 (static default, same source as blur3_std_dev
// in pass 6 -- OVERRIDE_BLUR_STD_DEVS/USE_BINOMIAL_BLUR_STD_DEVS are never
// #defined anywhere in this preset).
// ============================================================================

#version 450

layout(push_constant) uniform Push
{
	vec4 SourceSize;
	vec4 OriginalSize;
	vec4 OutputSize;
	uint FrameCount;
} params;

layout(std140, set = 0, binding = 0) uniform UBO
{
	mat4 MVP;
} global;


// ----------------------------------------------------------------------------
// include/blur-functions.h -- only what this pass needs
// ----------------------------------------------------------------------------

static const float blur9_std_dev = 1.7533203125;

///////////////////////////  FAST SEPARABLE BLURS  ///////////////////////////

float3 tex2Dblur9fast(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy, const float sigma)
{
    //  Returns a 1D 9x Gaussian blurred texture lookup using 1 nearest
    //  neighbor and 4 linear taps.
    const float denom_inv = 0.5/(sigma*sigma);
    const float w0 = 1.0;
    const float w1 = exp(-1.0 * denom_inv);
    const float w2 = exp(-4.0 * denom_inv);
    const float w3 = exp(-9.0 * denom_inv);
    const float w4 = exp(-16.0 * denom_inv);
    const float weight_sum_inv = 1.0 / (w0 + 2.0 * (w1 + w2 + w3 + w4));
    //  Calculate combined weights and linear sample ratios between texel pairs.
    const float w12 = w1 + w2;
    const float w34 = w3 + w4;
    const float w12_ratio = w2/w12;
    const float w34_ratio = w4/w34;
    //  Statically normalize weights, sum weighted samples, and return:
    float3 sum = float3(0.0,0.0,0.0);
    sum += w34 * tex2D_linearize(tex, tex_uv - (3.0 + w34_ratio) * dxdy).rgb;
    sum += w12 * tex2D_linearize(tex, tex_uv - (1.0 + w12_ratio) * dxdy).rgb;
    sum += w0 * tex2D_linearize(tex, tex_uv).rgb;
    sum += w12 * tex2D_linearize(tex, tex_uv + (1.0 + w12_ratio) * dxdy).rgb;
    sum += w34 * tex2D_linearize(tex, tex_uv + (3.0 + w34_ratio) * dxdy).rgb;
    return sum * weight_sum_inv;
}

//  3-arg wrapper -- the one this pass actually calls:
float3 tex2Dblur9fast(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy)
{
    return tex2Dblur9fast(tex, tex_uv, dxdy, blur9_std_dev);
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 7 SHADER BODY
// blurs/shaders/royale/blur9fast-vertical.slang + vertex-shader-blur-fast-vertical.h
// ----------------------------------------------------------------------------

#pragma stage vertex
layout(location = 0) in vec4 Position;
layout(location = 1) in vec2 TexCoord;
layout(location = 0) out vec2 tex_uv;
layout(location = 1) out vec2 blur_dxdy;

void main()
{
   gl_Position = global.MVP * Position;
   tex_uv = TexCoord;

	//  Get the uv sample distance between output pixels.  Blurs are not generic
    //  Gaussian resizers, and correct blurs require:
    //  1.) OutputSize.xy == SourceSize.xy * 2^m, where m is an integer <= 0.
    //  2.) mipmap_inputN = "true" for this pass in .cgp preset if m != 0
    //  3.) filter_linearN = "true" except for 1x scale nearest neighbor blurs
    const float2 dxdy_scale = IN.video_size/IN.output_size;
	const float2 dxdy = dxdy_scale/IN.texture_size;
    //  This blur is vertical-only, so zero out the horizontal offset:
	blur_dxdy = float2(0.0, dxdy.y);
}

#pragma stage fragment
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec2 blur_dxdy;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;
#define input_texture Source

void main()
{
	vec3 color = tex2Dblur9fast(input_texture, tex_uv, blur_dxdy);
    //  Encode and output the blurred image (passthrough, see notes above):
   FragColor = encode_output(float4(color, 1.0));
}
