struct EncodeUniforms {
    source_size: vec2<f32>,
    output_size: vec2<f32>,
    frame_phase: f32,
    chroma_mod_freq: f32,
    source_uv: vec2<f32>,
    merge_fields: f32,
    two_phase: f32,
    // Scalars, not a vec2/vec3: a vector here would align mix_row0 to a
    // different offset than the Rust-side scalar padding does.
    _pad0: f32,
    _pad1: f32,
    mix_row0: vec4<f32>,
    mix_row1: vec4<f32>,
    mix_row2: vec4<f32>,
};

@group(0) @binding(0) var t_source: texture_2d<f32>;
@group(0) @binding(1) var s_source: sampler;
@group(0) @binding(2) var<uniform> uniforms: EncodeUniforms;

struct VertOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
}

fn linear_channel_to_srgb(value: f32) -> f32 {
    if (value <= 0.0031308) {
        return 12.92 * value;
    }
    return 1.055 * pow(value, 1.0 / 2.4) - 0.055;
}

fn linear_to_srgb(color: vec3<f32>) -> vec3<f32> {
    let clamped = max(color, vec3<f32>(0.0));
    return vec3<f32>(
        linear_channel_to_srgb(clamped.r),
        linear_channel_to_srgb(clamped.g),
        linear_channel_to_srgb(clamped.b),
    );
}

fn rgb2yiq(col: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(
        0.2989 * col.r + 0.5870 * col.g + 0.1140 * col.b,
        0.5959 * col.r - 0.2744 * col.g - 0.3216 * col.b,
        0.2115 * col.r - 0.5229 * col.g + 0.3114 * col.b,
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

    var out: VertOut;
    out.pos = vec4(xy[i], 0.0, 1.0);
    out.uv = uv[i];
    return out;
}

// One full composite cycle: modulate chroma onto the subcarrier, apply the
// cross-talk matrix (this is where artifacting/fringing happens), then
// demodulate back. Factored out because the MERGE step below runs it twice
// per fragment at opposite field phases.
fn modulate_demodulate(yiq: vec3<f32>, mod_phase: f32) -> vec3<f32> {
    let i_mod = cos(mod_phase);
    let q_mod = sin(mod_phase);

    let modulated = vec3<f32>(yiq.x, yiq.y * i_mod, yiq.z * q_mod);

    let y2 = dot(modulated, uniforms.mix_row0.xyz);
    let i2 = dot(modulated, uniforms.mix_row1.xyz);
    let q2 = dot(modulated, uniforms.mix_row2.xyz);

    return vec3<f32>(y2, i2 * i_mod, q2 * q_mod);
}

@fragment
fn fs_main(input: VertOut) -> @location(0) vec4<f32> {
    let source_uv = vec2<f32>(
        input.uv.x * uniforms.source_uv.x + uniforms.source_uv.y,
        input.uv.y,
    );
    let col = linear_to_srgb(textureSample(t_source, s_source, source_uv).rgb);
    let yiq = rgb2yiq(col);

    let pix_no = input.uv * uniforms.output_size;

    // 3-phase: the subcarrier start phase steps through a 3-scanline cycle
    // (2pi/3 per line). 2-phase: a 1-line pi flip. The same step also
    // separates the two field phases, so alternate frames are exact chroma
    // inversions in 2-phase and a 120-degree hue rotation in 3-phase.
    let step = mix(2.0943951, 3.14159265, uniforms.two_phase);
    let line_phase = mix(
        f32(u32(pix_no.y) % 3u),
        f32(u32(pix_no.y) & 1u),
        uniforms.two_phase,
    );
    let line_base = step * line_phase;
    let carrier = pix_no.x * uniforms.chroma_mod_freq;

    // Static mode = MERGE (ntsc-adaptive `ntsc_fields` = Auto, which enables
    // field merging whenever 3-phase is active): encode the same pixel at
    // both field phases and average. Averaging the two opposite-phase results
    // is what cancels the frame-to-frame chroma crawl - since frame_phase is
    // 0 or 1 and we always evaluate both, the output no longer depends on
    // which frame we're on at all, so the artifacting pattern sits still.
    //
    // Oscillating mode (merge_fields = 0) keeps only the current field's
    // phase, so the artifacting flips with frame_phase and the dot crawl
    // animates the way it did before merging was added.
    let phase_a = step * uniforms.frame_phase;
    let phase_b = step * (1.0 - uniforms.frame_phase);

    let signal_a = modulate_demodulate(yiq, line_base + phase_a + carrier);
    let signal_b = modulate_demodulate(yiq, line_base + phase_b + carrier);

    let signal = mix(signal_a, 0.5 * (signal_a + signal_b), uniforms.merge_fields);

    // Alpha carries the clean pre-cross-talk luma. The decode pass's
    // anti-ringing clamp bounds its filtered luma against *this*, not against
    // the composite signal, so the clamp range reflects the real source
    // contrast rather than the already-ringing filtered output.
    return vec4<f32>(signal, yiq.x);
}