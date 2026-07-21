use bytemuck::{Pod, Zeroable};

pub const NTSC_PHASE_FLIP_HZ: f32 = 29.97002997;
pub const CHROMA_MOD_FREQ: f32 = 4.0 * std::f32::consts::PI / 15.0;
const COMPOSITE_MIX_ROW0: [f32; 4] = [1.0, 1.0, 1.0, 0.0];
const COMPOSITE_MIX_ROW1: [f32; 4] = [1.0, 2.0, 0.0, 0.0];
const COMPOSITE_MIX_ROW2: [f32; 4] = [1.0, 0.0, 2.0, 0.0];

/// Fixed composite-sample density, independent of source image resolution.
///
/// CHROMA_MOD_FREQ = 4pi/15 rad/sample already implies a fixed 7.5
/// samples-per-subcarrier-cycle ratio (2pi / (15/2) = 4pi/15). Real NTSC has
/// exactly 227.5 subcarrier cycles per scanline (Fsc/FH = 455/2), so a full
/// scanline at this ratio is 7.5 * 227.5 = 1706.25 samples. Applying the
/// standard ITU-R BT.601 active-line fraction (720/858) gives the active
/// (picture, non-blanking) sample count below. This is the sample density the
/// existing 32-tap FIR filter and CHROMA_MOD_FREQ are implicitly tuned for;
/// previously it was (incorrectly) re-derived from source image width instead
/// of being fixed, which is why the NTSC look changed strength with input
/// resolution.
pub const COMPOSITE_ACTIVE_SAMPLES: u32 = 1432;

/// The decode pass's FIR filter reaches TAPS samples either side. Padding the
/// encode/composite grid by this many samples of real (mirrored) source
/// content past each edge means the filter never has to read a flat
/// clamped/discontinuous edge for any sample that ends up visible after crop.
pub const MARGIN_SAMPLES: u32 = 32;

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct NtscEncodeUniforms {
    source_size: [f32; 2],
    output_size: [f32; 2],
    frame_phase: f32,
    chroma_mod_freq: f32,
    // (scale, offset) applied to the fragment's own uv before sampling the
    // source image, so the padded margin columns sample real mirrored
    // source content instead of the fragment's own [0,1] range.
    source_uv: [f32; 2],
    mix_row0: [f32; 4],
    mix_row1: [f32; 4],
    mix_row2: [f32; 4],
}

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct NtscDecodeUniforms {
    source_size: [f32; 2],
    // (scale, offset) applied to the fullscreen quad's uv before sampling
    // the padded composite texture, cropping the output back down to the
    // active (unpadded) width.
    crop: [f32; 2],
    gamma_exp: f32,
    _pad0: f32,
}

/// Composite texture width (includes the margin padding), fixed regardless
/// of source image resolution.
pub fn composite_width_padded() -> u32 {
    COMPOSITE_ACTIVE_SAMPLES + 2 * MARGIN_SAMPLES
}

pub fn build_encode_uniforms(h: u32, elapsed_ms: f64) -> NtscEncodeUniforms {
    let elapsed_seconds = (elapsed_ms * 0.001) as f32;
    let frame_phase = (elapsed_seconds * NTSC_PHASE_FLIP_HZ).floor().rem_euclid(2.0);
    let padded = composite_width_padded();
    NtscEncodeUniforms {
        source_size: [COMPOSITE_ACTIVE_SAMPLES as f32, h as f32],
        output_size: [padded as f32, h as f32],
        frame_phase,
        chroma_mod_freq: CHROMA_MOD_FREQ,
        source_uv: [
            padded as f32 / COMPOSITE_ACTIVE_SAMPLES as f32,
            -(MARGIN_SAMPLES as f32) / COMPOSITE_ACTIVE_SAMPLES as f32,
        ],
        mix_row0: COMPOSITE_MIX_ROW0,
        mix_row1: COMPOSITE_MIX_ROW1,
        mix_row2: COMPOSITE_MIX_ROW2,
    }
}

pub fn build_decode_uniforms(h: u32) -> NtscDecodeUniforms {
    let padded = composite_width_padded();
    NtscDecodeUniforms {
        source_size: [padded as f32, h as f32],
        crop: [
            COMPOSITE_ACTIVE_SAMPLES as f32 / padded as f32,
            MARGIN_SAMPLES as f32 / padded as f32,
        ],
        gamma_exp: 1.1,
        _pad0: 0.0,
    }
}
