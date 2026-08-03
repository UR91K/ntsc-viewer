// ============================================================================
// FLATTENED SOURCE for crt-royale pass 8:
//   blurs/shaders/royale/blur9fast-horizontal.slang (alias HALATION_BLUR)
//   (+ vertex-shader-blur-fast-horizontal.h)
//
// Near-identical twin of pass 7 (blur9fast-vertical). Same bare
// `UBO { mat4 MVP }`, same gamma no-op reasoning (no FIRST_PASS/LAST_PASS),
// same tex2Dblur9fast() function -- reuse it from pass 7's flattened file.
// Only differences:
//   - Vertex shader computes dxdy via params.SourceSize/OutputSize directly
//     (equivalent math to pass 7's IN.video_size/IN.output_size, just
//     written without the compat_macros.inc IN alias) and zeroes the
//     VERTICAL component instead of horizontal (blur_dxdy = vec2(dxdy.x, 0.0)).
//   - Fragment shader samples `Source` directly by name instead of via the
//     `input_texture` alias (cosmetic only, #define input_texture Source is
//     still declared but unused in the body -- likely just an oversight in
//     the original source, not something I changed).
//   - This pass's output feeds HALATION_BLUR (aliased), read later by
//     brightpass (pass 12) and bloom-horizontal-reconstitute (pass 14).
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
// include/blur-functions.h -- tex2Dblur9fast(), same as pass 7
// ----------------------------------------------------------------------------

static const float blur9_std_dev = 1.7533203125;

float3 tex2Dblur9fast(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy, const float sigma)
{
    const float denom_inv = 0.5/(sigma*sigma);
    const float w0 = 1.0;
    const float w1 = exp(-1.0 * denom_inv);
    const float w2 = exp(-4.0 * denom_inv);
    const float w3 = exp(-9.0 * denom_inv);
    const float w4 = exp(-16.0 * denom_inv);
    const float weight_sum_inv = 1.0 / (w0 + 2.0 * (w1 + w2 + w3 + w4));
    const float w12 = w1 + w2;
    const float w34 = w3 + w4;
    const float w12_ratio = w2/w12;
    const float w34_ratio = w4/w34;
    float3 sum = float3(0.0,0.0,0.0);
    sum += w34 * tex2D_linearize(tex, tex_uv - (3.0 + w34_ratio) * dxdy).rgb;
    sum += w12 * tex2D_linearize(tex, tex_uv - (1.0 + w12_ratio) * dxdy).rgb;
    sum += w0 * tex2D_linearize(tex, tex_uv).rgb;
    sum += w12 * tex2D_linearize(tex, tex_uv + (1.0 + w12_ratio) * dxdy).rgb;
    sum += w34 * tex2D_linearize(tex, tex_uv + (3.0 + w34_ratio) * dxdy).rgb;
    return sum * weight_sum_inv;
}

float3 tex2Dblur9fast(const sampler2D tex, const float2 tex_uv,
    const float2 dxdy)
{
    return tex2Dblur9fast(tex, tex_uv, dxdy, blur9_std_dev);
}


// ----------------------------------------------------------------------------
// THE ACTUAL PASS 8 SHADER BODY
// blurs/shaders/royale/blur9fast-horizontal.slang + vertex-shader-blur-fast-horizontal.h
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

    const vec2 dxdy_scale = params.SourceSize.xy * params.OutputSize.zw;
	const vec2 dxdy = dxdy_scale * params.SourceSize.zw;
    //  This blur is horizontal-only, so zero out the vertical offset:
	blur_dxdy = vec2(dxdy.x, 0.0);
}

#pragma stage fragment
layout(location = 0) in vec2 tex_uv;
layout(location = 1) in vec2 blur_dxdy;
layout(location = 0) out vec4 FragColor;
layout(set = 0, binding = 2) uniform sampler2D Source;

void main()
{
	vec3 color = tex2Dblur9fast(Source, tex_uv, blur_dxdy);
    //  Encode and output the blurred image (passthrough, no FIRST/LAST_PASS):
   FragColor = encode_output(vec4(color, 1.0));
}
