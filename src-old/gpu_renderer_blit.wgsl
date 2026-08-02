// Stage 1 of the final resample: horizontal windowed-sinc (Lanczos-3)
// reconstruction of the decoded NTSC signal to the target width, but with a
// *hard* (nearest-row) vertical selection - this intentionally keeps
// scanlines as discrete blocks rather than blending them. Rendered at
// `block_height` (an integer multiple of the source scanline count) rather
// than the final target height; stage 2 (gpu_renderer_ntsc_vresample.wgsl)
// does a mild vertical downscale from block_height to the true target
// height, which is what actually produces the thin anti-aliased seam at each
// line boundary instead of a smear across the whole line.

struct ResampleUniforms {
    decoded_size: vec2<f32>,
    // .y here is block_height (see file comment above), not the final
    // target height.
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

// Horizontal windowed-sinc reconstruction of one decoded-texture row (integer
// texel row `row`) evaluated at fractional column `src_x`.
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

    let src_x = input.uv.x * decoded_w - 0.5;
    let src_row = clamp(i32(floor(input.uv.y * decoded_h)), 0, i32(decoded_h) - 1);
    let row_v = (f32(src_row) + 0.5) / decoded_h;

    let color = resample_row(src_row, src_x, decoded_w, row_v);
    return vec4<f32>(color, 1.0);
}
