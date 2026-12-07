//! RNNoise (nnnoiseless) on the microphone. Swift calls this once per 10 ms frame.
use nnnoiseless::{DenoiseState, FRAME_SIZE};

pub struct Denoise {
    state: Box<DenoiseState<'static>>,
}

impl Denoise {
    fn new() -> Self {
        Self {
            state: DenoiseState::new(),
        }
    }

    /// Swift only calls this for 48 kHz mono frames of exactly FRAME_SIZE samples.
    fn process(&mut self, samples: &mut [f32]) {
        if samples.len() != FRAME_SIZE {
            return;
        }
        let mut input = [0.0f32; FRAME_SIZE];
        input.copy_from_slice(samples);
        let mut output = [0.0f32; FRAME_SIZE];
        self.state.process_frame(&mut output, &input);
        samples.copy_from_slice(&output);
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn kowrk_denoise_new() -> *mut Denoise {
    Box::into_raw(Box::new(Denoise::new()))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn kowrk_denoise_free(handle: *mut Denoise) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}

/// Denoises `frames` mono float samples in place. False when the layout is unsupported.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kowrk_denoise_process(
    handle: *mut Denoise,
    samples: *mut f32,
    frames: usize,
) -> bool {
    let Some(state) = (unsafe { handle.as_mut() }) else {
        return false;
    };
    if frames != FRAME_SIZE || samples.is_null() {
        return false;
    }
    let slice = unsafe { std::slice::from_raw_parts_mut(samples, frames) };
    state.process(slice);
    true
}

/// RNNoise speech probability for 480 samples of mono 48 kHz PCM expressed as f32.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn kowrk_vad_probability(
    handle: *mut Denoise,
    samples: *const f32,
    frames: usize,
) -> f32 {
    let Some(detector) = (unsafe { handle.as_mut() }) else {
        return -1.0;
    };
    if frames != FRAME_SIZE || samples.is_null() {
        return -1.0;
    }
    let input = unsafe { std::slice::from_raw_parts(samples, frames) };
    let mut output = [0.0; FRAME_SIZE];
    detector.state.process_frame(&mut output, input)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vad_silence_and_bad_layout() {
        let mut detector = Denoise::new();
        let input = [0.0; FRAME_SIZE];
        unsafe {
            assert!(kowrk_vad_probability(&mut detector, input.as_ptr(), FRAME_SIZE) < 0.55);
            assert_eq!(
                kowrk_vad_probability(&mut detector, input.as_ptr(), 0),
                -1.0
            );
        }
    }

    #[test]
    fn silence_stays_silent_and_frames_are_processed() {
        let mut state = Denoise::new();
        let mut samples = [0.0f32; FRAME_SIZE];
        state.process(&mut samples);
        assert!(samples.iter().all(|sample| sample.abs() < 1e-6));
    }
}
