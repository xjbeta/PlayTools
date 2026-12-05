//
//  EndfieldHapticsFix.m — gate 1 (claim GCController.playerIndex) + data source (sink L/R)
//
//  Root cause: the system reports `GCController.playerIndex` as **-1** (unassigned), so the
//  game cannot match the pad and never creates the Wwise motion sink; both pad rumble and
//  attack rumble stop working.
//  Fix: claim the real property as 0 (the slot the game expects); fall back to a getter that
//  always returns 0 only when the property refuses to take it. The game then matches the pad,
//  builds its own sink and sends its own data — both symptoms heal by themselves.
//  (The old P1/P2 patches that fixed one match site and the retrigger fallback are gone —
//  see STATE §100.)
//
//  Warning: no game binary is modified. With multiple pads every pad is treated as player 1
//  (no effect with a single pad).
//  Warning: the output side (4-motor fan-out / A1-A2-A3 hooks) is in EndfieldHapticsOut.m —
//  keep the two files separate.
//  See haptics/STATE.md §100 and haptics/memory/topics/11-haptics-rumble-root-cause-and-fix.md
//
#import "EndfieldHapticsFix.h"
#import "EndfieldHapticsLog.h"
#import "EndfieldHapticsOut.h"          // data source = sink L/R -> hg_out_feed2
#import "../Endfield/EndfieldRuntime.h"

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>

#pragma mark - Gate 1: GCController.playerIndex

static IMP g_origPlayerIndex = NULL;
static _Atomic int g_installed = 0;
static _Atomic int g_piLogged = 0;

static NSInteger hg_playerIndex(id self, SEL _cmd) {
    NSInteger real = g_origPlayerIndex ? ((NSInteger (*)(id, SEL))g_origPlayerIndex)(self, _cmd) : -1;
    if (atomic_fetch_add(&g_piLogged, 1) < 5)
        rlog("[GATE] GCController.playerIndex real=%lld -> reporting 0 to the game", (long long)real);
    return 0;
}

// Fallback: only installed when the real property refuses to take 0.
static void hg_gate_swizzle(void) {
    if (atomic_load(&g_installed)) return;
    Class c = NSClassFromString(@"GCController");
    Method m = c ? class_getInstanceMethod(c, sel_registerName("playerIndex")) : NULL;
    if (m == NULL) { rlog("[GATE] !! fallback failed: GCController.playerIndex unavailable"); return; }
    g_origPlayerIndex = method_getImplementation(m);
    method_setImplementation(m, (IMP)hg_playerIndex);
    atomic_store(&g_installed, 1);
    rlog("[GATE] fallback: playerIndex getter -> always 0 (original IMP=%p)", (void *)g_origPlayerIndex);
}

// Preferred path: the property is read/write (GCController.h), so claim the pad for player 1
// instead of lying in the getter. Returns YES when the pad really reports 0 afterwards.
static BOOL hg_claim_controller(id controller) {
    if (controller == nil) return NO;
    @try {
        SEL setSel = sel_registerName("setPlayerIndex:");
        SEL getSel = sel_registerName("playerIndex");
        if ([controller respondsToSelector:setSel])
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(controller, setSel, 0);
        NSInteger idx = [controller respondsToSelector:getSel]
            ? ((NSInteger (*)(id, SEL))objc_msgSend)(controller, getSel) : -1;
        rlog("[GATE] claimed %s -> playerIndex=%ld", class_getName([controller class]), (long)idx);
        return idx == 0;
    } @catch (NSException *ex) {
        rlog("[GATE] !! claim exception: %s", ex.reason.UTF8String ?: "?");
        return NO;
    }
}

// Load GameController so the class exists before a pad connects, then claim what is already
// there and follow later connections. No polling.
static void hg_gate_install(void) {
    static bool started = false;
    if (started) return;
    started = true;

    dlopen("/System/Library/Frameworks/GameController.framework/GameController", RTLD_NOW);
    Class c = NSClassFromString(@"GCController");
    if (c == Nil) {
        rlog("[GATE] !! GCController still missing after loading GameController");
        return;
    }

    // Register before enumerating: a pad discovered while dlopen runs may post its
    // connect notification before we get here, but it is already in `controllers` by then.
    [[NSNotificationCenter defaultCenter]
        addObserverForName:@"GCControllerDidConnectNotification"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                 usingBlock:^(NSNotification *note) {
        if (!hg_claim_controller(note.object)) hg_gate_swizzle();
    }];

    BOOL claimed = YES;
    id arr = ((id (*)(id, SEL))objc_msgSend)((id)c, sel_registerName("controllers"));
    NSUInteger count = arr ? [arr count] : 0;
    for (id controller in arr) {
        if (!hg_claim_controller(controller)) claimed = NO;
    }
    if (!claimed) hg_gate_swizzle();
    rlog("[GATE] install done: %lu controller(s) present, property claim %s",
         (unsigned long)count, claimed ? "succeeded (no fallback)" : "failed -> getter fallback");
}

#pragma mark - Heartbeat helpers (controller list + pad capabilities)

static id hg_really_controllers(void) {
    Class c = NSClassFromString(@"GCController");
    if (!c) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(c, sel_registerName("controllers"));
}

// Pad capability summary — same criteria as `haptics/tools/haptics_localities.swift`:
// name/category, locality count, whether both grips / trigger motors exist -> output mode.
static void hg_log_pad_status(id ct, id sup) {
    if (!ct) { rlog("[CTRL] pad status: no controller"); return; }
    NSString *vn = ((id (*)(id, SEL))objc_msgSend)(ct, sel_registerName("vendorName"));
    NSString *pc = ((id (*)(id, SEL))objc_msgSend)(ct, sel_registerName("productCategory"));
    BOOL hasLH = NO, hasRH = NO, hasLT = NO, hasRT = NO;
    if ([sup isKindOfClass:[NSSet class]] || [sup isKindOfClass:[NSArray class]]) {
        hasLH = [sup containsObject:@"Left Handle"];
        hasRH = [sup containsObject:@"Right Handle"];
        hasLT = [sup containsObject:@"Left Trigger"];
        hasRT = [sup containsObject:@"Right Trigger"];
    }
    BOOL dual = hasLH && hasRH, trig = hasLT && hasRT;
    const char *mode = trig ? "4 motors (grips + triggers, split active)"
                            : (dual ? "2 motors (grips only, auto fallback to pure routing)"
                                    : "1 route (Default)");
    rlog("[CTRL] pad status: %s / %s - localities=%lu - grips=%s - trigger motors=%s -> output=%s",
         vn ? [vn UTF8String] : "?", pc ? [pc UTF8String] : "?",
         (unsigned long)(sup ? [sup count] : 0),
         dual ? "yes" : "no", trig ? "yes" : "no", mode);
}

// Look at the controller array on each heartbeat: log on change or every 10 beats.
void hg_fix_log_ctrl_heartbeat(void) {
    @try {
        id arr = hg_really_controllers();
        NSUInteger cnt = arr ? [arr count] : 0;
        static unsigned long hbLastCnt = 999; static void *hbLastHap = NULL;
        static unsigned long hbLastLoc = 999; static int hbCtrlTick = 0;
        id ct = cnt ? [arr objectAtIndex:0] : nil;
        id hap = ct ? ((id (*)(id, SEL))objc_msgSend)(ct, sel_registerName("haptics")) : nil;
        id sup = hap ? ((id (*)(id, SEL))objc_msgSend)(hap, sel_registerName("supportedLocalities")) : nil;
        unsigned long nl = (unsigned long)(sup ? [sup count] : 0);
        BOOL changed = (cnt != hbLastCnt || (void *)hap != hbLastHap || nl != hbLastLoc);
        if (changed || ++hbCtrlTick >= 10) {
            hbCtrlTick = 0;
            if (cnt == 0) {
                rlog("[CTRL] heartbeat: controllers() is empty !!");
            } else {
                char d[160]; hg_flat(d, sizeof d, [ct description]);
                rlog("[CTRL] heartbeat%s: count=%lu [0] haptics=%p localities=%lu | %s",
                     changed ? " *changed" : "", cnt, hap, nl, d);
                if (changed) hg_log_pad_status(ct, sup);   // pad capability summary on change
            }
            hbLastCnt = cnt; hbLastHap = (void *)hap; hbLastLoc = nl;
        }
    } @catch (NSException *ex) { /* ignore */ }
}

#pragma mark - Data source: the two channels of AkMotionSink::Consume

// ══════════════════════════════════════════════════════════════════════════
// Data source = the two channels of Wwise motion (true left/right): hook the data entry
// point **Consume** of `AkMotionSink`.
//   Consume(this = sink, AkAudioBuffer* in, AkRamp gain)      // gain arrives in s0/s1
//     · sink: channel count [sink+0x20] = 2, samples per channel [sink+0x24] = 256
//     · buffer: total samples [buf+0x10] = 512, data pointer [buf]; **planar** layout
//               (first 256 = channel 0 = left, next 256 = channel 1 = right)
//   Each frame takes the **per-channel peak** -> `hg_out_feed2` drives the 4 motors
//   (**no scaling**, official values as-is) and then **passes through** the original
//   implementation, so the game's own chain is untouched (A3 mutes the official path).
//
// **No hardcoded addresses** (works for CN/global builds and future updates):
//   1. find the function in `__text` by Consume's instruction signature (masks below);
//   2. find the 8-byte pointer to it in `__DATA_CONST` / `__DATA` = the vtable slot;
//   -> no constants change across builds; if not found, **stay silent** (one log line).
//   The binary is **arm64 (not arm64e)**, so vtable entries are plain pointers and can be
//   rewritten directly (on-disk chained fixups are resolved by dyld at load time).
//   See haptics/STATE.md §101 §102,
//   haptics/memory/topics/07-endfield-haptics-signal-sources.md §8
// ══════════════════════════════════════════════════════════════════════════

// The three instructions at the Consume entry (mask match; word1 pins only the opcode = cbz w8).
#define HG_SINK_SIG0_MASK  0xFFFFFFFFu
#define HG_SINK_SIG0_VAL   0x39402028u   // ldrb w8, [x1, #8]
#define HG_SINK_SIG1_MASK  0xFF000000u
#define HG_SINK_SIG1_VAL   0x34000000u   // cbz  w8, …
#define HG_SINK_SIG2_MASK  0xFFFFFFFFu
#define HG_SINK_SIG2_VAL   0x7940202Bu   // ldrh w11, [x1, #0x10]

static void (*g_sinkConsumeOrig)(void *, void *, float, float) = NULL;
static _Atomic int      g_sinkInstalled = 0;
static _Atomic int      g_sinkCalls = 0;
static _Atomic uint64_t g_sinkLastLogUs = 0;

// Data source body: take both peaks per frame -> hg_out_feed2, then pass through the original.
static void hg_sink_consume(void *self, void *buf, float g0, float g1) {
    int n = atomic_fetch_add(&g_sinkCalls, 1) + 1;

    // sink: [+0x20] = channels (2), [+0x24] = samples per channel (256)
    int nch = 0, stride = 0;
    if (self) { nch = *(int *)((char *)self + 0x20); stride = *(int *)((char *)self + 0x24); }
    // buffer: **planar** (first stride = channel 0 = left, next stride = channel 1 = right)
    int bsmp = 0; float *pd = NULL;
    if (buf) {
        bsmp = (int)(*(unsigned short *)((char *)buf + 0x10));
        pd   = *(float **)((char *)buf);
    }

    float pk[2] = {0.0f, 0.0f};
    if (pd && nch >= 1 && nch <= 2 && stride > 0 && stride <= 4096 &&
        (size_t)stride * nch <= (size_t)bsmp) {
        for (int ch = 0; ch < nch; ch++) {
            const float *base = pd + (size_t)ch * stride;
            float m = 0.0f;
            for (int i = 0; i < stride; i++) { float a = fabsf(base[i]); if (a > m) m = a; }
            pk[ch] = m;
        }
    }

    // Raw peaks go straight to the output side (no scaling).
    float vL = pk[0], vR = pk[1];

    uint64_t t = now_us();
    int doLog = (n <= 20 || (t - atomic_load(&g_sinkLastLogUs)) > 1000000ull);
    if (doLog) atomic_store(&g_sinkLastLogUs, t);

    float motor[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    hg_out_feed2(vL, vR, t, motor);             // hand to the output side (two channels -> 4 motors)

    if (doLog)
        rlog("[SINK] #%d ch=%d samples/ch=%d | raw peak=%.4f %.4f"
             " | motors Lgrip=%.3f Rgrip=%.3f Ltrig=%.3f Rtrig=%.3f",
             n, nch, stride, pk[0], pk[1],
             motor[0], motor[1], motor[2], motor[3]);

    if (g_sinkConsumeOrig) g_sinkConsumeOrig(self, buf, g0, g1);
}

// Find an 8-byte pointer to `target` in __DATA_CONST / __DATA and return its slot address (NULL if absent).
static void *hg_find_pointer_slot(void *base, uintptr_t target) {
    const struct mach_header_64 *h = (const struct mach_header_64 *)base;
    if (h->magic != MH_MAGIC_64) return NULL;
    const unsigned char *p = (const unsigned char *)base + sizeof(struct mach_header_64);
    const unsigned char *end = p + h->sizeofcmds;
    for (uint32_t i = 0; i < h->ncmds && p + sizeof(struct load_command) <= end; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmdsize < sizeof(struct load_command) || p + lc->cmdsize > end) break;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *sg = (const struct segment_command_64 *)lc;
            if (strncmp(sg->segname, "__DATA_CONST", sizeof(sg->segname)) == 0 ||
                strncmp(sg->segname, "__DATA",       sizeof(sg->segname)) == 0) {
                uintptr_t *w = (uintptr_t *)((uintptr_t)base + sg->vmaddr);
                size_t n = (size_t)(sg->vmsize / sizeof(uintptr_t));
                for (size_t k = 0; k < n; k++)
                    if (w[k] == target) return &w[k];
            }
        }
        p += lc->cmdsize;
    }
    return NULL;
}

static void hg_sink_probe_install(void) {
    if (atomic_load(&g_sinkInstalled)) return;
    void *base = EndfieldRuntimeImageBase();
    if (base == NULL) return;                       // UnityFramework not loaded yet; the add-image callback will retry

    // 1. Find Consume in __text by instruction signature (no hardcoding -> both builds/updates work).
    static const uint32_t masks[3]  = { HG_SINK_SIG0_MASK, HG_SINK_SIG1_MASK, HG_SINK_SIG2_MASK };
    static const uint32_t values[3] = { HG_SINK_SIG0_VAL,  HG_SINK_SIG1_VAL,  HG_SINK_SIG2_VAL  };
    void *consume = EndfieldRuntimeScanText(masks, values, 3);
    if (consume == NULL) {
        rlog("[SINK] !! Consume signature not found (version changed?) - not hooking, staying silent");
        atomic_store(&g_sinkInstalled, 1);          // image is loaded; a miss means no match -> do not retry
        return;
    }

    // 2. Find the 8-byte pointer to it in a data segment = the vtable slot.
    void **slot = (void **)hg_find_pointer_slot(base, (uintptr_t)consume);
    if (slot == NULL) {
        rlog("[SINK] !! found Consume %p but no vtable slot points to it - not hooking", consume);
        atomic_store(&g_sinkInstalled, 1);
        return;
    }

    g_sinkConsumeOrig = (void (*)(void *, void *, float, float))consume;
    void *repl = (void *)hg_sink_consume;
    if (!EndfieldRuntimeWriteMemory(slot, &repl, sizeof(repl))) {
        rlog("[SINK] !! failed to patch vtable slot %p", (void *)slot);
        return;
    }
    atomic_store(&g_sinkInstalled, 1);
    rlog("[SINK] * hooked sink Consume (function %p, slot %p) - data source: two channels -> 4 motors",
         consume, (void *)slot);
}

#pragma mark - Public interface (signatures unchanged; EndfieldHapticsOut.m / Main.m depend on them)

// One-shot sink install: called as soon as the UnityFramework image is mapped.
// Do not scan inside the loader callback — that would stretch UnityFramework's load on
// whatever thread dlopen()s it. Haptics cannot flow before gameplay, so run it off-thread.
static void hg_sink_image_added(const struct mach_header *header, intptr_t slide) {
    if (!EndfieldRuntimeImageIsUnityFramework(header)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        hg_sink_probe_install();
    });
}

// Called from the A1 hook (EndfieldHapticsOut.m): log the current controllers() count.
void hg_fix_on_a1(id engine, int idx) {
    (void)engine;
    @try {
        id arr = hg_really_controllers();
        rlog("[CTRL] A1 #%d controllers().count=%lu", idx,
             (unsigned long)(arr ? [arr count] : 0));
    } @catch (NSException *ex) { (void)ex; }
}

void hg_fix_install(void) {
    rlog("[GATE] install: gate 1 (claim playerIndex) + data source (AkMotionSink::Consume L/R)"
         " - one shot, driven by image load / controller connect");
    hg_gate_install();
    // If UnityFramework is already mapped this installs now; otherwise the add-image
    // callback fires when it appears. Either way the scan runs once.
    hg_sink_probe_install();
    _dyld_register_func_for_add_image(hg_sink_image_added);
}
