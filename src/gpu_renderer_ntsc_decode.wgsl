// 3-phase NTSC reconstruction filters, taken verbatim from ntsc-adaptive's
// pass2 (`luma_filter_3_phase` / `chroma_filter_3_phase`). Index TAPS is the
// center tap; index i applies at a distance of (TAPS - i) composite samples
// either side. Unlike the 2-phase pair these are *not* pre-normalized (they
// each sum to ~0.98-1.00), so the loop below divides by the accumulated
// weight exactly as the original does.
const TAPS: i32 = 24;
const LUMA_FILTER: array<f32, 25> = array<f32, 25>(
    -0.000012020, -0.000022146, -0.000013155, -0.000012020, -0.000049979,
    -0.000113940, -0.000122150, -0.000005612, 0.000170516, 0.000237199,
    0.000169640, 0.000285688, 0.000984574, 0.002018683, 0.002002275,
    -0.005909882, -0.012049081, -0.018222860, -0.022606931, 0.002460860,
    0.035868225, 0.084016453, 0.135563500, 0.175261268, 0.220176552
);
const CHROMA_FILTER: array<f32, 25> = array<f32, 25>(
    -0.000118847, -0.000271306, -0.000502642, -0.000930833, -0.001451013,
    -0.002064744, -0.002700432, -0.003241276, -0.003524948, -0.003350284,
    -0.002491729, -0.000721149, 0.002164659, 0.006313635, 0.011789103,
    0.018545660, 0.026414396, 0.035100710, 0.044196567, 0.053207202,
    0.061590275, 0.068803602, 0.074356193, 0.077856564, 0.079052396
);

struct DecodeUniforms {
    source_size: vec2<f32>,
    crop: vec2<f32>,
    gamma_exp: f32,
    anti_ringing: f32,
    chroma_scale: f32,
    _pad0: f32,
};

@group(0) @binding(0) var t_source: texture_2d<f32>;
@group(0) @binding(1) var s_source: sampler;
@group(0) @binding(2) var<uniform> uniforms: DecodeUniforms;

struct VertOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
}

fn srgb_channel_to_linear(value: f32) -> f32 {
    if (value <= 0.04045) {
        return value / 12.92;
    }
    return pow((value + 0.055) / 1.055, 2.4);
}

fn srgb_to_linear(color: vec3<f32>) -> vec3<f32> {
    let clamped = max(color, vec3<f32>(0.0));
    return vec3<f32>(
        srgb_channel_to_linear(clamped.r),
        srgb_channel_to_linear(clamped.g),
        srgb_channel_to_linear(clamped.b),
    );
}

fn yiq2rgb(yiq: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(
        yiq.x + 0.9560 * yiq.y + 0.6210 * yiq.z,
        yiq.x - 0.2720 * yiq.y - 0.6474 * yiq.z,
        yiq.x - 1.1060 * yiq.y + 1.7046 * yiq.z,
    );
}

@vertex
fn vs_main(@builtin(vertex_index) i: u32) -> VertOut {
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

    let cropped = vec2<f32>(uv[i].x * uniforms.crop.x + uniforms.crop.y, uv[i].y);

    var out: VertOut;
    out.pos = vec4(xy[i], 0.0, 1.0);
    out.uv = cropped - vec2(0.5 / uniforms.source_size.x, 0.0);
    return out;
}

@fragment
fn fs_main(input: VertOut) -> @location(0) vec4<f32> {
    let one_x = 1.0 / uniforms.source_size.x;
    // Chroma taps are spaced independently of luma taps so the color lowpass
    // can be widened/narrowed on its own (ntsc_cscale1).
    let one_x_chroma = one_x / uniforms.chroma_scale;

    var signal = vec3<f32>(0.0);
    var wsum = vec3<f32>(0.0);

    for (var i: i32 = 0; i < TAPS; i = i + 1) {
        let dist = f32(TAPS - i);
        let dl = vec2<f32>(dist * one_x, 0.0);
        let dc = vec2<f32>(dist * one_x_chroma, 0.0);

        let luma_sum =
            textureSample(t_source, s_source, input.uv + dl).x +
            textureSample(t_source, s_source, input.uv - dl).x;
        let chroma_sum =
            textureSample(t_source, s_source, input.uv + dc).yz +
            textureSample(t_source, s_source, input.uv - dc).yz;

        let w = vec3<f32>(LUMA_FILTER[i], CHROMA_FILTER[i], CHROMA_FILTER[i]);
        wsum += w;
        signal += vec3<f32>(luma_sum, chroma_sum.x, chroma_sum.y) * w;
    }

    let w_center = vec3<f32>(LUMA_FILTER[TAPS], CHROMA_FILTER[TAPS], CHROMA_FILTER[TAPS]);
    // Each loop weight was applied to two samples (one either side), hence the
    // doubling before adding the single center tap.
    wsum = wsum + wsum + w_center;
    signal += textureSample(t_source, s_source, input.uv).xyz * w_center;
    signal = signal / wsum;

    signal.x = clamp(signal.x, 0.0, 1.0);

    if (uniforms.anti_ringing > 0.05) {
        // Bound the filtered luma by the clean source luma (carried in alpha
        // by the encode pass) at +/-1 and +/-2 source pixels. One source pixel
        // is 4 composite samples in Native encode mode; in FixedGrid mode the
        // grid is decoupled from source pixels anyway, and 4 samples remains
        // the right neighborhood scale since it matches the encode density
        // the filters were designed around.
        let rdx = vec2<f32>(4.0 * one_x, 0.0);
        let a = textureSample(t_source, s_source, input.uv - 2.0 * rdx).a;
        let b = textureSample(t_source, s_source, input.uv - rdx).a;
        let c = textureSample(t_source, s_source, input.uv + 2.0 * rdx).a;
        let d = textureSample(t_source, s_source, input.uv + rdx).a;
        let e = textureSample(t_source, s_source, input.uv).a;

        let lo = min(min(min(a, b), min(c, d)), e);
        let hi = max(max(max(a, b), max(c, d)), e);

        signal.x = mix(signal.x, clamp(signal.x, lo, hi), uniforms.anti_ringing);
    }

    let rgb = max(yiq2rgb(signal), vec3<f32>(0.0));
    let display_rgb = pow(rgb, vec3<f32>(uniforms.gamma_exp));
    return vec4<f32>(srgb_to_linear(display_rgb), 1.0);
}