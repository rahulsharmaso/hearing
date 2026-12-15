/*
 * HACore: the shared audio engine for the hearing aid apps.
 *
 * One C library runs on iPhone, Mac (through Swift) and in the browser
 * (compiled to WebAssembly). Everything here runs on the device. Nothing in
 * this library touches the network.
 *
 * Signal path for each block of microphone samples:
 *
 *   mic (mono) -> history ring buffer (last 40 s, for "replay")
 *              -> + replay audio (time-stretched, live mic ducked while it plays)
 *              -> optional neural noise suppression (RNNoise, 48 kHz only)
 *              -> 6-band crossover filterbank (Linkwitz-Riley, sums flat)
 *              -> per-ear, per-band wide dynamic range compression (WDRC)
 *                 driven by the hearing profile of that ear
 *              -> master gain -> safety limiter (hard ceiling) -> L/R out
 *
 * Threading: ha_process() runs on the audio thread. Every other call is safe
 * from the UI thread. Settings are handed over with a sequence lock, and
 * ha_process() never allocates or blocks.
 *
 * NOT A MEDICAL DEVICE. See README.md.
 */
#ifndef HA_CORE_H
#define HA_CORE_H

#ifdef __cplusplus
extern "C" {
#endif

#define HA_NUM_BANDS 6
#define HA_NUM_EARS 2
#define HA_EAR_LEFT 0
#define HA_EAR_RIGHT 1
#define HA_MAX_BLOCK 4096

/* Output can never be set louder than this, whatever the settings say. */
#define HA_HARD_CEILING_DBFS (-6.0f)

/* Seconds of microphone history kept for replay. */
#define HA_HISTORY_SECONDS 40
#define HA_MAX_REPLAY_SECONDS 20.0f

/* Band centres in Hz: 250, 500, 1000, 2000, 4000, 8000. */
extern const float HA_BAND_CENTERS_HZ[HA_NUM_BANDS];

typedef struct ha_state ha_state;

typedef struct {
    /* Hearing level estimate in dB HL for each ear and band (0 = typical
     * hearing). Comes from the in-app hearing test. */
    float hl_db[HA_NUM_EARS][HA_NUM_BANDS];
    /* Manual fine tuning on top of the prescription, dB. */
    float band_trim_db[HA_NUM_EARS][HA_NUM_BANDS];
    /* Per-ear on/off and balance trim. */
    int   ear_enabled[HA_NUM_EARS];
    float ear_trim_db[HA_NUM_EARS];

    float master_gain_db;   /* -30 .. +20, added to every band            */
    float max_output_dbfs;  /* limiter ceiling, clamped to <= HA_HARD_CEILING_DBFS */
    float input_cal_db;     /* dB SPL that equals 0 dBFS at the mic (default 120) */
    float expansion_knee_db;/* band level (dB SPL) below which gain falls off to
                               hide mic hiss; set very low to disable      */
    float max_band_gain_db; /* cap on any band's gain (default 40)         */

    int   denoise;          /* 1 = neural noise suppression on (adds ~20 ms) */
    float denoise_mix;      /* 0..1, how much of the denoised signal to use */

    float replay_duck_db;   /* live mic level while a replay plays (default -18) */
} ha_params;

/* Fills sensible defaults: no hearing loss entered, 0 dB master, ceiling
 * -12 dBFS, denoise off. With these defaults the engine is a transparent,
 * level-safe pass-through. */
void ha_default_params(ha_params *p);

/* Creates an engine. Neural denoise needs 48000 Hz; at other rates the rest
 * works and ha_denoise_available() returns 0. Returns NULL on failure. */
ha_state *ha_create(float sample_rate);
void ha_destroy(ha_state *st);

/* Thread-safe hand-over of new settings; applied at the next block. */
void ha_set_params(ha_state *st, const ha_params *p);
/* Copy of the last settings handed over (not necessarily applied yet). */
void ha_get_params(const ha_state *st, ha_params *out);

/* Audio thread. `in` is mono mic audio, outputs are the left and right ear.
 * Any n >= 0 works; blocks larger than HA_MAX_BLOCK are split internally.
 * `in` may alias out_l. */
void ha_process(ha_state *st, const float *in, float *out_l, float *out_r, int n);

/* Clears filters, envelopes, FIFOs and replay; keeps history and settings.
 * Call only while audio is stopped. */
void ha_reset(ha_state *st);

/* Extra delay this engine adds right now, in samples (device latency not
 * included). 0 with denoise off; one 10 ms frame plus 10 ms of buffering
 * with denoise on. */
int ha_latency_samples(const ha_state *st);
int ha_denoise_available(const ha_state *st);
float ha_sample_rate(const ha_state *st);

/* Meters, approximate, safe to poll from the UI. */
float ha_input_level_dbfs(const ha_state *st);
float ha_output_level_dbfs(const ha_state *st);
float ha_band_level_db_spl(const ha_state *st, int band);
float ha_band_gain_db(const ha_state *st, int ear, int band);
float ha_speech_probability(const ha_state *st); /* from RNNoise VAD, -1 if off */
int   ha_limiter_active(const ha_state *st);      /* 1 if limiting in last block */

/* The fitting rule, exposed so the UI can show the prescription.
 * Gives the insertion gain in dB for soft (45 dB SPL band level) and loud
 * (75 dB SPL band level) sounds for one band and hearing level. */
void ha_prescribe(float hl_db, int band, float *gain_soft_db, float *gain_loud_db);

/* Replay: plays back the last `seconds` of microphone sound through the same
 * hearing profile, at `speed` (0.5 .. 1.0; below 1 slows speech down without
 * changing pitch). Safe from the UI thread. Returns 0 if accepted. */
int  ha_replay(ha_state *st, float seconds, float speed);
void ha_replay_stop(ha_state *st);
int  ha_replay_active(const ha_state *st);
/* Seconds of history currently available for replay. */
float ha_history_seconds(const ha_state *st);

/* ---- Flat helpers, mainly for WebAssembly / JavaScript ---------------- */
/* Keys for ha_stage_set(). For per-ear/per-band keys pass ear and band;
 * other keys ignore them. */
enum {
    HA_KEY_HL = 1, HA_KEY_BAND_TRIM, HA_KEY_EAR_ENABLED, HA_KEY_EAR_TRIM,
    HA_KEY_MASTER_GAIN, HA_KEY_MAX_OUTPUT, HA_KEY_INPUT_CAL,
    HA_KEY_EXPANSION_KNEE, HA_KEY_MAX_BAND_GAIN, HA_KEY_DENOISE,
    HA_KEY_DENOISE_MIX, HA_KEY_REPLAY_DUCK
};
/* Edits a staging copy of the settings; ha_stage_commit() hands it over. */
void ha_stage_set(ha_state *st, int key, int ear, int band, float value);
void ha_stage_commit(ha_state *st);
/* Scratch buffers of HA_MAX_BLOCK floats owned by the engine (0 = in,
 * 1 = out left, 2 = out right) so JavaScript can write and read samples. */
float *ha_buffer(ha_state *st, int which);
void ha_process_buffers(ha_state *st, int n);

#ifdef __cplusplus
}
#endif
#endif
