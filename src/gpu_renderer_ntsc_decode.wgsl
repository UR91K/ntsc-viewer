// NTSC reconstruction filters, taken verbatim from ntsc-adaptive's pass2.
// Index TAPS is the center tap; index i applies at a distance of (TAPS - i)
// composite samples either side.
//
// Both pairs are stored at the 2-phase tap count (32) so one loop can serve
// either. The 3-phase filters are natively 24-tap, so their first 8 entries
// are zero padding - the loop skips that dead range rather than sampling it.
// Which pair is live is chosen by `two_phase`, and it must agree with the
// encode pass's subcarrier: each pair is designed for one particular
// samples-per-subcarrier-cycle ratio (7.5 for 2-phase, 6 for 3-phase).
//
// Neither pair is relied on to be pre-normalized (the 3-phase ones sum to
// ~0.98); the loop divides by the accumulated weight, as the original does.
const TAPS: i32 = 32;
// Distance at which the 3-phase filters start being nonzero.
const TAPS_3PHASE: i32 = 24;

const LUMA_FILTER_3: array<f32, 33> = array<f32, 33>(
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    -0.000012020, -0.000022146, -0.000013155, -0.000012020, -0.000049979,
    -0.000113940, -0.000122150, -0.000005612, 0.000170516, 0.000237199,
    0.000169640, 0.000285688, 0.000984574, 0.002018683, 0.002002275,
    -0.005909882, -0.012049081, -0.018222860, -0.022606931, 0.002460860,
    0.035868225, 0.084016453, 0.135563500, 0.175261268, 0.220176552
);
const CHROMA_FILTER_3: array<f32, 33> = array<f32, 33>(
    0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    -0.000118847, -0.000271306, -0.000502642, -0.000930833, -0.001451013,
    -0.002064744, -0.002700432, -0.003241276, -0.003524948, -0.003350284,
    -0.002491729, -0.000721149, 0.002164659, 0.006313635, 0.011789103,
    0.018545660, 0.026414396, 0.035100710, 0.044196567, 0.053207202,
    0.061590275, 0.068803602, 0.074356193, 0.077856564, 0.079052396
);

const LUMA_FILTER_2: array<f32, 33> = array<f32, 33>(
    -0.000174844, -0.000205844, -0.000149453, -0.000051693, 0.000000000,
    -0.000066171, -0.000245058, -0.000432928, -0.000472644, -0.000252236,
    0.000198929, 0.000687058, 0.000944112, 0.000803467, 0.000363199,
    0.000013422, 0.000253402, 0.001339461, 0.002932972, 0.003983485,
    0.003026683, -0.001102056, -0.008373026, -0.016897700, -0.022914480,
    -0.021642347, -0.008863273, 0.017271957, 0.054921920, 0.098342579,
    0.139044281, 0.168055832, 0.178571429
);
const CHROMA_FILTER_2: array<f32, 33> = array<f32, 33>(
    0.001384762, 0.001678312, 0.002021715, 0.002420562, 0.002880460,
    0.003406879, 0.004004985, 0.004679445, 0.005434218, 0.006272332,
    0.007195654, 0.008204665, 0.009298238, 0.010473450, 0.011725413,
    0.013047155, 0.014429548, 0.015861306, 0.017329037, 0.018817382,
    0.020309220, 0.021785952, 0.023227857, 0.024614500, 0.025925203,
    0.027139546, 0.028237893, 0.029201910, 0.030015081, 0.030663170,
    0.031134640, 0.031420995, 0.031517031
);

// Per-tap (luma, chroma) weight for whichever pair is selected.
fn tap_weight(i: i32, two_phase: f32) -> vec2<f32> {
    return mix(
        vec2<f32>(LUMA_FILTER_3[i], CHROMA_FILTER_3[i]),
        vec2<f32>(LUMA_FILTER_2[i], CHROMA_FILTER_2[i]),
        two_phase,
    );
}

struct DecodeUniforms {
    source_size: vec2<f32>,
    crop: vec2<f32>,
    gamma_exp: f32,
    anti_ringing: f32,
    chroma_scale: f32,
    two_phase: f32,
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

    // In 3-phase the first (TAPS - TAPS_3PHASE) entries are zero padding, so
    // start past them rather than paying for taps that contribute nothing.
    // The bound is uniform across the draw, so this costs no divergence.
    var first = TAPS - TAPS_3PHASE;
    if (uniforms.two_phase > 0.5) {
        first = 0;
    }

    for (var i: i32 = first; i < TAPS; i = i + 1) {
        let dist = f32(TAPS - i);
        let dl = vec2<f32>(dist * one_x, 0.0);
        let dc = vec2<f32>(dist * one_x_chroma, 0.0);

        let luma_sum =
            textureSample(t_source, s_source, input.uv + dl).x +
            textureSample(t_source, s_source, input.uv - dl).x;
        let chroma_sum =
            textureSample(t_source, s_source, input.uv + dc).yz +
            textureSample(t_source, s_source, input.uv - dc).yz;

        let lc = tap_weight(i, uniforms.two_phase);
        let w = vec3<f32>(lc.x, lc.y, lc.y);
        wsum += w;
        signal += vec3<f32>(luma_sum, chroma_sum.x, chroma_sum.y) * w;
    }

    let center_lc = tap_weight(TAPS, uniforms.two_phase);
    let w_center = vec3<f32>(center_lc.x, center_lc.y, center_lc.y);
    // Each loop weight was applied to two samples (one either side), hence the
    // doubling before adding the single center tap.
    wsum = wsum + wsum + w_center;
    signal += textureSample(t_source, s_source, input.uv).xyz * w_center;
    signal = signal / wsum;

    // Both of these belong to the 3-phase path only: the pre-clamp is what the
    // reference shader applies ahead of its anti-ringing step, and the 2-phase
    // pipeline had neither. Clipping the filtered luma there would crush the
    // overshoot its wider, un-anti-ringed filters are supposed to produce.
    if (uniforms.anti_ringing > 0.05) {
        signal.x = clamp(signal.x, 0.0, 1.0);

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