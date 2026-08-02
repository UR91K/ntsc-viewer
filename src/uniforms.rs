use bytemuck::{Pod, Zeroable};

pub const NTSC_PHASE_FLIP_HZ: f32 = 30000 as f32 / 1001 as f32;
// pub const NTSC_PHASE_FLIP_HZ: f32 = 101 as f32;

/// Subcarrier advance per composite sample, for 3-phase NTSC (pi/3 rad/sample
/// = 6 samples per subcarrier cycle). ntsc-adaptive's "Auto" phase mode
/// (`ntsc_phase = 1.0`) selects 3-phase for any source narrower than 300px,
/// i.e. essentially every retro-console resolution, so that's what we bake in.
pub const CHROMA_MOD_FREQ: f32 = std::f32::consts::PI / 3.0;

/// 2-phase subcarrier advance: 4pi/15 rad/sample = 7.5 samples per cycle.
/// Only used by [`PhaseMode::TwoPhase`].
pub const CHROMA_MOD_FREQ_2PHASE: f32 = 4.0 * std::f32::consts::PI / 15.0;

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
    /// 1.0 selects the 2-phase line/frame cadence (pi per scanline, pi per
    /// frame); 0.0 the 3-phase one (2pi/3 per scanline and per frame).
    two_phase: f32,
    _pad0: [f32; 2],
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
    /// Selects the 32-tap 2-phase reconstruction filter pair instead of the
    /// 24-tap 3-phase one. Must track the encode pass's subcarrier: each
    /// filter pair is designed for its own samples-per-cycle ratio.
    two_phase: f32,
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

// The WGSL side of each of these declares the same fields in the same order,
// padded with scalars rather than vectors so the offsets agree. A silent
// mismatch shows up as garbled uniforms at runtime, not a compile error, so
// pin the sizes here.
const _: () = assert!(std::mem::size_of::<NtscEncodeUniforms>() == 96);
const _: () = assert!(std::mem::size_of::<NtscDecodeUniforms>() == 32);

/// Which NTSC subcarrier cadence the pipeline runs, and how it treats the two
/// field phases.
///
/// The first two are 3-phase (2pi/3 per scanline, 3-line cycle, 6 composite
/// samples per subcarrier cycle) and differ only in field merging. [`TwoPhase`]
/// is the pre-3-phase pipeline: a coarser subcarrier and a much wider chroma
/// reconstruction filter, which is what made 1-pixel dither fuse into flat
/// color. Those two are not independent knobs - each decode filter pair is
/// designed for one samples-per-cycle ratio, so the subcarrier, the line/frame
/// cadence, and the filter taps all switch together.
///
/// [`TwoPhase`]: PhaseMode::TwoPhase
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PhaseMode {
    /// ntsc-adaptive `ntsc_fields` = Auto/merge: encode each fragment at
    /// *both* field phases and average. The result no longer depends on
    /// `frame_phase` at all, so the artifacting pattern sits still.
    Static,
    /// 3-phase without merging: encode only at the current `frame_phase`,
    /// which flips at [`NTSC_PHASE_FLIP_HZ`]. The two frames sit 2pi/3 apart,
    /// so the artifacting rotates in hue rather than inverting.
    Oscillating,
    /// The original 2-phase pipeline: pi per scanline on a 2-line cycle, pi
    /// per frame (so alternate frames are exact chroma inversions - a much
    /// stronger crawl than [`Oscillating`]), the 7.5-samples/cycle
    /// subcarrier, the 32-tap reconstruction filters, and no anti-ringing.
    /// Never merges - merging is a 3-phase-only feature in the reference
    /// shader.
    ///
    /// [`Oscillating`]: PhaseMode::Oscillating
    TwoPhase,
}

impl PhaseMode {
    fn merge_fields(self) -> f32 {
        match self {
            PhaseMode::Static => 1.0,
            PhaseMode::Oscillating | PhaseMode::TwoPhase => 0.0,
        }
    }

    fn two_phase_flag(self) -> f32 {
        match self {
            PhaseMode::TwoPhase => 1.0,
            _ => 0.0,
        }
    }

    fn chroma_mod_freq(self) -> f32 {
        match self {
            PhaseMode::TwoPhase => CHROMA_MOD_FREQ_2PHASE,
            _ => CHROMA_MOD_FREQ,
        }
    }

    /// The old pipeline had no anti-ringing clamp, and its wider filters
    /// weren't designed against one - keep it off so 2-phase reproduces the
    /// old output rather than a sharpened version of it.
    fn anti_ringing(self) -> f32 {
        match self {
            PhaseMode::TwoPhase => 0.0,
            _ => ANTI_RINGING,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            PhaseMode::Static => "3-phase static",
            PhaseMode::Oscillating => "3-phase oscillating",
            PhaseMode::TwoPhase => "2-phase (legacy)",
        }
    }

    pub fn next(self) -> Self {
        match self {
            PhaseMode::Static => PhaseMode::Oscillating,
            PhaseMode::Oscillating => PhaseMode::TwoPhase,
            PhaseMode::TwoPhase => PhaseMode::Static,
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
        chroma_mod_freq: phase_mode.chroma_mod_freq(),
        source_uv: [
            padded as f32 / active_samples as f32,
            -(MARGIN_SAMPLES as f32) / active_samples as f32,
        ],
        merge_fields: phase_mode.merge_fields(),
        two_phase: phase_mode.two_phase_flag(),
        _pad0: [0.0; 2],
        mix_row0: COMPOSITE_MIX_ROW0,
        mix_row1: COMPOSITE_MIX_ROW1,
        mix_row2: COMPOSITE_MIX_ROW2,
    }
}

pub fn build_decode_uniforms(
    active_samples: u32,
    h: u32,
    phase_mode: PhaseMode,
) -> NtscDecodeUniforms {
    let padded = composite_width_padded(active_samples);
    NtscDecodeUniforms {
        source_size: [padded as f32, h as f32],
        crop: [
            active_samples as f32 / padded as f32,
            MARGIN_SAMPLES as f32 / padded as f32,
        ],
        gamma_exp: 1.1,
        anti_ringing: phase_mode.anti_ringing(),
        chroma_scale: CHROMA_SCALE_3PHASE,
        two_phase: phase_mode.two_phase_flag(),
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
