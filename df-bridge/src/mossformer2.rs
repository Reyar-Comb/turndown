use std::f32::consts::PI;
use std::path::Path;
use std::sync::Arc;

use ndarray::Array3;
use num_complex::Complex32;
use ort::session::builder::AutoDevicePolicy;
use ort::session::Session;
use ort::value::TensorRef;
use realfft::{ComplexToReal, RealFftPlanner, RealToComplex};

const SR: f32 = 48000.0;
const WIN_LEN: usize = 1920;
const HOP: usize = 384;
const FFT_STFT: usize = 1920;
const STFT_BINS: usize = FFT_STFT / 2 + 1; // 961
const FFT_FBANK: usize = 2048;
const FBANK_BINS: usize = FFT_FBANK / 2 + 1; // 1025
const NUM_MELS: usize = 60;
const SCALE_IN: f32 = 32768.0;

const CONTEXT_FRAMES: usize = 80;
const STEP_FRAMES: usize = 16;
const LOOKAHEAD_FRAMES: usize = 4;

const STEP_SAMPLES: usize = STEP_FRAMES * HOP;
const AUDIO_BUF_LEN: usize = (CONTEXT_FRAMES - 1) * HOP + WIN_LEN;
const OLA_TAIL: usize = WIN_LEN - HOP;

pub struct MossFormer2Engine {
    session: Session,
    atten_lim_db: f32,

    hamming: Vec<f32>,
    mel_filters: Vec<Vec<(usize, f32)>>,

    fft_stft_fwd: Arc<dyn RealToComplex<f32>>,
    fft_stft_inv: Arc<dyn ComplexToReal<f32>>,
    fft_fbank_fwd: Arc<dyn RealToComplex<f32>>,

    audio_buf: Vec<f32>,
    ola_buf: Vec<f32>,
    ola_win_sq: Vec<f32>,

    // Reusable scratch buffers
    stft_frames: Vec<Vec<Complex32>>,
    fbank_raw: Vec<f32>,
    delta1: Vec<f32>,
    delta2: Vec<f32>,
    features: Array3<f32>,
    fbank_time: Vec<f32>,
    fbank_spec: Vec<Complex32>,
    fbank_scratch: Vec<Complex32>,
    stft_time: Vec<f32>,
    stft_scratch: Vec<Complex32>,
    inv_spec: Vec<Complex32>,
    inv_time: Vec<f32>,
    inv_scratch: Vec<Complex32>,
}

impl MossFormer2Engine {
    pub fn new(env: &ort::environment::Environment, model_path: &Path, atten_lim_db: f32) -> Option<Self> {
        // Use PreferCPU to avoid CoreML dynamic-shape rank mismatch on grouped attention.
        let session = Session::builder(env)
            .ok()?
            .with_auto_device(AutoDevicePolicy::PreferCPU)
            .ok()?
            .with_memory_pattern(false)
            .ok()?
            .with_intra_threads(4)
            .ok()?
            .commit_from_file(model_path)
            .ok()?;

        let mut planner = RealFftPlanner::<f32>::new();
        let fft_stft_fwd = planner.plan_fft_forward(FFT_STFT);
        let fft_stft_inv = planner.plan_fft_inverse(FFT_STFT);
        let fft_fbank_fwd = planner.plan_fft_forward(FFT_FBANK);

        let hamming: Vec<f32> = (0..WIN_LEN)
            .map(|n| 0.54 - 0.46 * (2.0 * PI * n as f32 / (WIN_LEN - 1) as f32).cos())
            .collect();

        let mel_filters = build_kaldi_mel_filterbank(SR, FFT_FBANK, NUM_MELS, 20.0, SR * 0.5);

        let fbank_scratch = fft_fbank_fwd.make_scratch_vec();
        let stft_scratch = fft_stft_fwd.make_scratch_vec();
        let inv_scratch = fft_stft_inv.make_scratch_vec();

        Some(Self {
            session,
            atten_lim_db: atten_lim_db.clamp(0.0, 100.0),
            hamming,
            mel_filters,
            fft_stft_fwd,
            fft_stft_inv,
            fft_fbank_fwd,
            audio_buf: vec![0.0; AUDIO_BUF_LEN],
            ola_buf: vec![0.0; STEP_SAMPLES + OLA_TAIL],
            ola_win_sq: vec![0.0; STEP_SAMPLES + OLA_TAIL],
            stft_frames: vec![vec![Complex32::new(0.0, 0.0); STFT_BINS]; CONTEXT_FRAMES],
            fbank_raw: vec![0.0; CONTEXT_FRAMES * NUM_MELS],
            delta1: vec![0.0; CONTEXT_FRAMES * NUM_MELS],
            delta2: vec![0.0; CONTEXT_FRAMES * NUM_MELS],
            features: Array3::<f32>::zeros((1, CONTEXT_FRAMES, NUM_MELS * 3)),
            fbank_time: vec![0.0; FFT_FBANK],
            fbank_spec: vec![Complex32::new(0.0, 0.0); FBANK_BINS],
            fbank_scratch,
            stft_time: vec![0.0; FFT_STFT],
            stft_scratch,
            inv_spec: vec![Complex32::new(0.0, 0.0); STFT_BINS],
            inv_time: vec![0.0; FFT_STFT],
            inv_scratch,
        })
    }

    pub fn chunk_frames(&self) -> usize {
        STEP_SAMPLES
    }

    pub fn latency_frames(&self) -> usize {
        LOOKAHEAD_FRAMES * HOP + WIN_LEN / 2
    }

    pub fn set_atten_lim(&mut self, db: f32) {
        self.atten_lim_db = db.clamp(0.0, 100.0);
    }

    pub fn process_interleaved(&mut self, input: &[f32], output: &mut [f32]) -> f32 {
        // 1. Shift rolling mono audio buffer left by STEP_SAMPLES and append Mid * 32768
        self.audio_buf.copy_within(STEP_SAMPLES..AUDIO_BUF_LEN, 0);
        let write_start = AUDIO_BUF_LEN - STEP_SAMPLES;
        for i in 0..STEP_SAMPLES {
            let mid = 0.5 * (input[i * 2] + input[i * 2 + 1]);
            self.audio_buf[write_start + i] = mid * SCALE_IN;
        }

        // 2. Compute Kaldi Fbank and STFT for all CONTEXT_FRAMES
        for t in 0..CONTEXT_FRAMES {
            let start = t * HOP;
            let frame = &self.audio_buf[start..start + WIN_LEN];

            for i in 0..WIN_LEN {
                self.stft_time[i] = frame[i] * self.hamming[i];
            }
            let _ = self.fft_stft_fwd.process_with_scratch(
                &mut self.stft_time,
                &mut self.stft_frames[t],
                &mut self.stft_scratch,
            );

            let mean = frame.iter().sum::<f32>() / WIN_LEN as f32;
            let x0 = frame[0] - mean;
            self.fbank_time[0] = x0 * (1.0 - 0.97) * self.hamming[0];
            let mut prev = x0;
            for i in 1..WIN_LEN {
                let xi = frame[i] - mean;
                self.fbank_time[i] = (xi - 0.97 * prev) * self.hamming[i];
                prev = xi;
            }
            for i in WIN_LEN..FFT_FBANK {
                self.fbank_time[i] = 0.0;
            }

            let _ = self.fft_fbank_fwd.process_with_scratch(
                &mut self.fbank_time,
                &mut self.fbank_spec,
                &mut self.fbank_scratch,
            );

            let base = t * NUM_MELS;
            for m in 0..NUM_MELS {
                let mut energy = 0.0f32;
                for &(bin, w) in &self.mel_filters[m] {
                    let c = self.fbank_spec[bin];
                    energy += (c.re * c.re + c.im * c.im) * w;
                }
                self.fbank_raw[base + m] = energy.max(1e-10).ln();
            }
        }

        // 3. Compute Delta and Delta-Delta
        compute_deltas(&self.fbank_raw, CONTEXT_FRAMES, NUM_MELS, &mut self.delta1);
        compute_deltas(&self.delta1, CONTEXT_FRAMES, NUM_MELS, &mut self.delta2);

        for t in 0..CONTEXT_FRAMES {
            let base = t * NUM_MELS;
            for m in 0..NUM_MELS {
                self.features[[0, t, m]] = self.fbank_raw[base + m];
                self.features[[0, t, NUM_MELS + m]] = self.delta1[base + m];
                self.features[[0, t, NUM_MELS * 2 + m]] = self.delta2[base + m];
            }
        }

        // 4. Run MossFormer2 ONNX inference
        let Ok(input_tensor) = TensorRef::from_array_view(&self.features) else {
            output.copy_from_slice(input);
            return -999.0;
        };
        let Ok(outputs) = self.session.run(ort::inputs![input_tensor]) else {
            output.copy_from_slice(input);
            return -999.0;
        };
        let Ok((_, mask_data)) = outputs[0].try_extract_tensor::<f32>() else {
            output.copy_from_slice(input);
            return -999.0;
        };

        // 5. Apply mask and ISTFT overlap-add
        let min_gain = if self.atten_lim_db >= 60.0 {
            0.0
        } else {
            10.0f32.powf(-self.atten_lim_db / 20.0)
        };
        let inv_scale = 1.0 / (FFT_STFT as f32);

        for i in 0..OLA_TAIL {
            self.ola_buf[i] = self.ola_buf[STEP_SAMPLES + i];
            self.ola_win_sq[i] = self.ola_win_sq[STEP_SAMPLES + i];
        }
        for i in OLA_TAIL..(STEP_SAMPLES + OLA_TAIL) {
            self.ola_buf[i] = 0.0;
            self.ola_win_sq[i] = 0.0;
        }

        let start_frame = CONTEXT_FRAMES - STEP_FRAMES - LOOKAHEAD_FRAMES;
        for k in 0..STEP_FRAMES {
            let t = start_frame + k;
            let mask_offset = t * STFT_BINS;
            for b in 0..STFT_BINS {
                let m = mask_data[mask_offset + b].clamp(min_gain, 2.0);
                let c = self.stft_frames[t][b];
                self.inv_spec[b] = Complex32::new(c.re * m, c.im * m);
            }
            self.inv_spec[0].im = 0.0;
            self.inv_spec[STFT_BINS - 1].im = 0.0;

            let _ = self.fft_stft_inv.process_with_scratch(
                &mut self.inv_spec,
                &mut self.inv_time,
                &mut self.inv_scratch,
            );

            let out_offset = k * HOP;
            for i in 0..WIN_LEN {
                let w = self.hamming[i];
                self.ola_buf[out_offset + i] += self.inv_time[i] * inv_scale * w;
                self.ola_win_sq[out_offset + i] += w * w;
            }
        }

        // 6. Normalize and output interleaved stereo
        for i in 0..STEP_SAMPLES {
            let norm = self.ola_win_sq[i].max(1e-6);
            let sample = (self.ola_buf[i] / norm) / SCALE_IN;
            output[i * 2] = sample;
            output[i * 2 + 1] = sample;
        }

        0.0
    }
}

fn hz_to_kaldi_mel(f: f32) -> f32 {
    1127.0 * (1.0 + f / 700.0).ln()
}

fn build_kaldi_mel_filterbank(
    sr: f32,
    n_fft: usize,
    num_mels: usize,
    low_freq: f32,
    high_freq: f32,
) -> Vec<Vec<(usize, f32)>> {
    let mel_low = hz_to_kaldi_mel(low_freq);
    let mel_high = hz_to_kaldi_mel(high_freq);
    let mel_delta = (mel_high - mel_low) / (num_mels + 1) as f32;
    let fft_bin_width = sr / n_fft as f32;
    let num_bins = n_fft / 2 + 1;

    let mut filters = Vec::with_capacity(num_mels);
    for m in 0..num_mels {
        let left_mel = mel_low + m as f32 * mel_delta;
        let center_mel = mel_low + (m + 1) as f32 * mel_delta;
        let right_mel = mel_low + (m + 2) as f32 * mel_delta;

        let mut sparse = Vec::new();
        for b in 0..num_bins {
            let freq = b as f32 * fft_bin_width;
            let mel = hz_to_kaldi_mel(freq);
            let up = (mel - left_mel) / (center_mel - left_mel);
            let down = (right_mel - mel) / (right_mel - center_mel);
            let w = up.min(down).max(0.0);
            if w > 0.0 {
                sparse.push((b, w));
            }
        }
        filters.push(sparse);
    }
    filters
}

fn compute_deltas(src: &[f32], frames: usize, bins: usize, dst: &mut [f32]) {
    const DENOM: f32 = 10.0;
    for t in 0..frames {
        let tm2 = t.saturating_sub(2);
        let tm1 = t.saturating_sub(1);
        let tp1 = (t + 1).min(frames - 1);
        let tp2 = (t + 2).min(frames - 1);

        let b_out = t * bins;
        let b_m2 = tm2 * bins;
        let b_m1 = tm1 * bins;
        let b_p1 = tp1 * bins;
        let b_p2 = tp2 * bins;

        for m in 0..bins {
            let num = (src[b_p1 + m] - src[b_m1 + m]) + 2.0 * (src[b_p2 + m] - src[b_m2 + m]);
            dst[b_out + m] = num / DENOM;
        }
    }
}
