// Stage 2 of the final resample: a pure vertical Lanczos-3 *downscale* from
// the hard-edged `block_height` intermediate (see gpu_renderer_blit.wgsl)
// down to the true target height. Horizontal is a 1:1 passthrough - widths
// already match. Because block_height is only a small integer multiple of
// target_height (e.g. 1200 -> 1080), this only has to shave off a small
// fraction, so the result stays visually close to hard scanlines with a thin
// anti-aliased seam at each line boundary instead of a smear across the
// whole line.

struct VResampleUniforms {
    // .y is block_height, the height of the stage-1 intermediate texture.
    block_size: vec2<f32>,
    target_size: vec2<f32>,
};

@group(0) @binding(0) var t_scene: texture_2d<f32>;
@group(0) @binding(1) var s_scene: sampler;
@group(0) @binding(2) var<uniform> uniforms: VResampleUniforms;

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

@fragment
fn fs_main(input: VertOut) -> @location(0) vec4<f32> {
    let block_h = uniforms.block_size.y;
    let target_h = uniforms.target_size.y;
    // Downscale ratio (>= 1): how many block-space texels one target pixel
    // covers. Widening the kernel by this factor is the standard
    // scale-adjusted Lanczos treatment for minification (keeps the filter
    // properly band-limiting instead of just sparsely resampling).
    let ratio = max(block_h / target_h, 1.0);

    let center = input.uv.y * block_h - 0.5;
    let radius = min(i32(ceil(LANCZOS_A * ratio)), MAX_RADIUS);

    var sum = vec3<f32>(0.0);
    var weight_total = 0.0;
    for (var t = -radius; t <= radius; t = t + 1) {
        let tap = center + f32(t);
        let w = lanczos_weight((tap - center) / ratio);
        let row = clamp(i32(floor(tap)), 0, i32(block_h) - 1);
        let uv = vec2<f32>(input.uv.x, (f32(row) + 0.5) / block_h);
        sum += textureSample(t_scene, s_scene, uv).rgb * w;
        weight_total += w;
    }

    return vec4<f32>(sum / max(weight_total, 1e-5), 1.0);
}
