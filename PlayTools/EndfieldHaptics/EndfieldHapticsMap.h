//
//  EndfieldHapticsMap.h — allocation-map pure functions (header-only, shared with offline tools).
//
//  Allocation: slow part -> grip, transient -> trigger; minimum-intensity stretch; clamp.
//  Pure C: no Foundation / ObjC / CoreHaptics.
//
#pragma once

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

// ── Compile-time constant: duration of one batch ──────────────────────────
// Measured (N=2 x 5.33 ms ≈ 94 Hz); **not a runtime knob** — it is a sampling fact, not a
// preference.
#define HG_MAP_DT_SEC   0.010667f

// Runtime tuning goes through `hg_haptics_set(key, value)` in EndfieldHapticsOut.h.
// Defaults = hg_map_defaults().

// ── Parameters ──────────────────────────────────────────────────────────
typedef struct {
    int      split;         // 0 = pure routing / 1 = allocation map
    float    min_pct;       // stretch floor
    float    lp_hz;         // grip low-pass cutoff
    float    trig_th;       // transient threshold
    uint64_t trig_cd_us;    // debounce (microseconds; exposed as milliseconds)
    float    pulse_decay;   // pulse decay
    float    grip_bleed;    // grip = lowpass + grip_bleed*(v-lowpass); 0 = lowpass only, 1 = full envelope
    float    dt_s;          // = HG_MAP_DT_SEC (in the struct so offline tools know what it used)
} hg_map_params;

// ── State (one per stream; statics in the dylib, stack variables offline), one per channel ──
typedef struct {
    float    lp[2];            // grip low-pass state (continuous across batches, never reset)
    float    trig[2];          // hit pulse envelope
    uint64_t last_trig_us[2];  // last trigger time (microseconds)
} hg_map_state;

// ── Defaults ──────────────────────────────────────────────────────────────
static inline hg_map_params hg_map_defaults(void) {
    hg_map_params p;
    p.split       = 1;             // default ON: slow -> grip / transient -> trigger
    p.min_pct     = 0.30f;         // minimum-intensity stretch floor
    p.lp_hz       = 8.0f;          // grip low-pass cutoff
    p.trig_th     = 0.15f;         // transient threshold
    p.trig_cd_us  = 150000ull;     // 150 ms debounce
    p.pulse_decay = 0.86f;         // per-batch decay (~325 ms to 0.01 at 94 Hz)
    p.grip_bleed  = 1.0f;          // grip gets the full envelope (fixes "too weak"; 0 = old)
    p.dt_s        = HG_MAP_DT_SEC;
    return p;
}

static inline hg_map_state hg_map_state_new(void) {
    hg_map_state s;
    for (int i = 0; i < 2; i++) { s.lp[i] = 0.0f; s.trig[i] = 0.0f; s.last_trig_us[i] = 0; }
    return s;
}

// ── Single-key assignment, shared by `hg_haptics_set()` and the offline CLI ──
//   key in minpct | lphz | trigth | trigcd | pulsedecay (trigcd in milliseconds)
//   Returns 1 = stored, 0 = unknown key. Out-of-range values are clamped.
static inline int hg_map_apply_key(hg_map_params *p, const char *key, double v) {
    if (!strcmp(key, "minpct")) {
        if (v < 0.0)    v = 0.0;
        if (v > 0.95)   v = 0.95;
        p->min_pct = (float)v;
    } else if (!strcmp(key, "lphz")) {
        if (v < 0.5)    v = 0.5;
        if (v > 100.0)  v = 100.0;
        p->lp_hz = (float)v;
    } else if (!strcmp(key, "trigth")) {
        if (v < 0.01)   v = 0.01;
        if (v > 1.0)    v = 1.0;
        p->trig_th = (float)v;
    } else if (!strcmp(key, "trigcd")) {
        if (v < 0.0)    v = 0.0;
        if (v > 2000.0) v = 2000.0;
        p->trig_cd_us = (uint64_t)(v * 1000.0 + 0.5);
    } else if (!strcmp(key, "pulsedecay")) {
        if (v < 0.5)    v = 0.5;
        if (v > 0.99)   v = 0.99;
        p->pulse_decay = (float)v;
    } else if (!strcmp(key, "gripbleed")) {
        if (v < 0.0)    v = 0.0;
        if (v > 1.0)    v = 1.0;
        p->grip_bleed = (float)v;
    } else if (!strcmp(key, "split")) {
        p->split = (v != 0.0) ? 1 : 0;
    } else {
        return 0;
    }
    return 1;
}

// Control-file readers were removed; parameters are changed in memory and published atomically.

// ── Single-channel allocation: v -> (grip, trigger), state on channel ch ──
static inline void hg_map_chan(hg_map_state *st, const hg_map_params *p, int ch,
                               float v, uint64_t t_us, float *grip_raw, float *trig_raw) {
    if (p->split) {
        // Allocation: slow component (low-pass) -> grip; residual (transient) over threshold
        // and past the debounce -> trigger pulse.
        float rc = 1.0f / (2.0f * 3.14159265358979f * p->lp_hz);
        float a  = p->dt_s / (rc + p->dt_s);
        st->lp[ch] += a * (v - st->lp[ch]);
        float resid = v - st->lp[ch];
        if (resid >= p->trig_th && (t_us - st->last_trig_us[ch]) >= p->trig_cd_us) {
            st->last_trig_us[ch] = t_us;
            st->trig[ch] = resid;                       // start pulse
        } else {
            st->trig[ch] *= p->pulse_decay;             // decay pulse
            if (st->trig[ch] < 0.01f) st->trig[ch] = 0.0f;
        }
        // grip = low-pass + grip_bleed*residual: grip_bleed=1 => = v (full envelope, no peak loss)
        *grip_raw = st->lp[ch] + p->grip_bleed * resid;
        *trig_raw = st->trig[ch];
    } else {
        *grip_raw = v; *trig_raw = v;                   // pure routing: same value
    }
}

// 2. Minimum-intensity stretch (only lifts non-zero => silence stays silent) + 3. clamp
static inline float hg_map_stretch(const hg_map_params *p, float raw) {
    float v = raw > 1.0f ? 1.0f : raw;
    if (v < 0.02f) return 0.0f;
    float out = p->min_pct + v * (1.0f - p->min_pct);
    if (out > 1.0f) out = 1.0f;
    if (out < 0.0f) out = 0.0f;
    return out;
}

// ── Core: map left/right into the four motor outputs ──
//   motor = [LeftHandle, RightHandle, LeftTrigger, RightTrigger]
//   Only a single thread may call this (one state each).
static inline void hg_map_step2(hg_map_state *st, const hg_map_params *p,
                                float vL, float vR, uint64_t t_us, float motor[4]) {
    // **No scaling**: official motion values go straight into the allocation (clamped later).
    float gripL, trigL, gripR, trigR;
    hg_map_chan(st, p, 0, vL, t_us, &gripL, &trigL);
    hg_map_chan(st, p, 1, vR, t_us, &gripR, &trigR);
    motor[0] = hg_map_stretch(p, gripL);                // Left Handle
    motor[1] = hg_map_stretch(p, gripR);                // Right Handle
    motor[2] = hg_map_stretch(p, trigL);                // Left Trigger
    motor[3] = hg_map_stretch(p, trigR);                // Right Trigger
}
