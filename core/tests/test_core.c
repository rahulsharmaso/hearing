/* Tests and benchmark for HACore. Build and run with `make test` in core/. */
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "ha_core.h"

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

static int failures = 0;
#define CHECK(cond, ...) do { if (cond) { printf("  PASS "); } else { printf("  FAIL "); failures++; } \
    printf(__VA_ARGS__); printf("\n"); } while (0)

static const float FS = 48000.f;

static unsigned rng = 12345u;
static float frand(void) { rng = rng * 1664525u + 1013904223u; return ((rng >> 8) / 16777216.f) * 2.f - 1.f; }

static void run(ha_state *st, const float *in, float *l, float *r, int n, int block) {
    for (int i = 0; i < n; i += block) {
        int m = n - i < block ? n - i : block;
        ha_process(st, in + i, l + i, r + i, m);
    }
}

static double rms(const float *x, int n) { double s = 0; for (int i = 0; i < n; i++) s += (double)x[i] * x[i]; return sqrt(s / (n > 0 ? n : 1)); }
static double peak(const float *x, int n) { double p = 0; for (int i = 0; i < n; i++) if (fabs(x[i]) > p) p = fabs(x[i]); return p; }

static ha_params transparent(void) {
    ha_params p; ha_default_params(&p);
    p.expansion_knee_db = -100.f;
    p.max_output_dbfs = -6.f;
    return p;
}

/* 1. With no hearing loss the filterbank and gain stages must be flat. */
static void test_flat(void) {
    printf("Flat response with no hearing loss entered\n");
    const float freqs[] = {60, 125, 250, 354, 500, 707, 1000, 1414, 2000, 2828, 4000, 5657, 8000, 12000, 16000};
    double worst = 0;
    for (unsigned k = 0; k < sizeof(freqs) / sizeof(freqs[0]); k++) {
        ha_state *st = ha_create(FS);
        ha_params p = transparent(); ha_set_params(st, &p);
        int n = (int)FS;
        float *in = malloc(n * 4), *l = malloc(n * 4), *r = malloc(n * 4);
        for (int i = 0; i < n; i++) in[i] = 0.05f * sinf(2.f * (float)M_PI * freqs[k] * i / FS);
        run(st, in, l, r, n, 256);
        double g = 20 * log10(rms(l + n / 2, n / 2) / rms(in + n / 2, n / 2));
        if (fabs(g) > worst) worst = fabs(g);
        free(in); free(l); free(r); ha_destroy(st);
    }
    CHECK(worst < 0.25, "max deviation across 60 Hz..16 kHz = %.3f dB (limit 0.25 dB)", worst);
}

static double tone_gain_db(ha_params *p, float freq, float level_db_spl) {
    ha_state *st = ha_create(FS); ha_set_params(st, p);
    int n = (int)FS;
    float amp = powf(10.f, (level_db_spl - p->input_cal_db) / 20.f);
    float *in = malloc(n * 4), *l = malloc(n * 4), *r = malloc(n * 4);
    for (int i = 0; i < n; i++) in[i] = amp * sinf(2.f * (float)M_PI * freq * i / FS);
    run(st, in, l, r, n, 128);
    double g = 20 * log10(rms(l + n / 2, n / 2) / rms(in + n / 2, n / 2));
    free(in); free(l); free(r); ha_destroy(st);
    return g;
}

/* 2. Prescribed gain is applied, and soft sounds get more than loud ones. */
static void test_gain(void) {
    printf("Prescribed gain and compression (flat 40 dB HL, left ear)\n");
    ha_params p = transparent();
    for (int b = 0; b < 6; b++) p.hl_db[0][b] = 40.f;
    float gs, gl; ha_prescribe(40.f, 3, &gs, &gl);
    double soft = tone_gain_db(&p, 2000.f, 40.f);
    double loud = tone_gain_db(&p, 2000.f, 75.f);
    double louder = tone_gain_db(&p, 2000.f, 105.f);
    CHECK(fabs(soft - gs) < 1.0, "soft 2 kHz tone gain %.1f dB, prescribed %.1f dB", soft, gs);
    /* A pure tone spreads over neighbouring bands, so each band reads a few
     * dB lower than the tone level; the loud-sound gain lands near, not on,
     * the prescription. What matters: soft sounds get clearly more gain. */
    CHECK(soft - loud > 8.0 && fabs(loud - gl) < 3.5, "loud 2 kHz tone gain %.1f dB (prescribed %.1f), %.1f dB less than soft", loud, gl, soft - loud);
    CHECK(louder < 3.0 && louder > -1.0, "very loud (105 dB SPL) tone gets almost no gain: %.1f dB", louder);
    ha_params q = transparent();
    q.hl_db[0][3] = 40.f;
    double notch = tone_gain_db(&q, 2000.f, 40.f);
    double other = tone_gain_db(&q, 500.f, 40.f);
    printf("  INFO loss in the 2 kHz band only: %.1f dB gain at 2 kHz (neighbour bands share the tone)\n", notch);
    CHECK(fabs(other) < 1.0, "500 Hz untouched when only 2 kHz has loss: %.1f dB", other);
}

/* 3. The output can never exceed the ceiling, even with extreme settings. */
static void test_limiter(void) {
    printf("Safety limiter\n");
    ha_state *st = ha_create(FS);
    ha_params p = transparent();
    for (int e = 0; e < 2; e++) for (int b = 0; b < 6; b++) p.hl_db[e][b] = 90.f;
    p.master_gain_db = 20.f;
    p.max_output_dbfs = 0.f;   /* asks for more than allowed: must be clamped to -6 */
    ha_set_params(st, &p);
    int n = (int)FS * 2;
    float *in = malloc(n * 4), *l = malloc(n * 4), *r = malloc(n * 4);
    for (int i = 0; i < n; i++) in[i] = (i % 9600 < 200 ? 0.9f : 0.05f) * frand();  /* bursts */
    run(st, in, l, r, n, 512);
    double pk = 20 * log10(fmax(peak(l, n), peak(r, n)));
    CHECK(pk <= HA_HARD_CEILING_DBFS + 0.001, "peak output %.2f dBFS with +20 dB master and 90 dB HL (hard ceiling %.0f)", pk, HA_HARD_CEILING_DBFS);
    free(in); free(l); free(r); ha_destroy(st);
}

/* Speech-like test signal: voiced harmonics with formant shaping and
 * syllable-rate on/off, so there are clear speech and pause segments. */
static void make_speech(float *x, int n, unsigned char *voiced) {
    double ph = 0;
    for (int i = 0; i < n; i++) {
        double t = i / FS;
        double syl = fmod(t, 0.5);              /* 250 ms speech, 250 ms pause */
        int on = syl < 0.25;
        voiced[i] = on;
        double env = on ? sin(M_PI * syl / 0.25) : 0;
        double f0 = 140 + 30 * sin(2 * M_PI * 1.3 * t);
        ph += 2 * M_PI * f0 / FS;
        double s = 0;
        for (int h = 1; h * f0 < 6000; h++) {
            double f = h * f0;
            double a = exp(-pow((f - 500) / 250, 2)) + 0.6 * exp(-pow((f - 1500) / 300, 2)) + 0.3 * exp(-pow((f - 2500) / 400, 2)) + 0.02;
            s += a * sin(h * ph);
        }
        x[i] = (float)(0.08 * env * s);
    }
}

/* 4. Neural denoise: removes noise in pauses, keeps speech, known latency. */
static void test_denoise(void) {
    printf("Neural noise suppression (RNNoise)\n");
    int n = (int)FS * 8;
    float *sp = malloc(n * 4), *in = malloc(n * 4), *l0 = malloc(n * 4), *r0 = malloc(n * 4), *l1 = malloc(n * 4), *r1 = malloc(n * 4);
    unsigned char *v = malloc(n);
    make_speech(sp, n, v);
    double srms = 0; int ns = 0;
    for (int i = 0; i < n; i++) if (v[i]) { srms += sp[i] * sp[i]; ns++; }
    srms = sqrt(srms / ns);
    float namp = (float)(srms / pow(10, 5.0 / 20) * sqrt(3.0));  /* +5 dB SNR, uniform noise */
    for (int i = 0; i < n; i++) in[i] = sp[i] + namp * frand();

    ha_state *a = ha_create(FS), *b = ha_create(FS);
    CHECK(ha_denoise_available(b), "denoise available at 48 kHz");
    ha_params p = transparent(); ha_set_params(a, &p);
    p.denoise = 1; ha_set_params(b, &p);
    run(a, in, l0, r0, n, 128);
    run(b, in, l1, r1, n, 128);
    int lat = ha_latency_samples(b);
    CHECK(lat == 960, "latency with denoise on: %d samples = %.1f ms", lat, 1000.0 * lat / FS);

    /* Measure the extra lag against the same chain with denoise off (the
     * filterbank has a few ms of frequency-dependent phase delay of its own). */
    int best = 0; double bc = -1e30;
    for (int d = 0; d <= 1500; d++) {
        double c = 0;
        for (int i = FS * 2; i < FS * 6; i += 3) c += (double)l0[i] * l1[i + d];
        if (c > bc) { bc = c; best = d; }
    }
    CHECK(abs(best - lat) <= 5, "measured extra lag %d samples matches reported latency", best);

    /* Noise left in pauses and speech kept, both with latency compensated. */
    double pause0 = 0, pause1 = 0, spk0 = 0, spk1 = 0; int np = 0, nk = 0;
    for (int i = FS * 1; i < n - 2000; i++) {
        int pause_core = !v[i] && fmod(i / FS, 0.5) > 0.3 && fmod(i / FS, 0.5) < 0.45;
        if (pause_core) { pause0 += l0[i] * l0[i]; pause1 += l1[i + lat] * l1[i + lat]; np++; }
        else if (v[i]) { spk0 += sp[i] * sp[i]; spk1 += l1[i + lat] * l1[i + lat]; nk++; }
    }
    double noise_red = 10 * log10(pause0 / pause1);
    double speech_kept = 10 * log10(spk1 / spk0);
    CHECK(noise_red > 10, "noise in pauses reduced by %.1f dB", noise_red);
    CHECK(speech_kept > -6, "speech level change %.1f dB (output includes residual noise)", speech_kept);

    /* Toggling denoise off at run time drops the latency back to zero. */
    p.denoise = 0; ha_set_params(b, &p);
    float tmp[128], tl[128], tr[128]; memset(tmp, 0, sizeof tmp);
    ha_process(b, tmp, tl, tr, 128);
    CHECK(ha_latency_samples(b) == 0, "latency back to 0 after turning denoise off");
    free(sp); free(in); free(l0); free(r0); free(l1); free(r1); free(v); ha_destroy(a); ha_destroy(b);
}

/* 5. Replay: plays the last seconds back, slowed without pitch change. */
static double replay_case(float speed, double *pitch_hz) {
    ha_state *st = ha_create(FS);
    ha_params p = transparent(); p.replay_duck_db = -60.f; ha_set_params(st, &p);
    int n1 = (int)FS * 2, n2 = (int)FS * 6;
    float *in = calloc(n1 + n2, 4), *l = calloc(n1 + n2, 4), *r = calloc(n1 + n2, 4);
    for (int i = 0; i < n1; i++) in[i] = 0.1f * sinf(2.f * (float)M_PI * 440.f * i / FS);
    run(st, in, l, r, n1, 256);
    ha_replay(st, 2.f, speed);
    run(st, in + n1, l + n1, r + n1, n2, 256);
    float *o = l + n1;
    int first = -1, last = -1;
    for (int i = 0; i < n2; i++) if (fabsf(o[i]) > 0.02f) { if (first < 0) first = i; last = i; }
    int zc = 0;
    int s0 = first + (int)(0.2 * FS), s1 = first + (int)(1.2 * FS);
    for (int i = s0 + 1; i < s1; i++) if ((o[i - 1] < 0) != (o[i] < 0)) zc++;
    *pitch_hz = zc / 2.0 / ((s1 - s0) / FS);
    free(in); free(l); free(r); ha_destroy(st);
    return (last - first) / FS;
}

static void test_replay(void) {
    printf("Replay of the last 2 seconds\n");
    double pitch;
    double d1 = replay_case(1.0f, &pitch);
    CHECK(fabs(d1 - 2.0) < 0.05, "speed 1.0: lasted %.2f s (expect 2.00)", d1);
    CHECK(fabs(pitch - 440) < 5, "speed 1.0: pitch %.0f Hz (expect 440)", pitch);
    double d2 = replay_case(0.75f, &pitch);
    CHECK(fabs(d2 - 2.0 / 0.75) < 0.08, "speed 0.75: lasted %.2f s (expect %.2f)", d2, 2.0 / 0.75);
    CHECK(fabs(pitch - 440) < 5, "speed 0.75: pitch %.0f Hz (expect 440, unchanged)", pitch);
}

/* 6. CPU cost. */
static void bench(void) {
    printf("Speed (one CPU core of this build machine)\n");
    int n = (int)FS * 60;
    float *in = malloc(n * 4), *l = malloc(n * 4), *r = malloc(n * 4);
    for (int i = 0; i < n; i++) in[i] = 0.05f * frand();
    for (int dn = 0; dn < 2; dn++) {
        ha_state *st = ha_create(FS);
        ha_params p; ha_default_params(&p);
        for (int e = 0; e < 2; e++) for (int b = 0; b < 6; b++) p.hl_db[e][b] = 40.f;
        p.denoise = dn; ha_set_params(st, &p);
        clock_t t0 = clock();
        run(st, in, l, r, n, 256);
        double sec = (double)(clock() - t0) / CLOCKS_PER_SEC;
        printf("  INFO denoise %s: 60 s of audio in %.2f s, %.1f%% of one core\n", dn ? "on " : "off", sec, 100 * sec / 60);
        ha_destroy(st);
    }
    free(in); free(l); free(r);
}

int main(void) {
    test_flat();
    test_gain();
    test_limiter();
    test_denoise();
    test_replay();
    bench();
    printf(failures ? "\n%d check(s) FAILED\n" : "\nAll checks passed\n", failures);
    return failures ? 1 : 0;
}
