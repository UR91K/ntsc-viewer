use bytemuck::{Pod, Zeroable};

pub const NTSC_PHASE_FLIP_HZ: f32 = 30000 as f32 / 1001 as f32;
// pub const NTSC_PHASE_FLIP_HZ: f32 = 101 as f32;

/// Subcarrier advance per composite sample, for 3-phase NTSC (pi/3 rad/sample
/// = 6 samples per subcarrier cycle). ntsc-adaptive's "Auto" phase mode
/// (`ntsc_phase = 1.0`) selects 3-phase for any source narrower than 300px,
/// i.e. essentially every retro-console resolution, so that's what we bake in.
/// The 2-phase value was 4pi/15 (7.5 samples/cycle).
pub const CHROMA_MOD_FREQ: f32 = std::f32::consts::PI / 3.0;

/// Anti-ringing strength (ntsc-adaptive `ntsc_ring`, default 0.5). Blends the
/// filtered luma toward a version clamped to the range of nearby *source*
/// luma, killing the overshoot the sharp FIR would otherwise produce at high
/// contrast edges. 0.0 disables.
pub const ANTI_RINGING: f32 = 0.5;

/// Chroma lowpass width scale (ntsc-adaptive `ntsc_cscale1`, default 1.0).
/// Divides the chroma tap spacing, so >1.0 narrows the chroma filter (less
/// color bleed) and <1.0 widens it (more bleed).
pub const CHROMA_SCALE_3PHASE: f32 = 1.0;

// Cross-talk knobs: how much luma bleeds into chroma (ARTIFACTING) and how
// much chroma bleeds into luma (FRINGING) during composite encode. 0.0 turns
// the corresponding bleed off (closer to S-Video); 1.0 is full composite
// cross-talk.
pub const ARTIFACTING: f32 = 1.0;
pub const FRINGING: f32 = 1.0;

const BRIGHTNESS: f32 = 1.0;
const SATURATION: f32 = 1.0;

const COMPOSITE_MIX_ROW0: [f32; 4] = [BRIGHTNESS, FRINGING, FRINGING, 0.0];
const COMPOSITE_MIX_ROW1: [f32; 4] = [ARTIFACTING, 2.0 * SATURATION, 0.0, 0.0];
const COMPOSITE_MIX_ROW2: [f32; 4] = [ARTIFACTING, 0.0, 2.0 * SATURATION, 0.0];

/// Fixed composite-sample density ceiling, independent of source resolution.
///
/// CHROMA_MOD_FREQ = 4pi/15 rad/sample already implies a fixed 7.5
/// samples-per-subcarrier-cycle ratio (2pi / (15/2) = 4pi/15). Real NTSC has
/// exactly 227.5 subcarrier cycles per scanline (Fsc/FH = 455/2), so a full
/// scanline at this ratio is 7.5 * 227.5 = 1706.25 samples. Applying the
/// standard ITU-R BT.601 active-line fraction (720/858) gives the active
/// (picture, non-blanking) sample count below.
pub const COMPOSITE_ACTIVE_SAMPLES: u32 = 1432;

/// The decode pass's FIR filter reaches 24 samples either side (3-phase tap
/// count), and its anti-ringing clamp reaches 8. Padding the
/// encode/composite grid by this many samples of real (mirrored) source
/// content past each edge means the filter never has to read a flat
/// clamped/discontinuous edge for any sample that ends up visible after crop.
pub const MARGIN_SAMPLES: u32 = 32;

/// For a given source image width, decide how many active composite samples
/// to encode at, and whether the encode pass should hard-hold each source
/// pixel (native) or resample it into the fixed grid (capped).
///
/// The classic dot-crawl/chroma-fringe look depends on each source pixel
/// producing a genuinely sharp (unblurred) transition in the composite
/// signal - that's what beats against the continuously-advancing subcarrier
/// phase to make the characteristic rainbow pattern. Pre-blurring source
/// pixels via a general resample (needed for arbitrary-width sources) kills
/// that effect. So: when a source image's exact 4x-native width already fits
/// under the fixed ceiling (i.e. classic/retro resolutions), reproduce the
/// original shader's exact behavior - composite width = width * 4, sampled
/// with hard point/nearest reads, one-to-one with source pixels. Only once
/// the source is wider than that native range do we fall back to the fixed
/// COMPOSITE_ACTIVE_SAMPLES grid with a filtered (non-aliasing) resample -
/// past that point there's no native pixel grid to preserve anyway.
pub enum EncodeMode {
    /// composite width == source width * 4, exact per-pixel correspondence.
    Native,
    /// composite width is fixed at COMPOSITE_ACTIVE_SAMPLES, source is
    /// resampled (filtered) into it.
    FixedGrid,
}

pub fn encode_mode(source_width: u32) -> EncodeMode {
    if source_width * 4 <= COMPOSITE_ACTIVE_SAMPLES {
        EncodeMode::Native
    } else {
        EncodeMode::FixedGrid
    }
}

pub fn active_samples_for(source_width: u32) -> u32 {
    match encode_mode(source_width) {
        EncodeMode::Native => source_width * 4,
        EncodeMode::FixedGrid => COMPOSITE_ACTIVE_SAMPLES,
    }
}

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
    /// 1.0 = average both field phases every fragment (static artifacting),
    /// 0.0 = encode at `frame_phase` only (artifacting oscillates frame to
    /// frame). See [`PhaseMode`].
    merge_fields: f32,
    _pad0: [f32; 3],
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
    anti_ringing: f32,
    chroma_scale: f32,
    _pad0: f32,
}

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
pub struct NtscResampleUniforms {
    decoded_size: [f32; 2],
    target_size: [f32; 2],
    /// Framebuffer x index of the first pixel covered by the render viewport.
    /// The vertical-resample pass uses this to turn its fragment's integer
    /// pixel coordinate into an exact source column - see the note in
    /// gpu_renderer_ntsc_vresample.wgsl. Unused by the other resample passes,
    /// which genuinely resample horizontally rather than passing through.
    origin_x: f32,
    _pad: [f32; 3],
}

/// Composite texture width (includes the margin padding) for a given active
/// sample count.
pub fn composite_width_padded(active_samples: u32) -> u32 {
    active_samples + 2 * MARGIN_SAMPLES
}

/// How the encode pass treats the two NTSC field phases.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PhaseMode {
    /// ntsc-adaptive `ntsc_fields` = Auto/merge: encode each fragment at
    /// *both* field phases and average. The result no longer depends on
    /// `frame_phase` at all, so the artifacting pattern sits still.
    Static,
    /// The original single-phase behavior: encode only at the current
    /// `frame_phase`, which flips at [`NTSC_PHASE_FLIP_HZ`], so the
    /// artifacting/dot-crawl oscillates frame to frame.
    Oscillating,
}

impl PhaseMode {
    fn merge_fields(self) -> f32 {
        match self {
            PhaseMode::Static => 1.0,
            PhaseMode::Oscillating => 0.0,
        }
    }

    pub fn toggled(self) -> Self {
        match self {
            PhaseMode::Static => PhaseMode::Oscillating,
            PhaseMode::Oscillating => PhaseMode::Static,
        }
    }
}

/// Which of the two field phase positions (0 or 1) a given moment in time
/// falls on. Only affects the output in [`PhaseMode::Oscillating`].
pub fn frame_phase_at(elapsed_ms: f64) -> f32 {
    let elapsed_seconds = (elapsed_ms * 0.001) as f32;
    (elapsed_seconds * NTSC_PHASE_FLIP_HZ).floor().rem_euclid(2.0)
}

pub fn build_encode_uniforms(
    active_samples: u32,
    h: u32,
    frame_phase: f32,
    phase_mode: PhaseMode,
) -> NtscEncodeUniforms {
    let padded = composite_width_padded(active_samples);
    NtscEncodeUniforms {
        source_size: [active_samples as f32, h as f32],
        output_size: [padded as f32, h as f32],
        frame_phase,
        chroma_mod_freq: CHROMA_MOD_FREQ,
        source_uv: [
            padded as f32 / active_samples as f32,
            -(MARGIN_SAMPLES as f32) / active_samples as f32,
        ],
        merge_fields: phase_mode.merge_fields(),
        _pad0: [0.0; 3],
        mix_row0: COMPOSITE_MIX_ROW0,
        mix_row1: COMPOSITE_MIX_ROW1,
        mix_row2: COMPOSITE_MIX_ROW2,
    }
}

pub fn build_decode_uniforms(active_samples: u32, h: u32) -> NtscDecodeUniforms {
    let padded = composite_width_padded(active_samples);
    NtscDecodeUniforms {
        source_size: [padded as f32, h as f32],
        crop: [
            active_samples as f32 / padded as f32,
            MARGIN_SAMPLES as f32 / padded as f32,
        ],
        gamma_exp: 1.1,
        anti_ringing: ANTI_RINGING,
        chroma_scale: CHROMA_SCALE_3PHASE,
        _pad0: 0.0,
    }
}

pub fn build_resample_uniforms(
    decoded_w: u32,
    decoded_h: u32,
    target_w: f32,
    target_h: f32,
    viewport_x: f32,
) -> NtscResampleUniforms {
    NtscResampleUniforms {
        decoded_size: [decoded_w as f32, decoded_h as f32],
        target_size: [target_w, target_h],
        // First pixel whose center falls inside the viewport.
        origin_x: (viewport_x - 0.5).ceil().max(0.0),
        _pad: [0.0; 3],
    }
}
