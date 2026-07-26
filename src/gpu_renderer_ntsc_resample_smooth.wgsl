// Single-pass resample used when the target is being downscaled vertically
// (fewer output pixels than source scanlines, target_size.y < decoded_size.y).
// Below 1 output pixel per line there's no discrete "line" left to preserve,
// so this skips the hard-block/two-pass path entirely and does a plain
// smooth resample: horizontal windowed-sinc (Lanczos-3) reconstruction, and
// vertical windowed-sinc reconstruction/downscale with the kernel width
// adaptively widened by the downscale ratio (the standard scale-adjusted
// Lanczos treatment for minification, avoiding aliasing).

struct ResampleUniforms {
    decoded_size: vec2<f32>,
    target_size: vec2<f32>,
};

@group(0) @binding(0) var t_scene: texture_2d<f32>;
@group(0) @binding(1) var s_scene: sampler;
@group(0) @binding(2) var<uniform> uniforms: ResampleUniforms;

struct VertOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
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

const LANCZOS_A: f32 = 3.0;
const MAX_RADIUS: i32 = 12;

fn sinc(x: f32) -> f32 {
    if (abs(x) < 1e-5) {
        return 1.0;
    }
    let px = 3.14159265 * x;
    return sin(px) / px;
}

fn lanczos_weight(x: f32) -> f32 {
    if (abs(x) >= LANCZOS_A) {
        return 0.0;
    }
    return sinc(x) * sinc(x / LANCZOS_A);
}

fn resample_row(row: i32, src_x: f32, decoded_w: f32, row_v: f32) -> vec3<f32> {
    let x0 = floor(src_x);
    var sum = vec3<f32>(0.0);
    var weight_total = 0.0;
    let radius = i32(LANCZOS_A);
    for (var t = -radius + 1; t <= radius; t = t + 1) {
        let xt = x0 + f32(t);
        let w = lanczos_weight(src_x - xt);
        let uv = vec2<f32>((xt + 0.5) / decoded_w, row_v);
        sum += textureSample(t_scene, s_scene, uv).rgb * w;
        weight_total += w;
    }
    return sum / max(weight_total, 1e-5);
}

@fragment
fn fs_main(input: VertOut) -> @location(0) vec4<f32> {
    let decoded_w = uniforms.decoded_size.x;
    let decoded_h = uniforms.decoded_size.y;
    let target_h = uniforms.target_size.y;

    let src_x = input.uv.x * decoded_w - 0.5;

    let ratio = max(decoded_h / target_h, 1.0);
    let center = input.uv.y * decoded_h - 0.5;
    let base = floor(center);
    let radius = min(i32(ceil(LANCZOS_A * ratio)), MAX_RADIUS);

    var sum = vec3<f32>(0.0);
    var weight_total = 0.0;
    for (var t = -radius; t <= radius + 1; t = t + 1) {
        let row_f = base + f32(t);
        // Distance from the true fractional sample position to this row -
        // keeps the kernel phase-aligned. Using the loop index alone would
        // make the weights ignore where `center` sits inside its texel.
        let w = lanczos_weight((row_f - center) / ratio);
        let row = clamp(i32(row_f), 0, i32(decoded_h) - 1);
        let row_v = (f32(row) + 0.5) / decoded_h;
        sum += resample_row(row, src_x, decoded_w, row_v) * w;
        weight_total += w;
    }

    return vec4<f32>(sum / max(weight_total, 1e-5), 1.0);
}
