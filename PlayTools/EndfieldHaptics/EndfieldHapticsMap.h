//
//  EndfieldHapticsMap.h — [3. output] allocation-map pure functions (header-only, single impl)
//
//  The third piece of the dylib's output stage: allocation (one channel -> 4 localities) and
//  intensity (minimum-intensity stretch). The other pieces are fixes [A]/[B] in
//  EndfieldHapticsFix.m.
//
//  Why a separate file: this mapping used to be hand-copied in both the dylib and the offline
//  tools and had already drifted, making the archived CSV `out` column unrelated to what the
//  hardware actually received (see haptics/memory/topics/05-错误记忆.md). Both sides now include
//  this header — the dylib compiles it inline, the offline tools call builds/libhgmap.dylib —
//  so drift is structurally impossible.
//
//  Pure C: no Foundation / ObjC / CoreHaptics, so the macabi dylib and the host offline tools
//  compile the same source and the offline side needs to model no objects.
//
//  Math (line-for-line equivalent to the old hg_fanout):
//    1. Allocation (applied directly to the official raw value v):
//       grip = lowpass(8 Hz) + grip_bleed * residual (grip_bleed=1 => grip = full envelope v)
//       transient (residual >= threshold, debounced) -> left/right trigger pulses
//    2. Minimum-intensity stretch: out = min_pct + v*(1-min_pct) (only lifts non-zero:
//       v < 0.02 still outputs 0)
//    3. Clamp all four channels to [0,1]
//  Normalization / gain have been removed — do not add them back.
//
//  grip_bleed (grip transient injection) fixes "too weak": the old behavior low-passed both
//  grips and threw the removed residual at the weaker trigger motors, wasting energy. With
//  grip_bleed=1 the grip = lowpass + residual = v (full envelope); 0 restores the old behavior.
//  Industry references: topics/03-输出-分配与强度.md §4.9, topics/08-...prior-art.md §5.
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

// ── No control file / script interface any more (see haptics/STATE.md §103) ─────────────
//   Runtime tuning goes through `hg_haptics_set(key, value)` (declared in
//   EndfieldHapticsOut.h). Keys are handled by hg_map_apply_key.
//   Defaults = hg_map_defaults().

// ── Parameters ──────────────────────────────────────────────────────────
typedef struct {
    int      split;         // 0 = pure routing / 1 = allocation map
    float    min_pct;       // stretch floor
    float    lp_hz;         // grip low-pass cutoff
    float    trig_th;       // transient threshold
    uint64_t trig_cd_us;    // debounce (microseconds; exposed as milliseconds)
    float    pulse_decay;   // pulse decay
    float    grip_bleed;    // grip transient injection: grip = lowpass + grip_bleed*(v-lowpass)
                            //   0 = lowpass only (old behavior); 1 = full envelope (= v)
    float    dt_s;          // = HG_MAP_DT_SEC (in the struct so offline tools know what it used)
} hg_map_params;

// ── State (one per stream; file-scope statics in the dylib, stack variables offline) ────
//  One per channel (0 = left / 1 = right) — the data source changed from one channel to the
//  sink's two.
typedef struct {
    float    lp[2];            // grip low-pass state (continuous across batches, never reset)
    float    trig[2];          // hit pulse envelope
    uint64_t last_trig_us[2];  // last trigger time (microseconds)
} hg_map_state;

// ── Defaults = the set the user accepted (previously hardcoded, field-for-field identical) ──
static inline hg_map_params hg_map_defaults(void) {
    hg_map_params p;
    p.split       = 1;             // default ON: slow -> grip / transient -> trigger
    p.min_pct     = 0.30f;         // minimum-intensity stretch floor (STATE §94)
    p.lp_hz       = 8.0f;          // grip low-pass cutoff (03 §4.5)
    p.trig_th     = 0.15f;         // transient threshold (03 §4.5)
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

// ── Single-key assignment (with clamping) — shared by `hg_haptics_set()` and the offline CLI ──
//   key in minpct | lphz | trigth | trigcd | pulsedecay (trigcd unit = milliseconds)
//   Returns 1 = recognized and stored; 0 = unknown key (caller reports the error)
//   Out-of-range values are **clamped**, not rejected: better on the boundary than silently
//   "eating" the line.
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

// ── Control-file readers (hg_map_load / *_file_double / *_path_exists) were removed (STATE §103) ──
//   Parameters are changed in memory by `hg_haptics_set(key, value)` and published atomically
//   (see EndfieldHapticsOut.m).

// ── Single-channel allocation (internal): v -> (grip, trigger), state on channel ch ──────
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

// ── Core (two channels): map left/right into the four motor outputs ─────────────────────
//   vL / vR = this batch's left/right values; motor = [LeftHandle, RightHandle, LeftTrigger,
//   RightTrigger]
//   Allocation: ch0 low/strong -> left grip, ch1 high/weak -> right grip, transients -> that
//   side's trigger.
//   (Industry consensus: topics/08-...prior-art.md §5; data source:
//    topics/07-...signal-sources.md §8)
//
//   Warning: only a **single thread** may call this (one state each) — same assumption as the
//   old hg_fanout.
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
