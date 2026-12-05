//
//  EndfieldHapticsOut.m — haptics output: sink L/R -> four motors (CoreHaptics, Xbox layout).
//
//  A1 creates four locality engines, A2 learns the player class, A3 mutes the official path.
//  Data comes from hg_out_feed2 (sink Consume). Parameters are changed at runtime by
//  hg_haptics_set(); defaults live in EndfieldHapticsMap.h.
//  A3 and Consume run on the audio thread: no allocation, no locks, ring-buffer logging.
//
#import "EndfieldHapticsOut.h"
#import "EndfieldHapticsFix.h"      // notify the fix side at A1 (logs controllers())
#import "EndfieldHapticsLog.h"
#include "EndfieldHapticsMap.h"          // allocation map pure functions, shared with offline tools

#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>
#include <sys/time.h>

#import <CoreHaptics/CoreHaptics.h>
#import <CoreHaptics/CHHapticEvent.h>
#import <CoreHaptics/CHHapticPattern.h>
#import <CoreHaptics/CHHapticParameter.h>
// Note: do not import GameController — its GCEventViewController pulls in an unavailable
// NSViewController under macCatalyst. We only need GCDeviceHaptics selectors, which
// NSClassFromString + string literals provide without the header.

#pragma mark - Output state and parameters

// Stage 1 = 4-motor fan-out (default); the control thread passes it in at construction.
static int g_stage = 1;
// Isolation switch: 1 = mute official + our 4 motors take over (default); 0 = official
// pass-through (A/B baseline). Runtime switch: `hg_haptics_set("isolate", 0)`.
static _Atomic int g_isolate = 1;
// "Our players are released" flag for official pass-through (avoids releasing every frame).
static _Atomic int g_releasedForOfficial = 0;
// Total frames from the data source (sink Consume L/R), returned by hg_out_batches().
static _Atomic int g_feedBatches = 0;
// Last batch time (microseconds), used for force-settling an open segment.
static _Atomic uint64_t g_lastBatchUs = 0;
// Motors currently driven with non-zero values (upstream stopped => drain).
static _Atomic int g_motorsLive = 0;
// Last real frame time; the drainer's own zeros do not count (it uses hg_feed_frame).
static _Atomic uint64_t g_lastRealFeedUs = 0;
// Allocation parameters live in hg_map_params (EndfieldHapticsMap.h) and are published
// atomically via g_pbuf/g_pidx by hg_haptics_set().

// ── [EVT] segment stats: written by hg_out_feed2, settled by the control side (atomic flag). ──
static double evStart = 0, evLast = 0, evSum = 0;
static float  evPeak = 0, evPeakH = 0, evPeakT = 0;
static int    evBatches = 0, evEndRun = 0;
static _Atomic int evBusy = 0;

// Minimum intensity: out = minPct + v*(1-minPct); only lifts non-zero values (v=0 stays 0).
// Parameters are published lock-free via a double buffer + atomic index; the audio thread does
// one acquire load. Do not make the whole struct atomic (may take a libatomic lock).
static hg_map_params          g_pbuf[2];
static _Atomic(uintptr_t)     g_pidx = 0;      // active set is g_pbuf[g_pidx]
static hg_map_state           g_mstate;        // read/written only by the audio thread (same as the old hg_fanout)

// Current parameters (audio thread: one acquire load + one address computation).
static inline const hg_map_params *hg_params_now(void) {
    return &g_pbuf[atomic_load_explicit(&g_pidx, memory_order_acquire)];
}

#pragma mark - Four locality engines / players

static id g_ourEng[4];   // Left/Right Handle + Left/Right Trigger
static id g_ourPl[4];
static NSString *g_locName[4];
static int g_ourCount = 0;

// 2-motor fallback: pad has no trigger locality (grips only). Published by hg_rebuild_engines;
// when set, hg_out_feed2 forces pure routing so both grips get the full envelope.
static _Atomic int g_noTriggers = 0;

static id    g_paramPool[4];         // preallocated dynamic parameters (mutable, zero audio-thread allocation)
static id    g_paramArr[4];          // prewrapped single-parameter arrays

static double g_durInf = INFINITY; // event duration +Inf: window [0,inf) never expires (without start, sendParameters is a silent no-op)

#pragma mark - Stop an engine (game or ours)

// Stop one engine. [No log here] — the caller summarizes in one line (one line per engine was too noisy).
static BOOL hg_stop_engine(id eng) {
    if (!eng) return NO;
    @try {
        SEL s1 = sel_registerName("stopWithCompletionHandler:");
        SEL s2 = sel_registerName("stopAtTime:error:");
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(eng, sel_registerName("respondsToSelector:"), s1)) {
            ((void (*)(id, SEL, void *))objc_msgSend)(eng, s1, NULL);
            return YES;
        }
        if (((BOOL (*)(id, SEL, SEL))objc_msgSend)(eng, sel_registerName("respondsToSelector:"), s2)) {
            NSError *e = nil;
            return ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(eng, s2, 0.0, &e);
        }
    } @catch (NSException *ex) { (void)ex; }
    return NO;
}

#pragma mark - A1: -[GCDeviceHaptics createEngineWithLocality:]

static void hg_rebuild_engines(id haptics);   // forward declaration (defined below)

// Original implementations of the swizzled methods — internal calls must go through them,
// never through objc_msgSend (that would re-enter our own hook -> infinite recursion).
static IMP g_origCreateEngine = NULL;   // -[GCDeviceHaptics createEngineWithLocality:]
static IMP g_origCreatePlayer = NULL;   // -[CHHapticEngine createPlayerWithPattern:error:]
// Store one original IMP per swizzled class — never share a single global!
// (Hooking both PatternPlayer and AdvancedPatternPlayer with one global would overwrite it and
// call the wrong implementation / blow the stack.)
#define SWMAX 8
static Class g_swCls[SWMAX];
static IMP   g_swOrig[SWMAX];
static int   g_swN = 0;
static IMP   g_origSendParams = NULL;   // last hooked original IMP (fallback)
static IMP orig_send_for(id obj) {
    Class c = object_getClass(obj);
    for (int i = 0; i < g_swN; i++) if (g_swCls[i] == c) return g_swOrig[i];
    return g_origSendParams;
}
// Re-entrancy guards
static _Atomic int g_in_a2 = 0;
static _Atomic int g_in_a3 = 0;

static _Atomic int g_a1n = 0;   // cumulative A1 count (log index; the fix side uses it too)

static id hg_createEngineWithLocality(id self, SEL _cmd, NSString *locality) {
    id engine = ((id (*)(id, SEL, id))g_origCreateEngine)(self, _cmd, locality);
    int idx = atomic_fetch_add(&g_a1n, 1) + 1;

    // Do not re-arm the window on every A1: it breaks the pad on the login screen.

    rlog("[A1 #%d] createEngineWithLocality: %s  -> engine=%p",
         idx, locality ? [locality UTF8String] : "(nil)", engine);

    // Fix-side work at A1: stop requests, engine ledger, diagnostics.
    hg_fix_on_a1(engine, idx);

    hg_rebuild_engines(self);   // output side: rebuild the 4 locality engines
    return engine;
}

#pragma mark - Stage 1: feed one envelope to four locality engines

// ── 4-way fan-out: send the shaped envelope as-is, no gains. ──

// Rebuild our four locality engines (called from A1).
static void hg_rebuild_engines(id haptics) {
    if (g_stage < 1) return;
    // Drop players and engines first; stop before release or the engine keeps the device.
    {
        uint64_t t0 = now_us();
        int n = g_ourCount;
        for (int i = 0; i < g_ourCount; i++) {
            if (g_ourPl[i])  { [g_ourPl[i]  release]; g_ourPl[i]  = nil; }
            if (g_ourEng[i]) { hg_stop_engine(g_ourEng[i]); [g_ourEng[i] release]; g_ourEng[i] = nil; }
        }
        if (n) rlog("[B] stopped %d of our engines in %.1f ms", n, (now_us() - t0) / 1000.0);
    }
    g_ourCount = 0;

    // Log supported localities only when the content changes.
    id sup = ((id (*)(id, SEL))objc_msgSend)(haptics, sel_registerName("supportedLocalities"));
    char flat[160];
    hg_flat(flat, sizeof flat, sup ? [sup description] : nil);
    {
        static char lastLoc[160] = {0};
        if (strcmp(lastLoc, flat) != 0) {
            rlog("[S1] localities: %s", flat);
            snprintf(lastLoc, sizeof lastLoc, "%s", flat);
        }
    }

    NSString *want[4] = { @"Left Handle", @"Right Handle", @"Left Trigger", @"Right Trigger" };
    // Fall back to the merged "Handles" locality when separate grips are unsupported.
    if ([sup isKindOfClass:[NSSet class]] || [sup isKindOfClass:[NSArray class]]) {
        BOOL hasLH = [sup containsObject: @"Left Handle"];
        BOOL hasRH = [sup containsObject: @"Right Handle"];
        BOOL hasH  = [sup containsObject: @"Handles"];
        if (!hasLH && !hasRH && hasH) {
            want[0] = @"Handles"; want[1] = @"Handles";
            rlog("[S1] separate grip localities unsupported -> both grip channels fall back to Handles");
        }
    }
    BOOL gotTrig[2] = { NO, NO };            // i=2/3 -> whether the left/right trigger was built
    for (int i = 0; i < 4; i++) {
        // Call the original (createEngineWithLocality: is swizzled).
        id e = ((id (*)(id, SEL, id))g_origCreateEngine)(haptics, sel_registerName("createEngineWithLocality:"), want[i]);
        if (e) {
            g_ourEng[g_ourCount] = [e retain];
            g_locName[g_ourCount] = [want[i] retain];
            if (i >= 2) gotTrig[i - 2] = YES;
            g_ourCount++;
        } else {
            rlog("[S1] engine creation failed: %s", [want[i] UTF8String]);
        }
    }
    rlog("[S1] rebuilt %d locality engines", g_ourCount);

    // 2-motor fallback: force pure routing; log only on state change.
    {
        int noTrig = !(gotTrig[0] && gotTrig[1]);
        static int lastNoTrig = -1;
        if (noTrig != lastNoTrig) {
            rlog("[S1] trigger localities %s -> output %s",
                 noTrig ? "missing (2-motor pad)" : "present (4 motors)",
                 noTrig ? "auto fallback to pure routing: both grips get the full envelope (split ignored)"
                        : "allocated by split (slow -> grip, transient -> trigger)");
            lastNoTrig = noTrig;
        }
        atomic_store(&g_noTriggers, noTrig);
    }
}

// Lazily create player i (start immediately — without start, sendParameters is a silent no-op).
static bool hg_create_player(int i) {
    if (g_ourPl[i] || !g_ourEng[i]) return true;
    @try {
        NSError *err = nil;
        // The engine must be started first (idempotent).
        BOOL sok = ((BOOL (*)(id, SEL, NSError **))objc_msgSend)
                    (g_ourEng[i], sel_registerName("startAndReturnError:"), &err);
        if (!sok) { rlog("[S2] engine start failed %d: %s", i, err ? [[err description] UTF8String] : "-"); return false; }
        // Match the demo (best effort: a failed flag is skipped, never blocks player creation).
        //   Note: the ObjC setter for isAutoShutdownEnabled is setAutoShutdownEnabled: (only the getter has is-).
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(g_ourEng[i], sel_registerName("setPlaysHapticsOnly:"), YES);
            ((void (*)(id, SEL, BOOL))objc_msgSend)(g_ourEng[i], sel_registerName("setAutoShutdownEnabled:"), NO);
        } @catch (NSException *ex) {
            rlog("[S2] flag skipped %d: %s", i, [[ex name] UTF8String]);
        }

        CHHapticEventParameter *ep =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                                          value:1.0];
        CHHapticEventParameter *sp =
            [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                          value:0.3];
        CHHapticEvent *ev =
            [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                          parameters:@[ep, sp]
                                        relativeTime:0
                                            duration:(double)g_durInf];
        CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev]
                                                            parameters:@[]
                                                                error:&err];
        // Call the original (this method is swizzled).
        id pl = ((id (*)(id, SEL, id, NSError **))g_origCreatePlayer)
                    (g_ourEng[i], sel_registerName("createPlayerWithPattern:error:"), pat, &err);
        if (!pl) { rlog("[S2] player creation failed %d: %s", i, err ? [[err description] UTF8String] : "-"); return false; }
        g_ourPl[i] = [pl retain];
        // Must start: a CoreHaptics player that is not started never plays (sendParameters is a
        // silent no-op). 0.0 = CHHapticTimeImmediate (same as the game's t=0, immediate).
        BOOL stok = ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)
                    (pl, sel_registerName("startAtTime:error:"), 0.0, &err);
        rlog("[S2] %s player created%s", [g_locName[i] UTF8String], stok ? " +start OK" : " +start FAILED");
        return true;
    } @catch (NSException *ex) {
        rlog("[S2] exception %d: %s", i, [[ex reason] UTF8String]);
        return false;
    }
}

static void hg_release_players(void);   // forward declaration (defined below)

// ── Allocation map: sink L/R -> 4 localities (hg_map_step2 in EndfieldHapticsMap.h). ──
//    ch0 low/strong -> LeftHandle, ch1 high/weak -> RightHandle; transients -> triggers.

// ── Core: run the map once and send to 4 motors (sink frames and the drainer share it). ──
//   Touches no upstream state. vL/vR = raw values; t_us = frame time in microseconds.
static void hg_feed_frame(float vL, float vR, uint64_t t_us, float motorOut[4]) {
    // Parameter snapshot: one acquire load (the control thread may switch buffers every 150 ms).
    const hg_map_params *prm = hg_params_now();

    // 2-motor fallback: force **pure routing** (split=0) when there are no trigger localities;
    // otherwise the transient paths (motor[2]/[3]) are computed but never sent (only g_ourCount
    // paths go out) and are wasted.
    hg_map_params eff = *prm;
    if (atomic_load_explicit(&g_noTriggers, memory_order_relaxed)) eff.split = 0;

    float motor[4];
    hg_map_step2(&g_mstate, &eff, vL, vR, t_us, motor);
    if (motorOut) { for (int i = 0; i < 4; i++) motorOut[i] = motor[i]; }   // diagnostics

    // ── [EVT] segment stats: input peak + four-motor peak ──
    //   Three settle paths (same as before): 1) 12 consecutive silent batches 2) sparse
    //   stream gap >1 s 3) heartbeat force-settle (silent >1.2 s).
    float vpk = vL > vR ? vL : vR;
    if (!atomic_exchange(&evBusy, 1)) {
        struct timeval tv; gettimeofday(&tv, NULL);
        double now = tv.tv_sec + tv.tv_usec / 1e6;
        if (vpk >= 0.02f) {
            if (evBatches > 0 && now - evLast >= 1.0) {   // sparse stream: gap >1 s -> split
                char tbuf[16]; time_t sec = (time_t)evStart;
                struct tm tmr; localtime_r(&sec, &tmr);
                strftime(tbuf, sizeof tbuf, "%H:%M:%S", &tmr);
                rlog("[EVT] start=%s len=%.2fs in_peak=%.2f avg=%.2f batches=%d grip_peak=%.2f trig_peak=%.2f [gap split]",
                     tbuf, evLast - evStart, evPeak, evSum / evBatches, evBatches, evPeakH, evPeakT);
                evBatches = 0; evEndRun = 0;
            }
            if (evBatches == 0) { evStart = now; evPeak = 0; evSum = 0; evPeakH = 0; evPeakT = 0; }
            if (vpk > evPeak) evPeak = vpk;
            if (motor[0] > evPeakH) evPeakH = motor[0];
            if (motor[1] > evPeakH) evPeakH = motor[1];
            // Without trigger localities motor[2]/[3] are pure-routing copies, not sent to triggers -> skip trigger peak
            if (!atomic_load_explicit(&g_noTriggers, memory_order_relaxed)) {
                if (motor[2] > evPeakT) evPeakT = motor[2];
                if (motor[3] > evPeakT) evPeakT = motor[3];
            }
            evSum += vpk; evBatches++;
            evEndRun = 0;
            evLast = now;
        } else if (evBatches > 0) {
            if (++evEndRun >= 12) {   // ~128 ms of silence -> settle the segment
                char tbuf[16]; time_t sec = (time_t)evStart;
                struct tm tmr; localtime_r(&sec, &tmr);
                strftime(tbuf, sizeof tbuf, "%H:%M:%S", &tmr);
                rlog("[EVT] start=%s len=%.2fs in_peak=%.2f avg=%.2f batches=%d grip_peak=%.2f trig_peak=%.2f",
                     tbuf, now - evStart, evPeak, evSum / evBatches, evBatches, evPeakH, evPeakT);
                evBatches = 0;
            }
        }
        atomic_store(&evBusy, 0);
    }

    // Lazily create players (infinite-duration events that never expire) -> send directly (t=0).
    int anyLive = 0;
    for (int i = 0; i < g_ourCount; i++) {
        if (motor[i] > 0.0f) anyLive = 1;
        if (!g_ourPl[i] && !hg_create_player(i)) continue;
        ((void (*)(id, SEL, float))objc_msgSend)(g_paramPool[i], sel_registerName("setValue:"), motor[i]);
        ((BOOL (*)(id, SEL, NSArray *, NSTimeInterval, NSError **))orig_send_for(g_ourPl[i]))
            (g_ourPl[i], sel_registerName("sendParameters:atTime:error:"), g_paramArr[i], 0.0, NULL);
    }
    atomic_store(&g_motorsLive, anyLive);
}

// ── hg_feed_frame mutual exclusion: audio thread (real frames) and drain thread both enter ──
//   · A real frame **must** go out: spin until acquired (this function already does
//     ObjC/CoreHaptics and is not real-time safe; spinning is fine, never drop a real frame).
//   · A drain frame **may yield**: skip this tick and retry the next one (real frames win).
static _Atomic int g_feedBusy = 0;

static inline int hg_feed_trylock(void) {
    int expect = 0;
    return atomic_compare_exchange_strong_explicit(&g_feedBusy, &expect, 1,
                                                   memory_order_acquire, memory_order_relaxed);
}
static inline void hg_feed_lock_wait(void) {
    for (int i = 0; i < 200000; i++) { if (hg_feed_trylock()) return; }
    // Extreme timeout: still send (accept a slight race rather than drop a real frame).
}
static inline void hg_feed_unlock(void) { atomic_store_explicit(&g_feedBusy, 0, memory_order_release); }

// ── New data-source entry: sink L/R -> our 4 motors ──────────────────────────────
//   Audio thread: no allocation, no locks (parameters use a double-buffered acquire load).
void hg_out_feed2(float vL, float vR, uint64_t t_us, float motorOut[4]) {
    if (g_stage < 1) return;
    if (!g_isolate) {                                   // official pass-through: our motors stay silent
        // Release players once when switching to official pass-through, not every frame.
        static _Atomic int released = 0;
        if (!atomic_exchange(&released, 1)) hg_release_players();
        return;
    }
    atomic_store(&g_releasedForOfficial, 0);      // back to our takeover -> release on next switch

    atomic_fetch_add(&g_feedBatches, 1);          // heartbeat count (new data source)
    atomic_store(&g_lastBatchUs, t_us);
    atomic_store(&g_lastRealFeedUs, t_us);        // real-frame marker (drainer detects the event came back)

    hg_feed_lock_wait();
    hg_feed_frame(vL, vR, t_us, motorOut);
    hg_feed_unlock();
}

#pragma mark - Drain: after upstream stops, keep feeding zeros at the map frame rate

//   Players are infinite-duration and Consume is not called when the bus idles; the drainer
//   feeds zeros at the map frame rate until the state reaches zero. Silence threshold = 0.1 s
//   (same as AkMotionSink); start on the control thread, stop on the drain thread.
#define HG_IDLE_END_US  100000ull        // 0.1 s (same as official)

static dispatch_source_t g_drainTimer = nil;
static _Atomic int       g_draining   = 0;

static void hg_drain_stop(void);

static dispatch_source_t hg_drain_timer(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_t q = dispatch_queue_create("playcover.endfield.haptics.drain", DISPATCH_QUEUE_SERIAL);
        g_drainTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        uint64_t interval = (uint64_t)(HG_MAP_DT_SEC * 1000000000.0f);   // same as the map frame rate (~10.67 ms)
        dispatch_source_set_timer(g_drainTimer, DISPATCH_TIME_NOW, interval, 0);
        dispatch_source_set_event_handler(g_drainTimer, ^{
            if (!atomic_load(&g_draining)) return;                       // stopped (a queued callback may still run)
            if (!g_isolate) { hg_drain_stop(); return; }                 // switched to official pass-through -> done
            uint64_t now = now_us();
            if (now - atomic_load(&g_lastRealFeedUs) < 30000ull) {       // real frames returned -> hand back to sink
                hg_drain_stop(); return;
            }
            if (!hg_feed_trylock()) return;                              // a real frame is sending -> yield this tick
            hg_feed_frame(0.0f, 0.0f, now, NULL);                        // feed one zero frame -> pulses keep decaying
            hg_feed_unlock();
            if (!atomic_load(&g_motorsLive)) hg_drain_stop();            // all 4 motors at zero -> done
        });
        // Note: dispatch_source_create returns a **suspended** source; hg_drain_start does the
        // first dispatch_resume.
    });
    return g_drainTimer;
}

static void hg_drain_start(void) {
    if (atomic_exchange(&g_draining, 1)) return;          // already draining
    dispatch_resume(hg_drain_timer());
    rlog("[OUT] upstream stopped -> draining at frame rate (pulses fade naturally)");
}

static void hg_drain_stop(void) {
    if (!atomic_exchange(&g_draining, 0)) return;         // not draining
    dispatch_suspend(hg_drain_timer());
    rlog("[OUT] drain finished (pulses reached zero)");
}

// Called every control tick: upstream silent >= 0.1 s and motors still live -> start the drainer.
void hg_out_idle_tick(void) {
    if (g_stage < 1 || !g_isolate) return;
    uint64_t lb = atomic_load(&g_lastBatchUs);
    if (!lb || (now_us() - lb) < HG_IDLE_END_US) return;  // still streaming (frame interval ~10.7 ms)
    if (!atomic_load(&g_motorsLive)) return;              // already quiet
    hg_drain_start();
}

// Official pass-through: stop and release all players.
static void hg_release_players(void) {
    for (int i = 0; i < g_ourCount; i++) {
        if (!g_ourPl[i]) continue;
        NSError *err = nil;
        ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)
            (g_ourPl[i], sel_registerName("stopAtTime:error:"), 0.0, &err);
        [g_ourPl[i] release]; g_ourPl[i] = nil;
    }
}

// LT/RT travel reading and trigger-travel modulation were removed together with the gains.

#pragma mark - A3: -[sendParameters:atTime:error:] (swizzled on the concrete class)

static BOOL hg_sendParameters(id self, SEL _cmd, NSArray *params,
                              NSTimeInterval t, NSError **err) {
    // Re-entrancy guard: our own players call the original and never come here; if re-entered,
    // pass straight through.
    if (atomic_load(&g_in_a3))
        return ((BOOL (*)(id, SEL, NSArray *, NSTimeInterval, NSError **))orig_send_for(self))
                   (self, _cmd, params, t, err);
    atomic_store(&g_in_a3, 1);
    NSUInteger n = [params count];
    // Log every batch the official path sends: each batch, each parameter (parameterID /
    // value / relativeTime) together with atTime:.
    static _Atomic int cnt = 0;
    int idx = atomic_fetch_add(&cnt, 1) + 1;
    {
        NSUInteger k = n < 8 ? n : 8;            // cap at 8 (same as the mute branch)
        char lbuf[512];
        int off = snprintf(lbuf, sizeof lbuf, "[A3 #%d] atTime=%.6f n=%lu",
                           idx, t, (unsigned long)n);
        for (NSUInteger i = 0; i < k; i++) {
            id p = [params objectAtIndex:i];
            float pv  = ((float (*)(id, SEL))objc_msgSend)(p, sel_registerName("value"));
            double pr = ((double (*)(id, SEL))objc_msgSend)(p, sel_registerName("relativeTime"));
            // Parameter ID: CoreHaptics binds locality at engine creation; the only dynamic
            // parameter is HapticIntensityControl. If every parameter is that, the official
            // path cannot express left/right or per-motor differences at all.
            id pid = ((id (*)(id, SEL))objc_msgSend)(p, sel_registerName("parameterID"));
            const char *ps = (pid && [(NSString *)pid length]) ? [(NSString *)pid UTF8String] : "?";
            if (off < (int)sizeof lbuf)
                off += snprintf(lbuf + off, sizeof lbuf - off,
                                " | %lu:%s v=%.4f rt=%.6f",
                                (unsigned long)i, ps, pv, pr);
        }
        if (n > k && off < (int)sizeof lbuf)
            off += snprintf(lbuf + off, sizeof lbuf - off,
                            " | ...%lu more not logged", (unsigned long)(n - k));
        rlog("%s", lbuf);
    }
    // Mute the official haptics when isolate=1; isolate=0 = official pass-through.
    BOOL r = YES;
    if (g_isolate && n > 0 && n <= 8) {
        float saved[8] = {0};
        id objs[8] = {0};
        for (NSUInteger i = 0; i < n; i++) {
            id p = [params objectAtIndex:i];
            objs[i] = p;
            saved[i] = ((float (*)(id, SEL))objc_msgSend)(p, sel_registerName("value"));
            ((void (*)(id, SEL, float))objc_msgSend)(p, sel_registerName("setValue:"), 0.0f);
        }
        r = ((BOOL (*)(id, SEL, NSArray *, NSTimeInterval, NSError **))orig_send_for(self))
                (self, _cmd, params, t, err);
        for (NSUInteger i = 0; i < n; i++)
            ((void (*)(id, SEL, float))objc_msgSend)(objs[i], sel_registerName("setValue:"), saved[i]);
    } else {
        // More than 8 parameters: pass through unchanged, do not mute.
        r = ((BOOL (*)(id, SEL, NSArray *, NSTimeInterval, NSError **))orig_send_for(self))
                (self, _cmd, params, t, err);
    }

    // A3 is not a data source; it only mutes the official path (data comes from hg_out_feed2).
    atomic_store(&g_in_a3, 0);
    return r;
}

// Swizzle sendParameters: on one concrete class (once only).
static void swizzle_send_parameters_on(Class cls) {
    static _Atomic(uintptr_t) done[64];
    static _Atomic int dn = 0;
    int cnt = atomic_load(&dn);
    for (int i = 0; i < cnt; i++)
        if (atomic_load(&done[i]) == (uintptr_t)cls) return;   // already handled

    SEL sel = sel_registerName("sendParameters:atTime:error:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        rlog("[A3] class %s has no sendParameters: -> skip", class_getName(cls));
        return;
    }
    g_origSendParams = method_getImplementation(m);
    method_setImplementation(m, (IMP)hg_sendParameters);
    if (g_swN < SWMAX) { g_swCls[g_swN] = cls; g_swOrig[g_swN] = g_origSendParams; g_swN++; }
    else rlog("[A3] !! class table full, original IMP for %s not recorded", class_getName(cls));
    int slot = atomic_fetch_add(&dn, 1);
    if (slot < 64) atomic_store(&done[slot], (uintptr_t)cls);   // must record to prevent double swizzle
    rlog("[A3] hooked sendParameters: on class %s (original IMP=%p)",
         class_getName(cls), (void *)g_origSendParams);
}

#pragma mark - Hook A3 using the player concrete class

static id hg_createPlayerWithPattern(id self, SEL _cmd, id pattern, NSError **err) {
    // Re-entrancy guard: hg_rebuild_players builds players through the original and never
    // comes here; any other re-entry passes through the original, never recurses.
    if (atomic_load(&g_in_a2))
        return ((id (*)(id, SEL, id, NSError **))g_origCreatePlayer)(self, _cmd, pattern, err);
    atomic_store(&g_in_a2, 1);
    id player = ((id (*)(id, SEL, id, NSError **))g_origCreatePlayer)(self, _cmd, pattern, err);
    if (player) {
        Class cls = object_getClass(player);
        rlog("[A2] createPlayerWithPattern -> player=%p concrete class=%s", player, class_getName(cls));
        swizzle_send_parameters_on(cls);
    } else {
        rlog("[A2] createPlayerWithPattern -> nil (err=%s)",
             err && *err ? [[*err description] UTF8String] : "-");
    }
    atomic_store(&g_in_a2, 0);
    return player;
}

// A2b: advanced players — if the game uses this path, hooking it is the only way to see data.
static IMP g_origCreateAdvancedPlayer = NULL;
static id hg_createAdvancedPlayerWithPattern(id self, SEL _cmd, id pattern, NSError **err) {
    if (atomic_load(&g_in_a2))
        return ((id (*)(id, SEL, id, NSError **))g_origCreateAdvancedPlayer)(self, _cmd, pattern, err);
    atomic_store(&g_in_a2, 1);
    id player = ((id (*)(id, SEL, id, NSError **))g_origCreateAdvancedPlayer)(self, _cmd, pattern, err);
    if (player) {
        Class cls = object_getClass(player);
        rlog("[A2b] !! createAdvancedPlayerWithPattern -> player=%p concrete class=%s (game used the advanced path)",
             player, class_getName(cls));
        swizzle_send_parameters_on(cls);
    } else {
        rlog("[A2b] createAdvancedPlayerWithPattern -> nil (err=%s)",
             err && *err ? [[*err description] UTF8String] : "-");
    }
    atomic_store(&g_in_a2, 0);
    return player;
}

#pragma mark - Control plane (called from the control thread)

// Format one parameter set as a line (shared by [CFG] / [PARAM] to avoid duplicate formats).
static void hg_params_line(char *buf, size_t n, const hg_map_params *p) {
    snprintf(buf, n,
             "split=%d minPct=%.3f lpHZ=%.2f trigTh=%.3f trigCd=%.0fms pulseDecay=%.3f gripBleed=%.2f dt=%.6f",
             p->split, p->min_pct, p->lp_hz, p->trig_th,
             (double)p->trig_cd_us / 1000.0, p->pulse_decay, p->grip_bleed, p->dt_s);
}

// The only runtime control interface (PlayCover can call it):
//     key in split | minpct | lphz | trigth | trigcd | pulsedecay | gripbleed | isolate
//       · isolate = 1 we take over (default) / 0 official pass-through (our motors silent)
//       · other keys = map parameters (clamping in hg_map_apply_key)
//   Effective immediately (double-buffered atomic publish); no game restart, no file, no script.
void hg_haptics_set(const char *key, double value) {
    if (key == NULL) return;

    if (!strcmp(key, "isolate")) {
        int on = (value != 0.0);
        atomic_store(&g_isolate, on);
        rlog("[PARAM] isolate=%d (%s)", on, on ? "we take over" : "official pass-through");
        return;
    }

    int cur = (int)atomic_load_explicit(&g_pidx, memory_order_relaxed);
    hg_map_params np = g_pbuf[cur];                     // start from the active set
    if (!hg_map_apply_key(&np, key, value)) {
        rlog("[PARAM] !! unknown parameter key: %s", key);
        return;
    }
    g_pbuf[1 - cur] = np;                               // 1. fill the inactive buffer
    atomic_store_explicit(&g_pidx, 1 - cur, memory_order_release);   // 2. publish the index

    char line[192];
    hg_params_line(line, sizeof line, &np);
    rlog("[PARAM] %s=%g → %s", key, value, line);
}

int hg_out_batches(void) {
    return atomic_load(&g_feedBatches);        // frames from the new data source (sink L/R)
}

int hg_out_isolate(void) {
    return atomic_load(&g_isolate);
}

// Upstream silent for more than 1.2 s with an open segment -> force-settle.
// (Previously only "12 consecutive silent batches" settled it; the game often sends a few
// zeros and stops, so the event never produced an [EVT] line.)
void hg_out_settle_evt_if_idle(void) {
    uint64_t lb = atomic_load(&g_lastBatchUs);
    if (lb && (now_us() - lb) > 1200000ull && !atomic_exchange(&evBusy, 1)) {
        if (evBatches > 0) {
            char tbuf[16]; time_t sec = (time_t)evStart;
            struct tm tmr; localtime_r(&sec, &tmr);
            strftime(tbuf, sizeof tbuf, "%H:%M:%S", &tmr);
            rlog("[EVT] start=%s len=%.2fs in_peak=%.2f avg=%.2f batches=%d grip_peak=%.2f trig_peak=%.2f [silence settle]",
                 tbuf, evLast - evStart, evPeak, evSum / evBatches,
                 evBatches, evPeakH, evPeakT);
            evBatches = 0; evEndRun = 0;
        }
        atomic_store(&evBusy, 0);
    }
}

#pragma mark - Install / init

void hg_out_init(int stage) {
    g_stage = stage;

    // Initial parameters = EndfieldHapticsMap.h defaults.
    hg_map_params p0 = hg_map_defaults();
    g_pbuf[0] = p0;
    g_pbuf[1] = p0;
    g_mstate  = hg_map_state_new();
    atomic_store_explicit(&g_pidx, 0, memory_order_release);

    char line[192];
    hg_params_line(line, sizeof line, &p0);
    // idleEnd also serves as an ASCII canary in the banner after a version change.
    size_t n = strlen(line);
    snprintf(line + n, sizeof line - n, " idleEnd=%llums",
             (unsigned long long)(HG_IDLE_END_US / 1000));
    rlog("[CFG] two-channel allocation (sink L/R -> 4 motors) + minimum-intensity stretch stage=%d", g_stage);
    rlog("[CFG] effective parameters (defaults): %s", line);
    rlog("[CFG] tuning: code interface hg_haptics_set(key, value)"
         " - key in split|minpct|lphz|trigth|trigcd|pulsedecay|gripbleed|isolate (immediate)");

    // Preallocate the parameter pool (zero audio-thread allocation).
    for (int i = 0; i < 4; i++)
        g_paramPool[i] = [[CHHapticDynamicParameter alloc] initWithParameterID:@"HapticIntensityControl"
                                                                         value:0.0 relativeTime:0];
    for (int i = 0; i < 4; i++)
        g_paramArr[i] = [[NSArray alloc] initWithObjects:g_paramPool[i], nil];
}

void hg_out_install(void) {
    // A1
    {
        Class c = NSClassFromString(@"GCDeviceHaptics");
        SEL sel = sel_registerName("createEngineWithLocality:");
        Method m = c ? class_getInstanceMethod(c, sel) : NULL;
        if (m) {
            g_origCreateEngine = method_getImplementation(m);
            method_setImplementation(m, (IMP)hg_createEngineWithLocality);
            rlog("[A1] hooked GCDeviceHaptics createEngineWithLocality:");
        } else {
            rlog("[A1] !! hook failed (class or method missing)");
        }
    }
    // A2 (to get the player concrete class, then hook A3)
    {
        Class c = NSClassFromString(@"CHHapticEngine");
        SEL sel = sel_registerName("createPlayerWithPattern:error:");
        Method m = c ? class_getInstanceMethod(c, sel) : NULL;
        if (m) {
            g_origCreatePlayer = method_getImplementation(m);
            method_setImplementation(m, (IMP)hg_createPlayerWithPattern);
            rlog("[A2] hooked CHHapticEngine createPlayerWithPattern:error:");
        } else {
            rlog("[A2] !! hook failed (class or method missing)");
        }
        // Advanced player: previously "log only"; if the game used it we got no data. Now hooked.
        SEL sel2 = sel_registerName("createAdvancedPlayerWithPattern:error:");
        Method m2 = c ? class_getInstanceMethod(c, sel2) : NULL;
        if (m2) {
            g_origCreateAdvancedPlayer = method_getImplementation(m2);
            method_setImplementation(m2, (IMP)hg_createAdvancedPlayerWithPattern);
            rlog("[A2] hooked CHHapticEngine createAdvancedPlayerWithPattern:error:");
        } else {
            rlog("[A2] createAdvancedPlayerWithPattern:error: not present");
        }
    }
}