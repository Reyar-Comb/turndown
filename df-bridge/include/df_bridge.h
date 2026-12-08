#ifndef DF_BRIDGE_H
#define DF_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Model backend selection:
/// 0 = DeepFilterNet3
/// 1 = MossFormer2-SE-48K
typedef enum {
    SEP_MODEL_DEEPFILTER3 = 0,
    SEP_MODEL_MOSSFORMER2 = 1,
} SepModelKind;

typedef struct {
    int32_t is_bypassed;
    float wet_mix;
    float atten_lim_db;
    float pf_beta;
    float vocal_gain_db;
    float high_pass_hz;
    int32_t mid_only;
    int32_t vocal_leveler;
} SepRuntimeParams;

typedef struct {
    float input_rms;
    float output_rms;
    float estimated_snr;
} SepMetrics;

typedef struct SepProcessor SepProcessor;

/// Create a unified real-time vocal separation + DSP processor.
SepProcessor* sep_create(
    int32_t kind,
    const char* model_path,
    SepRuntimeParams params
);

/// Required chunk size in 48 kHz frames per channel.
uint32_t sep_chunk_frames(const SepProcessor* ptr);

/// Process `frame_count` interleaved stereo float32 frames through
/// AI separation and post-DSP.
SepMetrics sep_process_full(
    SepProcessor* ptr,
    const float* input_48k,
    float* output_48k,
    uint32_t frame_count,
    SepRuntimeParams params
);

/// Free the processor.
void sep_destroy(SepProcessor* ptr);

#ifdef __cplusplus
}
#endif

#endif /* DF_BRIDGE_H */
