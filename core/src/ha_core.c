/*
 * HACore implementation. See include/ha_core.h for the signal path.
 * NOT A MEDICAL DEVICE.
 */
#include "ha_core.h"

#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include "rnnoise/rnnoise.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

const float HA_BAND_CENTERS_HZ[HA_NUM_BANDS] = {250.f, 500.f, 1000.f, 2000.f, 4000.f, 8000.f};
/* Crossovers at the geometric means of neighbouring centres. */
static const float XOVER_HZ[HA_NUM_BANDS - 1] = {353.6f, 707.1f, 1414.2f, 2828.4f, 5656.9f};

#define DN_FRAME 480          /* RNNoise frame: 10 ms at 48 kHz          */
#define FIFO_CAP 16384        /* power of two                            */
#define CTRL_INTERVAL 16      /* samples between gain updates            */
#define WS_N 960              /* replay time-stretch window (20 ms @48k) */
#define WS_HOP 480
#define WS_TOL 240            /* +- search range for best overlap        */
#define DB_FLOOR (-120.f)

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */

static inline float db_to_lin(float db) { return powf(10.f, db / 20.f); }
static inline float lin_to_db(float x) { return x > 1e-12f ? 20.f * log10f(x) : DB_FLOOR; }
static inline float pow_to_db(float p) { return p > 1e-24f ? 10.f * log10f(p) : DB_FLOOR; }
static inline float clampf(float x, float lo, float hi) { return x < lo ? lo : (x > hi ? hi : x); }

typedef struct { float b0, b1, b2, a1, a2, z1, z2; } biquad;

static void bq_design(biquad *q, int type, float fc, float fs, float Q) {
    /* RBJ cookbook. type 0 = low-pass, 1 = high-pass, 2 = all-pass */
    double w0 = 2.0 * M_PI * fc / fs, c = cos(w0), alpha = sin(w0) / (2.0 * Q);
    double b0, b1, b2, a0 = 1.0 + alpha, a1 = -2.0 * c, a2 = 1.0 - alpha;
    if (type == 0) { b0 = (1 - c) / 2; b1 = 1 - c; b2 = (1 - c) / 2; }
    else if (type == 1) { b0 = (1 + c) / 2; b1 = -(1 + c); b2 = (1 + c) / 2; }
    else { b0 = 1 - alpha; b1 = -2 * c; b2 = 1 + alpha; }
    q->b0 = (float)(b0 / a0); q->b1 = (float)(b1 / a0); q->b2 = (float)(b2 / a0);
    q->a1 = (float)(a1 / a0); q->a2 = (float)(a2 / a0);
    q->z1 = q->z2 = 0.f;
}

static inline float bq_run(biquad *q, float x) {
    float y = q->b0 * x + q->z1;
    q->z1 = q->b1 * x - q->a1 * y + q->z2;
    q->z2 = q->b2 * x - q->a2 * y;
    return y;
}

/* Simple single-producer single-consumer style ring (used on one thread). */
typedef struct { float buf[FIFO_CAP]; int r, w, count; } fifo;
static void fifo_clear(fifo *f) { f->r = f->w = f->count = 0; }
static inline void fifo_push(fifo *f, float x) {
    if (f->count == FIFO_CAP) return; /* never happens with sane block sizes */
    f->buf[f->w] = x; f->w = (f->w + 1) & (FIFO_CAP - 1); f->count++;
}
static inline float fifo_pop(fifo *f) {
    if (f->count == 0) return 0.f;
    float x = f->buf[f->r]; f->r = (f->r + 1) & (FIFO_CAP - 1); f->count--; return x;
}

/* ------------------------------------------------------------------ */
/* State                                                               */

typedef struct {
    /* Per crossover: LR4 low-pass (2 biquads) and high-pass (2 biquads). */
    biquad lp[HA_NUM_BANDS - 1][2], hp[HA_NUM_BANDS - 1][2];
    /* Phase compensation all-passes for the lower bands. */
    biquad ap[HA_NUM_BANDS][HA_NUM_BANDS - 1];
    int n_ap[HA_NUM_BANDS];
} filterbank;

typedef struct {
    float g_soft_db, g_loud_db;      /* prescription incl. trims          */
    float g_loud_rx_db;              /* loud gain from prescription only  */
} band_curve;

struct ha_state {
    float fs;

    /* settings hand-over */
    ha_params shared;                /* written by UI thread              */
    atomic_uint seq;                 /* odd while being written           */
    unsigned applied_seq;
    ha_params cur;                   /* audio-thread copy                 */
    ha_params staging;               /* for ha_stage_set                  */

    /* derived */
    band_curve curve[HA_NUM_EARS][HA_NUM_BANDS];
    float ceiling_lin, master_lin, duck_lin;

    filterbank fb;
    float env_pow[HA_NUM_BANDS];
    float att_coef, rel_coef;
    float gain_cur[HA_NUM_EARS][HA_NUM_BANDS];   /* linear, interpolated */
    float gain_step[HA_NUM_EARS][HA_NUM_BANDS];
    int ctrl_count;

    /* limiter */
    float lim_gain, lim_rel;
    int lim_active;

    /* denoise */
    DenoiseState *dn;
    int dn_on;                       /* currently running                 */
    fifo dn_in, dn_out;
    float dn_frame_in[DN_FRAME], dn_frame_out[DN_FRAME], dn_prev_dry[DN_FRAME];
    float vad;

    /* history and replay */
    float *hist; int hist_cap; long long hist_w;   /* absolute write index */
    atomic_int rp_request;           /* 1 = start, 2 = stop                 */
    float rp_req_seconds, rp_req_speed;
    int rp_active;
    double rp_pos;                   /* absolute analysis position          */
    long long rp_end, rp_prev;       /* end index; previous segment start   */
    float rp_speed;
    float rp_acc[WS_N];              /* overlap-add accumulator              */
    float rp_win[WS_N];
    fifo rp_out;
    float duck_cur;

    /* meters */
    float m_in, m_out, m_band_db[HA_NUM_BANDS], m_gain_db[HA_NUM_EARS][HA_NUM_BANDS];

    /* scratch */
    float s_x[HA_MAX_BLOCK];
    float buf_in[HA_MAX_BLOCK], buf_l[HA_MAX_BLOCK], buf_r[HA_MAX_BLOCK];
};

/* ------------------------------------------------------------------ */
/* Fitting rule                                                        */

/*
 * A deliberately simple, transparent rule (not NAL-NL2 or DSL, which are
 * licensed and need real-ear measurement):
 *   gain for soft sounds = 0.55 x hearing level
 *   gain for loud sounds = 0.25 x hearing level
 * so soft speech gets more help than loud sound (compression), with the
 * usual low-frequency reduction to keep background rumble and the user's own
 * voice down. Both are capped. Users fine-tune per band with band_trim_db.
 */
void ha_prescribe(float hl_db, int band, float *gain_soft_db, float *gain_loud_db) {
    static const float low_cut[HA_NUM_BANDS] = {-8.f, -3.f, 0.f, 0.f, 0.f, 0.f};
    float hl = clampf(hl_db, 0.f, 90.f);
    float gs = 0.55f * hl, gl = 0.25f * hl;
    if (band >= 0 && band < HA_NUM_BANDS) { gs += low_cut[band]; gl += low_cut[band]; }
    gs = clampf(gs, 0.f, 45.f);
    gl = clampf(gl, 0.f, 45.f);
    if (gs < gl) gs = gl;
    if (gain_soft_db) *gain_soft_db = gs;
    if (gain_loud_db) *gain_loud_db = gl;
}

#define KNEE_SOFT 45.f
#define KNEE_LOUD 75.f

/* Gain in dB for one band, given its level in dB SPL. */
static float band_gain_db(const ha_state *st, int ear, int band, float level_db) {
    const band_curve *c = &st->curve[ear][band];
    float g;
    if (level_db <= KNEE_SOFT) g = c->g_soft_db;
    else if (level_db >= KNEE_LOUD) {
        /* Above the loud knee the help fades out by KNEE_LOUD + 30 dB, so
         * loud sound is never made louder than needed. It never cuts below
         * the user's trims; peaks are handled by the limiter. */
        float t = clampf((level_db - KNEE_LOUD) / 30.f, 0.f, 1.f);
        float trims = c->g_loud_db - c->g_loud_rx_db;
        g = trims + c->g_loud_rx_db * (1.f - t);
    }
    else {
        float t = (level_db - KNEE_SOFT) / (KNEE_LOUD - KNEE_SOFT);
        g = c->g_soft_db + t * (c->g_loud_db - c->g_soft_db);
    }
    /* Downward expansion (1:2) below the knee to keep mic hiss quiet. */
    float ek = st->cur.expansion_knee_db;
    if (level_db < ek) g -= (ek - level_db);
    float cap = st->cur.max_band_gain_db;
    if (g > cap) g = cap;
    if (g < -40.f) g = -40.f;
    return g;
}

/* ------------------------------------------------------------------ */
/* Settings                                                            */

void ha_default_params(ha_params *p) {
    memset(p, 0, sizeof(*p));
    for (int e = 0; e < HA_NUM_EARS; e++) p->ear_enabled[e] = 1;
    p->master_gain_db = 0.f;
    p->max_output_dbfs = -12.f;
    p->input_cal_db = 120.f;
    p->expansion_knee_db = 30.f;
    p->max_band_gain_db = 40.f;
    p->denoise = 0;
    p->denoise_mix = 1.f;
    p->replay_duck_db = -18.f;
}

static void sanitize(ha_params *p) {
    for (int e = 0; e < HA_NUM_EARS; e++) {
        p->ear_trim_db[e] = clampf(p->ear_trim_db[e], -20.f, 10.f);
        for (int b = 0; b < HA_NUM_BANDS; b++) {
            p->hl_db[e][b] = clampf(p->hl_db[e][b], 0.f, 90.f);
            p->band_trim_db[e][b] = clampf(p->band_trim_db[e][b], -20.f, 15.f);
        }
    }
    p->master_gain_db = clampf(p->master_gain_db, -30.f, 20.f);
    p->max_output_dbfs = clampf(p->max_output_dbfs, -40.f, HA_HARD_CEILING_DBFS);
    if (!(p->max_output_dbfs == p->max_output_dbfs)) p->max_output_dbfs = -12.f; /* NaN */
    p->input_cal_db = clampf(p->input_cal_db, 80.f, 140.f);
    p->expansion_knee_db = clampf(p->expansion_knee_db, -100.f, 60.f);
    p->max_band_gain_db = clampf(p->max_band_gain_db, 0.f, 50.f);
    p->denoise_mix = clampf(p->denoise_mix, 0.f, 1.f);
    p->replay_duck_db = clampf(p->replay_duck_db, -60.f, 0.f);
}

static void apply_params(ha_state *st) {
    ha_params *p = &st->cur;
    for (int e = 0; e < HA_NUM_EARS; e++)
        for (int b = 0; b < HA_NUM_BANDS; b++) {
            float gs, gl;
            ha_prescribe(p->hl_db[e][b], b, &gs, &gl);
            float t = p->band_trim_db[e][b] + p->ear_trim_db[e];
            st->curve[e][b].g_soft_db = gs + t;
            st->curve[e][b].g_loud_db = gl + t;
            st->curve[e][b].g_loud_rx_db = gl;
        }
    st->master_lin = db_to_lin(p->master_gain_db);
    st->ceiling_lin = db_to_lin(p->max_output_dbfs);
    st->duck_lin = db_to_lin(p->replay_duck_db);
    int want_dn = p->denoise && st->dn != NULL;
    if (want_dn != st->dn_on) {
        st->dn_on = want_dn;
        fifo_clear(&st->dn_in); fifo_clear(&st->dn_out);
        if (want_dn) {
            /* Prime the output with one frame so every block can be served. */
            for (int i = 0; i < DN_FRAME; i++) fifo_push(&st->dn_out, 0.f);
            memset(st->dn_prev_dry, 0, sizeof(st->dn_prev_dry));
        }
        st->vad = want_dn ? 0.f : -1.f;
    }
}

void ha_set_params(ha_state *st, const ha_params *p) {
    if (!st || !p) return;
    ha_params tmp = *p;
    sanitize(&tmp);
    atomic_fetch_add_explicit(&st->seq, 1u, memory_order_acq_rel);   /* odd  */
    st->shared = tmp;
    atomic_fetch_add_explicit(&st->seq, 1u, memory_order_release);   /* even */
}

void ha_get_params(const ha_state *st, ha_params *out) {
    if (st && out) *out = st->shared;
}

static void pull_params(ha_state *st) {
    unsigned s1 = atomic_load_explicit(&st->seq, memory_order_acquire);
    if (s1 == st->applied_seq || (s1 & 1u)) return;
    ha_params local = st->shared;
    atomic_thread_fence(memory_order_acquire);
    unsigned s2 = atomic_load_explicit(&st->seq, memory_order_relaxed);
    if (s1 != s2) return;  /* writer was mid-update; try next block */
    st->cur = local;
    st->applied_seq = s1;
    apply_params(st);
}

/* ------------------------------------------------------------------ */
/* Lifecycle                                                           */

static void fb_init(filterbank *fb, float fs) {
    const float Q = 0.70710678f;
    for (int k = 0; k < HA_NUM_BANDS - 1; k++)
        for (int j = 0; j < 2; j++) {
            bq_design(&fb->lp[k][j], 0, XOVER_HZ[k], fs, Q);
            bq_design(&fb->hp[k][j], 1, XOVER_HZ[k], fs, Q);
        }
    /* Band b comes from the low-pass of crossover b (or the last high-pass).
     * It must also pass through the all-pass equivalent of every later
     * crossover (b+1 .. last) so all bands stay in phase and sum flat. */
    for (int b = 0; b < HA_NUM_BANDS; b++) {
        fb->n_ap[b] = 0;
        for (int k = b + 1; k < HA_NUM_BANDS - 1; k++)
            bq_design(&fb->ap[b][fb->n_ap[b]++], 2, XOVER_HZ[k], fs, Q);
    }
}

static inline void fb_run(filterbank *fb, float x, float out[HA_NUM_BANDS]) {
    float rest = x;
    for (int k = 0; k < HA_NUM_BANDS - 1; k++) {
        float lo = bq_run(&fb->lp[k][1], bq_run(&fb->lp[k][0], rest));
        float hi = bq_run(&fb->hp[k][1], bq_run(&fb->hp[k][0], rest));
        out[k] = lo;
        rest = hi;
    }
    out[HA_NUM_BANDS - 1] = rest;
    for (int b = 0; b < HA_NUM_BANDS; b++)
        for (int j = 0; j < fb->n_ap[b]; j++) out[b] = bq_run(&fb->ap[b][j], out[b]);
}

ha_state *ha_create(float sample_rate) {
    if (!(sample_rate >= 8000.f && sample_rate <= 192000.f)) return NULL;
    ha_state *st = (ha_state *)calloc(1, sizeof(ha_state));
    if (!st) return NULL;
    st->fs = sample_rate;
    st->hist_cap = (int)(sample_rate * HA_HISTORY_SECONDS);
    st->hist = (float *)calloc((size_t)st->hist_cap, sizeof(float));
    if (!st->hist) { free(st); return NULL; }
    if ((int)(sample_rate + 0.5f) == 48000) st->dn = rnnoise_create(NULL);

    for (int i = 0; i < WS_N; i++)  /* periodic Hann: overlaps to exactly 1 at 50% */
        st->rp_win[i] = 0.5f - 0.5f * cosf(2.f * (float)M_PI * i / WS_N);

    atomic_init(&st->seq, 0u);
    atomic_init(&st->rp_request, 0);
    ha_default_params(&st->shared);
    st->cur = st->shared;
    st->staging = st->shared;
    st->applied_seq = 0;
    ha_reset(st);
    apply_params(st);
    return st;
}

void ha_destroy(ha_state *st) {
    if (!st) return;
    if (st->dn) rnnoise_destroy(st->dn);
    free(st->hist);
    free(st);
}

void ha_reset(ha_state *st) {
    fb_init(&st->fb, st->fs);
    for (int b = 0; b < HA_NUM_BANDS; b++) st->env_pow[b] = 0.f;
    /* Envelope: 5 ms attack, 60 ms release (on power). */
    st->att_coef = expf(-1.f / (0.005f * st->fs));
    st->rel_coef = expf(-1.f / (0.060f * st->fs));
    for (int e = 0; e < HA_NUM_EARS; e++)
        for (int b = 0; b < HA_NUM_BANDS; b++) { st->gain_cur[e][b] = 1.f; st->gain_step[e][b] = 0.f; }
    st->ctrl_count = 0;
    st->lim_gain = 1.f;
    st->lim_rel = 1.f - expf(-1.f / (0.050f * st->fs));
    st->dn_on = 0;
    fifo_clear(&st->dn_in); fifo_clear(&st->dn_out); fifo_clear(&st->rp_out);
    st->rp_active = 0;
    st->duck_cur = 1.f;
    st->vad = -1.f;
    st->m_in = st->m_out = DB_FLOOR;
    apply_params(st);   /* re-primes the denoise FIFO if denoise is on */
}

/* ------------------------------------------------------------------ */
/* Replay (WSOLA time stretch from the history buffer)                 */

static inline float hist_at(const ha_state *st, long long idx) {
    if (idx < 0 || idx >= st->hist_w || idx < st->hist_w - st->hist_cap) return 0.f;
    return st->hist[idx % st->hist_cap];
}

float ha_history_seconds(const ha_state *st) {
    long long n = st->hist_w < st->hist_cap ? st->hist_w : st->hist_cap;
    return (float)n / st->fs;
}

int ha_replay(ha_state *st, float seconds, float speed) {
    if (!st || !(seconds > 0.f)) return -1;
    st->rp_req_seconds = clampf(seconds, 0.5f, HA_MAX_REPLAY_SECONDS);
    st->rp_req_speed = clampf(speed, 0.5f, 1.f);
    atomic_store_explicit(&st->rp_request, 1, memory_order_release);
    return 0;
}
void ha_replay_stop(ha_state *st) { if (st) atomic_store_explicit(&st->rp_request, 2, memory_order_release); }
int ha_replay_active(const ha_state *st) { return st ? st->rp_active : 0; }

static void replay_start(ha_state *st) {
    float avail = ha_history_seconds(st);
    float secs = st->rp_req_seconds < avail ? st->rp_req_seconds : avail;
    if (secs < 0.25f) return;
    st->rp_end = st->hist_w;
    st->rp_pos = (double)(st->rp_end - (long long)(secs * st->fs));
    st->rp_prev = (long long)st->rp_pos - WS_HOP;
    st->rp_speed = st->rp_req_speed;
    memset(st->rp_acc, 0, sizeof(st->rp_acc));
    fifo_clear(&st->rp_out);
    st->rp_active = 1;
}

/* Produces one hop (WS_HOP samples) of time-stretched replay into rp_out. */
static void replay_hop(ha_state *st) {
    long long nominal = (long long)st->rp_pos;
    if (nominal + WS_N > st->rp_end) {
        /* Flush the tail of the accumulator, then stop. */
        for (int i = 0; i < WS_HOP; i++) fifo_push(&st->rp_out, st->rp_acc[i]);
        memset(st->rp_acc, 0, sizeof(st->rp_acc));
        st->rp_active = 0;
        return;
    }
    long long best = nominal;
    if (st->rp_speed < 0.999f) {
        /* Pick the start near `nominal` whose first half best matches the
         * natural continuation of the previous segment (WSOLA). */
        long long natural = st->rp_prev + WS_HOP;
        float best_c = -1e30f;
        for (int d = -WS_TOL; d <= WS_TOL; d += 2) {
            long long cand = nominal + d;
            if (cand < st->rp_end - st->hist_cap + 1 || cand + WS_N > st->rp_end) continue;
            float c = 0.f;
            for (int i = 0; i < WS_N / 2; i += 2) c += hist_at(st, cand + i) * hist_at(st, natural + i);
            if (c > best_c) { best_c = c; best = cand; }
        }
    }
    for (int i = 0; i < WS_N; i++) st->rp_acc[i] += st->rp_win[i] * hist_at(st, best + i);
    for (int i = 0; i < WS_HOP; i++) fifo_push(&st->rp_out, st->rp_acc[i]);
    memmove(st->rp_acc, st->rp_acc + WS_HOP, sizeof(float) * (WS_N - WS_HOP));
    memset(st->rp_acc + (WS_N - WS_HOP), 0, sizeof(float) * WS_HOP);
    st->rp_prev = best;
    st->rp_pos += (double)WS_HOP * st->rp_speed;
}

/* ------------------------------------------------------------------ */
/* Processing                                                          */

static void update_gains(ha_state *st) {
    for (int b = 0; b < HA_NUM_BANDS; b++) {
        float lvl = pow_to_db(2.f * st->env_pow[b]) + st->cur.input_cal_db;
        st->m_band_db[b] = lvl;
        for (int e = 0; e < HA_NUM_EARS; e++) {
            float gdb = band_gain_db(st, e, b, lvl);
            st->m_gain_db[e][b] = gdb;
            float target = st->cur.ear_enabled[e] ? db_to_lin(gdb) : 0.f;
            st->gain_step[e][b] = (target - st->gain_cur[e][b]) / CTRL_INTERVAL;
        }
    }
}

static void process_block(ha_state *st, const float *in, float *out_l, float *out_r, int n) {
    pull_params(st);

    int req = atomic_exchange_explicit(&st->rp_request, 0, memory_order_acq_rel);
    if (req == 1) replay_start(st);
    else if (req == 2) { st->rp_active = 0; fifo_clear(&st->rp_out); }

    float *x = st->s_x;
    float in_peak = 0.f;

    /* 1. history, meters, replay mix */
    for (int i = 0; i < n; i++) {
        float s = in[i];
        if (!(s == s)) s = 0.f;               /* drop NaN from a bad driver */
        float a = fabsf(s); if (a > in_peak) in_peak = a;
        st->hist[st->hist_w % st->hist_cap] = s;
        st->hist_w++;
        x[i] = s;
    }
    int replaying = st->rp_active || st->rp_out.count > 0;
    float duck_target = replaying ? st->duck_lin : 1.f;
    for (int i = 0; i < n; i++) {
        st->duck_cur += (duck_target - st->duck_cur) * 0.002f;
        float r = 0.f;
        if (replaying) {
            while (st->rp_out.count == 0 && st->rp_active) replay_hop(st);
            r = fifo_pop(&st->rp_out);
        }
        x[i] = x[i] * st->duck_cur + r;
    }
    st->m_in = lin_to_db(in_peak);

    /* 2. neural noise suppression */
    if (st->dn_on) {
        float mix = st->cur.denoise_mix;
        for (int i = 0; i < n; i++) {
            fifo_push(&st->dn_in, x[i]);
            if (st->dn_in.count >= DN_FRAME) {
                for (int j = 0; j < DN_FRAME; j++) st->dn_frame_in[j] = fifo_pop(&st->dn_in) * 32768.f;
                st->vad = rnnoise_process_frame(st->dn, st->dn_frame_out, st->dn_frame_in);
                /* RNNoise output is one frame behind its input; pair it with
                 * the previous dry frame for the wet/dry mix. */
                for (int j = 0; j < DN_FRAME; j++) {
                    float wet = st->dn_frame_out[j] / 32768.f;
                    float dry = st->dn_prev_dry[j] / 32768.f;
                    fifo_push(&st->dn_out, mix * wet + (1.f - mix) * dry);
                }
                memcpy(st->dn_prev_dry, st->dn_frame_in, sizeof(st->dn_prev_dry));
            }
            x[i] = fifo_pop(&st->dn_out);
        }
    }

    /* 3. filterbank, compression, limiter */
    float ceil_lin = st->ceiling_lin, master = st->master_lin;
    float out_peak = 0.f;
    int lim_hit = 0;
    for (int i = 0; i < n; i++) {
        float bands[HA_NUM_BANDS];
        fb_run(&st->fb, x[i], bands);
        if (st->ctrl_count == 0) update_gains(st);
        st->ctrl_count = (st->ctrl_count + 1) % CTRL_INTERVAL;

        float yl = 0.f, yr = 0.f;
        for (int b = 0; b < HA_NUM_BANDS; b++) {
            float p = bands[b] * bands[b];
            float c = p > st->env_pow[b] ? st->att_coef : st->rel_coef;
            st->env_pow[b] = c * st->env_pow[b] + (1.f - c) * p;
            st->gain_cur[0][b] += st->gain_step[0][b];
            st->gain_cur[1][b] += st->gain_step[1][b];
            yl += bands[b] * st->gain_cur[0][b];
            yr += bands[b] * st->gain_cur[1][b];
        }
        yl *= master; yr *= master;

        /* Linked peak limiter: instant attack, 50 ms release, then a hard
         * clamp so the ceiling holds even on the very first sample. */
        float pk = fabsf(yl) > fabsf(yr) ? fabsf(yl) : fabsf(yr);
        float target = pk > ceil_lin ? ceil_lin / pk : 1.f;
        if (target < st->lim_gain) st->lim_gain = target;
        else st->lim_gain += (target - st->lim_gain) * st->lim_rel;
        if (st->lim_gain < 0.999f) lim_hit = 1;
        yl *= st->lim_gain; yr *= st->lim_gain;
        yl = clampf(yl, -ceil_lin, ceil_lin);
        yr = clampf(yr, -ceil_lin, ceil_lin);

        out_l[i] = yl; out_r[i] = yr;
        float a = fabsf(yl) > fabsf(yr) ? fabsf(yl) : fabsf(yr);
        if (a > out_peak) out_peak = a;
    }
    st->m_out = lin_to_db(out_peak);
    st->lim_active = lim_hit;
}

void ha_process(ha_state *st, const float *in, float *out_l, float *out_r, int n) {
    if (!st || n <= 0) return;
    while (n > 0) {
        int m = n > HA_MAX_BLOCK ? HA_MAX_BLOCK : n;
        process_block(st, in, out_l, out_r, m);
        in += m; out_l += m; out_r += m; n -= m;
    }
}

/* ------------------------------------------------------------------ */
/* Queries                                                             */

int ha_latency_samples(const ha_state *st) { return st && st->dn_on ? 2 * DN_FRAME : 0; }
int ha_denoise_available(const ha_state *st) { return st && st->dn != NULL; }
float ha_sample_rate(const ha_state *st) { return st ? st->fs : 0.f; }
float ha_input_level_dbfs(const ha_state *st) { return st->m_in; }
float ha_output_level_dbfs(const ha_state *st) { return st->m_out; }
float ha_band_level_db_spl(const ha_state *st, int band) {
    return (band >= 0 && band < HA_NUM_BANDS) ? st->m_band_db[band] : DB_FLOOR;
}
float ha_band_gain_db(const ha_state *st, int ear, int band) {
    return (ear >= 0 && ear < HA_NUM_EARS && band >= 0 && band < HA_NUM_BANDS) ? st->m_gain_db[ear][band] : 0.f;
}
float ha_speech_probability(const ha_state *st) { return st->dn_on ? st->vad : -1.f; }
int ha_limiter_active(const ha_state *st) { return st->lim_active; }

/* ------------------------------------------------------------------ */
/* Flat helpers                                                        */

void ha_stage_set(ha_state *st, int key, int ear, int band, float v) {
    if (!st) return;
    ha_params *p = &st->staging;
    int e = (ear >= 0 && ear < HA_NUM_EARS) ? ear : 0;
    int b = (band >= 0 && band < HA_NUM_BANDS) ? band : 0;
    switch (key) {
    case HA_KEY_HL: p->hl_db[e][b] = v; break;
    case HA_KEY_BAND_TRIM: p->band_trim_db[e][b] = v; break;
    case HA_KEY_EAR_ENABLED: p->ear_enabled[e] = v != 0.f; break;
    case HA_KEY_EAR_TRIM: p->ear_trim_db[e] = v; break;
    case HA_KEY_MASTER_GAIN: p->master_gain_db = v; break;
    case HA_KEY_MAX_OUTPUT: p->max_output_dbfs = v; break;
    case HA_KEY_INPUT_CAL: p->input_cal_db = v; break;
    case HA_KEY_EXPANSION_KNEE: p->expansion_knee_db = v; break;
    case HA_KEY_MAX_BAND_GAIN: p->max_band_gain_db = v; break;
    case HA_KEY_DENOISE: p->denoise = v != 0.f; break;
    case HA_KEY_DENOISE_MIX: p->denoise_mix = v; break;
    case HA_KEY_REPLAY_DUCK: p->replay_duck_db = v; break;
    default: break;
    }
}
void ha_stage_commit(ha_state *st) { if (st) ha_set_params(st, &st->staging); }

float *ha_buffer(ha_state *st, int which) {
    if (!st) return NULL;
    return which == 0 ? st->buf_in : which == 1 ? st->buf_l : st->buf_r;
}
void ha_process_buffers(ha_state *st, int n) {
    if (!st) return;
    if (n > HA_MAX_BLOCK) n = HA_MAX_BLOCK;
    ha_process(st, st->buf_in, st->buf_l, st->buf_r, n);
}
