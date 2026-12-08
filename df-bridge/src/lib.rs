mod mossformer2;

use std::f32::consts::PI;
use std::ffi::{CStr, c_char};
use std::path::Path;
use std::slice;
use std::sync::{Arc, OnceLock};

use deep_filter_rt::tract::{DfParams, DfTract, RuntimeParams};
use ndarray::Array2;

use crate::mossformer2::MossFormer2Engine;

static ORT_ENV: OnceLock<Option<Arc<ort::environment::Environment>>> = OnceLock::new();

fn shared_ort_env() -> Option<Arc<ort::environment::Environment>> {
    ORT_ENV
        .get_or_init(|| ort::init().with_name("turndown").build().ok().map(Arc::new))
        .clone()
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SepRuntimeParams {
    pub is_bypassed: i32,
    pub wet_mix: f32,
    pub atten_lim_db: f32,
    pub pf_beta: f32,
    pub vocal_gain_db: f32,
    pub high_pass_hz: f32,
    pub mid_only: i32,
    pub vocal_leveler: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct SepMetrics {
    pub input_rms: f32,
    pub output_rms: f32,
    pub estimated_snr: f32,
}

struct DeepFilterEngine {
    tract_mono: DfTract,
    tract_stereo: DfTract,
    hop_size: usize,
    mid_only: bool,
    noisy_mono: Array2<f32>,
    enh_mono: Array2<f32>,
    noisy_stereo: Array2<f32>,
    enh_stereo: Array2<f32>,
}

impl DeepFilterEngine {
    fn new(atten_lim_db: f32, pf_beta: f32, mid_only: bool) -> Option<Self> {
        let rp_mono = RuntimeParams::default_with_ch(1)
            .with_atten_lim(atten_lim_db.clamp(0.0, 100.0))
            .with_post_filter(pf_beta.clamp(0.0, 0.05));
        let rp_stereo = RuntimeParams::default_with_ch(2)
            .with_atten_lim(atten_lim_db.clamp(0.0, 100.0))
            .with_post_filter(pf_beta.clamp(0.0, 0.05));

        let tract_mono = DfTract::new(DfParams::default(), &rp_mono).ok()?;
        let tract_stereo = DfTract::new(DfParams::default(), &rp_stereo).ok()?;
        let hop_size = tract_mono.hop_size;

        Some(Self {
            tract_mono,
            tract_stereo,
            hop_size,
            mid_only,
            noisy_mono: Array2::<f32>::zeros((1, hop_size)),
            enh_mono: Array2::<f32>::zeros((1, hop_size)),
            noisy_stereo: Array2::<f32>::zeros((2, hop_size)),
            enh_stereo: Array2::<f32>::zeros((2, hop_size)),
        })
    }

    fn set_params(&mut self, atten_lim_db: f32, pf_beta: f32, mid_only: bool) {
        let db = atten_lim_db.clamp(0.0, 100.0);
        let beta = pf_beta.clamp(0.0, 0.05);
        self.tract_mono.set_atten_lim(db);
        self.tract_mono.set_pf_beta(beta);
        self.tract_stereo.set_atten_lim(db);
        self.tract_stereo.set_pf_beta(beta);
        self.mid_only = mid_only;
    }

    fn process_interleaved(&mut self, input: &[f32], output: &mut [f32]) -> f32 {
        let frames = self.hop_size;
        if self.mid_only {
            for f in 0..frames {
                self.noisy_mono[[0, f]] = 0.5 * (input[f * 2] + input[f * 2 + 1]);
            }
            match self
                .tract_mono
                .process(self.noisy_mono.view(), self.enh_mono.view_mut())
            {
                Ok(lsnr) => {
                    for f in 0..frames {
                        let s = self.enh_mono[[0, f]];
                        output[f * 2] = s;
                        output[f * 2 + 1] = s;
                    }
                    lsnr
                }
                Err(_) => {
                    output.copy_from_slice(input);
                    -999.0
                }
            }
        } else {
            for f in 0..frames {
                self.noisy_stereo[[0, f]] = input[f * 2];
                self.noisy_stereo[[1, f]] = input[f * 2 + 1];
            }
            match self
                .tract_stereo
                .process(self.noisy_stereo.view(), self.enh_stereo.view_mut())
            {
                Ok(lsnr) => {
                    for f in 0..frames {
                        output[f * 2] = self.enh_stereo[[0, f]];
                        output[f * 2 + 1] = self.enh_stereo[[1, f]];
                    }
                    lsnr
                }
                Err(_) => {
                    output.copy_from_slice(input);
                    -999.0
                }
            }
        }
    }
}

enum EngineInner {
    DeepFilter(DeepFilterEngine),
    MossFormer2(MossFormer2Engine),
}

struct PostDSPState {
    dry_delay_line: Vec<f32>,
    dry_delay_frames: usize,
    dry_delay_pos: usize,

    hp_prev_in_l: f32,
    hp_prev_out_l: f32,
    hp_prev_in_r: f32,
    hp_prev_out_r: f32,

    env_level: f32,
    attack_coeff: f32,
    release_coeff: f32,

    // Smooth gain/wet ramps so parameter changes & bypass toggles NEVER click!
    smooth_wet: f32,
    smooth_gain: f32,
}

impl PostDSPState {
    fn new(latency_frames: usize, init_params: SepRuntimeParams) -> Self {
        let delay = latency_frames.max(1);
        let init_wet = if init_params.is_bypassed != 0 {
            0.0
        } else {
            init_params.wet_mix.clamp(0.0, 1.0)
        };
        let init_gain = if init_params.is_bypassed != 0 {
            1.0
        } else {
            10.0f32.powf(init_params.vocal_gain_db / 20.0)
        };
        Self {
            dry_delay_line: vec![0.0; delay * 2],
            dry_delay_frames: delay,
            dry_delay_pos: 0,
            hp_prev_in_l: 0.0,
            hp_prev_out_l: 0.0,
            hp_prev_in_r: 0.0,
            hp_prev_out_r: 0.0,
            env_level: 0.0,
            attack_coeff: (-1.0f32 / (0.012 * 48000.0)).exp(),
            release_coeff: (-1.0f32 / (0.160 * 48000.0)).exp(),
            smooth_wet: init_wet,
            smooth_gain: init_gain,
        }
    }

    fn apply(
        &mut self,
        dry_in: &[f32],
        wet_inout: &mut [f32],
        frames: usize,
        params: SepRuntimeParams,
    ) -> (f32, f32) {
        let rc = 1.0 / (2.0 * PI * params.high_pass_hz.clamp(20.0, 250.0));
        let dt = 1.0 / 48000.0;
        let hp_alpha = rc / (rc + dt);

        let bypassed = params.is_bypassed != 0;
        let target_wet = if bypassed { 0.0 } else { params.wet_mix.clamp(0.0, 1.0) };
        let target_gain = if bypassed {
            1.0
        } else {
            10.0f32.powf(params.vocal_gain_db.clamp(-12.0, 12.0) / 20.0)
        };
        let use_leveler = params.vocal_leveler != 0 && !bypassed;

        // ~5 ms parameter smoothing
        let ramp_coeff = 1.0 - (-1.0f32 / (0.005 * 48000.0)).exp();
        const COMP_THRESHOLD: f32 = 0.08;
        const COMP_RATIO: f32 = 2.8;
        const COMP_MAKEUP: f32 = 1.35;

        let mut in_sum_sq = 0.0f32;
        let mut out_sum_sq = 0.0f32;

        for f in 0..frames {
            let idx_l = f * 2;
            let idx_r = idx_l + 1;

            let dry_l = dry_in[idx_l];
            let dry_r = dry_in[idx_r];
            in_sum_sq += dry_l * dry_l + dry_r * dry_r;

            let d_idx = self.dry_delay_pos * 2;
            let delayed_dry_l = self.dry_delay_line[d_idx];
            let delayed_dry_r = self.dry_delay_line[d_idx + 1];
            self.dry_delay_line[d_idx] = dry_l;
            self.dry_delay_line[d_idx + 1] = dry_r;
            self.dry_delay_pos += 1;
            if self.dry_delay_pos >= self.dry_delay_frames {
                self.dry_delay_pos = 0;
            }

            let wet_raw_l = wet_inout[idx_l];
            let wet_raw_r = wet_inout[idx_r];
            let mut wet_hp_l = hp_alpha * (self.hp_prev_out_l + wet_raw_l - self.hp_prev_in_l);
            let mut wet_hp_r = hp_alpha * (self.hp_prev_out_r + wet_raw_r - self.hp_prev_in_r);
            self.hp_prev_in_l = wet_raw_l;
            self.hp_prev_out_l = wet_hp_l;
            self.hp_prev_in_r = wet_raw_r;
            self.hp_prev_out_r = wet_hp_r;

            if use_leveler {
                let mag = wet_hp_l.abs().max(wet_hp_r.abs());
                let coeff = if mag > self.env_level {
                    self.attack_coeff
                } else {
                    self.release_coeff
                };
                self.env_level = coeff * self.env_level + (1.0 - coeff) * mag;

                let comp_gain = if self.env_level > COMP_THRESHOLD {
                    let over = self.env_level / COMP_THRESHOLD;
                    let compressed = over.powf(1.0 / COMP_RATIO);
                    (compressed / over) * COMP_MAKEUP
                } else {
                    COMP_MAKEUP
                };
                wet_hp_l *= comp_gain;
                wet_hp_r *= comp_gain;
            }

            self.smooth_wet += (target_wet - self.smooth_wet) * ramp_coeff;
            self.smooth_gain += (target_gain - self.smooth_gain) * ramp_coeff;
            let dry_w = 1.0 - self.smooth_wet;

            let mut out_l = (delayed_dry_l * dry_w + wet_hp_l * self.smooth_wet) * self.smooth_gain;
            let mut out_r = (delayed_dry_r * dry_w + wet_hp_r * self.smooth_wet) * self.smooth_gain;

            if out_l.abs() > 0.95 {
                out_l = out_l.tanh();
            }
            if out_r.abs() > 0.95 {
                out_r = out_r.tanh();
            }

            wet_inout[idx_l] = out_l;
            wet_inout[idx_r] = out_r;
            out_sum_sq += out_l * out_l + out_r * out_r;
        }

        let denom = (frames * 2) as f32;
        let in_rms = (in_sum_sq / denom).sqrt();
        let out_rms = (out_sum_sq / denom).sqrt();
        (in_rms, out_rms)
    }
}

pub struct SepProcessor {
    inner: EngineInner,
    post: PostDSPState,
    last_atten: f32,
    last_pf: f32,
    last_mid: i32,
}

#[unsafe(no_mangle)]
pub extern "C" fn sep_create(
    kind: i32,
    model_path: *const c_char,
    params: SepRuntimeParams,
) -> *mut SepProcessor {
    let (inner, latency_frames) = match kind {
        0 => {
            let Some(df) = DeepFilterEngine::new(
                params.atten_lim_db,
                params.pf_beta,
                params.mid_only != 0,
            ) else {
                return std::ptr::null_mut();
            };
            (EngineInner::DeepFilter(df), 1440usize)
        }
        1 => {
            if model_path.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(path_str) = (unsafe { CStr::from_ptr(model_path) }).to_str() else {
                return std::ptr::null_mut();
            };
            let Some(env) = shared_ort_env() else {
                return std::ptr::null_mut();
            };
            let Some(mf) = MossFormer2Engine::new(&env, Path::new(path_str), params.atten_lim_db)
            else {
                return std::ptr::null_mut();
            };
            let lat = mf.latency_frames();
            (EngineInner::MossFormer2(mf), lat)
        }
        _ => return std::ptr::null_mut(),
    };

    Box::into_raw(Box::new(SepProcessor {
        inner,
        post: PostDSPState::new(latency_frames, params),
        last_atten: params.atten_lim_db,
        last_pf: params.pf_beta,
        last_mid: params.mid_only,
    }))
}

#[unsafe(no_mangle)]
pub extern "C" fn sep_chunk_frames(ptr: *const SepProcessor) -> u32 {
    if ptr.is_null() {
        return 0;
    }
    let proc = unsafe { &*ptr };
    match &proc.inner {
        EngineInner::DeepFilter(e) => e.hop_size as u32,
        EngineInner::MossFormer2(e) => e.chunk_frames() as u32,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sep_process_full(
    ptr: *mut SepProcessor,
    input_48k: *const f32,
    output_48k: *mut f32,
    frame_count: u32,
    params: SepRuntimeParams,
) -> SepMetrics {
    if ptr.is_null() || input_48k.is_null() || output_48k.is_null() {
        return SepMetrics::default();
    }
    let proc = unsafe { &mut *ptr };
    let expected = match &proc.inner {
        EngineInner::DeepFilter(e) => e.hop_size,
        EngineInner::MossFormer2(e) => e.chunk_frames(),
    };
    if frame_count as usize != expected {
        return SepMetrics::default();
    }

    if (params.atten_lim_db - proc.last_atten).abs() > 0.05
        || (params.pf_beta - proc.last_pf).abs() > 0.0005
        || params.mid_only != proc.last_mid
    {
        match &mut proc.inner {
            EngineInner::DeepFilter(e) => {
                e.set_params(params.atten_lim_db, params.pf_beta, params.mid_only != 0);
            }
            EngineInner::MossFormer2(e) => e.set_atten_lim(params.atten_lim_db),
        }
        proc.last_atten = params.atten_lim_db;
        proc.last_pf = params.pf_beta;
        proc.last_mid = params.mid_only;
    }

    let total = expected * 2;
    let in_slice = unsafe { slice::from_raw_parts(input_48k, total) };
    let out_slice = unsafe { slice::from_raw_parts_mut(output_48k, total) };

    let lsnr = match &mut proc.inner {
        EngineInner::DeepFilter(e) => e.process_interleaved(in_slice, out_slice),
        EngineInner::MossFormer2(e) => e.process_interleaved(in_slice, out_slice),
    };

    let (in_rms, out_rms) = proc.post.apply(in_slice, out_slice, expected, params);

    SepMetrics {
        input_rms: in_rms,
        output_rms: out_rms,
        estimated_snr: if lsnr > -100.0 { lsnr } else { 0.0 },
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sep_destroy(ptr: *mut SepProcessor) {
    if !ptr.is_null() {
        unsafe {
            drop(Box::from_raw(ptr));
        }
    }
}
