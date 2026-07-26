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
    // Framebuffer x index of the first pixel the viewport covers.
    origin_x: f32,
    // Three scalars rather than a vec3: vec3 would force 16-byte alignment
    // and push the struct to 48 bytes, mismatching the 32-byte Rust side.
    _pad0: f32,
    _pad1: f32,
    _pad2: f32,
};

@group(0) @binding(0) var t_scene: texture_2d<f32>;
// binding 1 is a sampler in the shared layout; this pass deliberately does
// not use one (see the column note in fs_main) and reads via textureLoad.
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

    // Horizontally this pass is a pure 1:1 passthrough - widths already
    // match, only the vertical axis is resampled. Take the column straight
    // from the fragment's integer pixel index rather than routing uv.x
    // through a sampler.
    //
    // This matters: the viewport is letterboxed to the image aspect and is
    // routinely *fractional* (e.g. 1422.9 wide) while the source texture has
    // an integer width (1423). Mapping through a float uv therefore isn't
    // identity but a slight rescale, and with a point sampler that rescale
    // can land two adjacent output pixels on the same source column - which
    // showed up as a single duplicated, unblurred column near the middle of
    // the frame, appearing and vanishing with the exact window/source width.
    // Indexing by pixel makes the passthrough exact by construction.
    let col = clamp(
        i32(input.pos.x) - i32(uniforms.origin_x),
        0,
        i32(uniforms.block_size.x) - 1,
    );

    let center = input.uv.y * block_h - 0.5;
    let base = floor(center);
    let radius = min(i32(ceil(LANCZOS_A * ratio)), MAX_RADIUS);

    var sum = vec3<f32>(0.0);
    var weight_total = 0.0;
    // Taps run one past `radius` on the high side because `base` is floored
    // from `center`, so the kernel's support sits asymmetrically around it.
    for (var t = -radius; t <= radius + 1; t = t + 1) {
        let row_f = base + f32(t);
        // Weight by the tap's distance from the true (fractional) sample
        // position. Measuring from `center` to the *row* is what keeps the
        // kernel phase-aligned; using the loop index alone would make the
        // weights independent of where `center` falls inside its texel and
        // effectively snap the filter to whole rows - which rendered
        // scanline blocks at uneven heights depending on their alignment.
        let w = lanczos_weight((row_f - center) / ratio);
        let row = clamp(i32(row_f), 0, i32(block_h) - 1);
        sum += textureLoad(t_scene, vec2<i32>(col, row), 0).rgb * w;
        weight_total += w;
    }

    return vec4<f32>(sum / max(weight_total, 1e-5), 1.0);
}
