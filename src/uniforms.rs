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
//
// These are per-subcarrier, not global. The 3-phase pipeline runs them at
// ntsc-adaptive's full 1.0; the 2-phase pipeline ran at 0.5, and that halved
// cross-talk is a large part of why its output looks softer and less rainbowed
// - so [`Subcarrier::TwoPhase`] keeps its own value rather than inheriting the
// 3-phase one.
pub const ARTIFACTING_3PHASE: f32 = 1.0;
pub const FRINGING_3PHASE: f32 = 1.0;
pub const ARTIFACTING_2PHASE: f32 = 0.5;
pub const FRINGING_2PHASE: f32 = 0.5;

const BRIGHTNESS: f32 = 1.0;
const SATURATION: f32 = 1.0;

/// The 3x3 composite cross-talk matrix, as three vec4 rows (the 4th component
/// is padding). `artifacting` is the luma->chroma leak, `fringing` the
/// chroma->luma one.
const fn composite_mix(artifacting: f32, fringing: f32) -> [[f32; 4]; 3] {
    [
        [BRIGHTNESS, fringing, fringing, 0.0],
        [artifacting, 2.0 * SATURATION, 0.0, 0.0],
        [artifacting, 0.0, 2.0 * SATURATION, 0.0],
    ]
}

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

/// Which NTSC subcarrier cadence the pipeline runs.
///
/// Not a single knob but a bundle: each decode filter pair is designed for one
/// samples-per-subcarrier-cycle ratio, so the subcarrier frequency, the
/// per-scanline/per-frame cadence, the filter taps, the cross-talk strength and
/// the anti-ringing setting all switch together.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Subcarrier {
    /// ntsc-adaptive's 3-phase path: 2pi/3 per scanline on a 3-line cycle, 6
    /// composite samples per subcarrier cycle, 24-tap reconstruction filters,
    /// full cross-talk and anti-ringing enabled.
    ThreePhase,
    /// The pre-3-phase pipeline: pi per scanline on a 2-line cycle, the
    /// 7.5-samples/cycle subcarrier, the 32-tap reconstruction filters, half
    /// cross-talk and no anti-ringing. Its much wider chroma filter is what
    /// made 1-pixel dither fuse into flat color.
    TwoPhase,
}

/// How the two field phases are combined.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum FieldMode {
    /// ntsc-adaptive `ntsc_fields` = Auto/merge: encode each fragment at
    /// *both* field phases and average. The result no longer depends on
    /// `frame_phase` at all, so the artifacting pattern sits still.
    ///
    /// The two phases sit `step` apart, so how much survives the average
    /// depends on the subcarrier: 2pi/3 in 3-phase leaves a static residue,
    /// while 2-phase's pi makes the two exact inversions, cancelling the
    /// cross-talk outright (an S-Video-like image).
    Merged,
    /// Encode only at the current `frame_phase`, which flips at
    /// [`NTSC_PHASE_FLIP_HZ`], so the artifacting animates: a 120-degree hue
    /// rotation in 3-phase, a full chroma inversion (much stronger crawl) in
    /// 2-phase.
    Oscillating,
}

/// The two phase axes, freely combinable. [`Subcarrier`] picks the signal
/// cadence and its matching filters; [`FieldMode`] picks whether the result
/// sits still or crawls.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct PhaseMode {
    pub subcarrier: Subcarrier,
    pub field: FieldMode,
}

impl PhaseMode {
    pub const DEFAULT: Self = PhaseMode {
        subcarrier: Subcarrier::ThreePhase,
        field: FieldMode::Oscillating,
    };

    fn merge_fields(self) -> f32 {
        match self.field {
            FieldMode::Merged => 1.0,
            FieldMode::Oscillating => 0.0,
        }
    }

    fn two_phase_flag(self) -> f32 {
        match self.subcarrier {
            Subcarrier::TwoPhase => 1.0,
            Subcarrier::ThreePhase => 0.0,
        }
    }

    fn chroma_mod_freq(self) -> f32 {
        match self.subcarrier {
            Subcarrier::TwoPhase => CHROMA_MOD_FREQ_2PHASE,
            Subcarrier::ThreePhase => CHROMA_MOD_FREQ,
        }
    }

    /// The old pipeline had no anti-ringing clamp, and its wider filters
    /// weren't designed against one - keep it off so 2-phase reproduces the
    /// old output rather than a sharpened version of it.
    fn anti_ringing(self) -> f32 {
        match self.subcarrier {
            Subcarrier::TwoPhase => 0.0,
            Subcarrier::ThreePhase => ANTI_RINGING,
        }
    }

    fn composite_mix(self) -> [[f32; 4]; 3] {
        match self.subcarrier {
            Subcarrier::TwoPhase => composite_mix(ARTIFACTING_2PHASE, FRINGING_2PHASE),
            Subcarrier::ThreePhase => composite_mix(ARTIFACTING_3PHASE, FRINGING_3PHASE),
        }
    }

    pub fn label(self) -> String {
        let subcarrier = match self.subcarrier {
            Subcarrier::ThreePhase => "3-phase",
            Subcarrier::TwoPhase => "2-phase",
        };
        let field = match self.field {
            FieldMode::Merged => "merged",
            FieldMode::Oscillating => "oscillating",
        };
        format!("{subcarrier} {field}")
    }

    /// F8: merged <-> oscillating, leaving the subcarrier alone.
    pub fn toggle_field(self) -> Self {
        let field = match self.field {
            FieldMode::Merged => FieldMode::Oscillating,
            FieldMode::Oscillating => FieldMode::Merged,
        };
        PhaseMode { field, ..self }
    }

    /// F6: 3-phase <-> 2-phase, leaving the field mode alone.
    pub fn toggle_subcarrier(self) -> Self {
        let subcarrier = match self.subcarrier {
            Subcarrier::ThreePhase => Subcarrier::TwoPhase,
            Subcarrier::TwoPhase => Subcarrier::ThreePhase,
        };
        PhaseMode { subcarrier, ..self }
    }
}

/// Which of the two field phase positions (0 or 1) a given moment in time
/// falls on. Only affects the output in [`FieldMode::Oscillating`].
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
    let [mix_row0, mix_row1, mix_row2] = phase_mode.composite_mix();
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
        mix_row0,
        mix_row1,
        mix_row2,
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
