//
//  EndfieldRenderTargetFix.m
//  PlayTools
//
//  The game refreshes its render-target settings on scene changes and on graphics-setting
//  changes: HGRenderPipeline.OnRenderTargetSettingsChanged reads the two managed
//  SettingParameter<int> values (taauResolveResolutionHeight / backBufferResolutionHeight)
//  and tail-calls HGResolutionSettings.UpdateMaxResolution(taauHeight, backHeight).
//  On iOS those parameters are 1080, so a 4K window still gets a 1080p 3D target.
//
//  This module patches the two `mov` instructions at the head of the 2-argument
//  UpdateMaxResolution. They copy the caller's heights into x20/x19; replacing them with
//  `movz` makes every call - the initial one and every later settings refresh - use the
//  PlayCover render-target height. The method is resolved through il2cpp metadata, not a
//  build-specific instruction signature, so a game update does not invalidate the anchor.
//
//  Fail-closed: if the method is missing, its entry has no expected move pair, or the
//  write does not read back, nothing is written (or the first word is restored) and the
//  game runs unpatched.
//

#import "EndfieldRenderTargetFix.h"
#import "EndfieldRuntime.h"

#import <PlayTools/PlayTools-Swift.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

static bool ef_rt_started = false;
static bool ef_rt_patched = false;
static bool ef_rt_metadata_warned = false;
static int32_t ef_rt_target_height = 0;

// Match the other Endfield name-resolved hooks: start immediately and retry, instead of
// duplicating EndfieldRuntimeClass's six-second il2cpp init gate here.
static const int ef_rt_max_attempts = 60;
static const int64_t ef_rt_retry_ns = 2 * NSEC_PER_SEC;

/// ARM64 `movz Wd, #imm16`.
static uint32_t ef_rt_movz(uint32_t reg, uint32_t imm16) {
    return 0x52800000u | ((imm16 & 0xFFFFu) << 5) | (reg & 0x1Fu);
}

/// Decode `mov Xd, Xsrc` / `mov Wd, Wsrc` and return the destination register. The
/// compiler has used x19/x20 for these two moves in every build so far, but decoding the
/// destination keeps the patch valid if register allocation changes.
static bool ef_rt_mov_dst(uint32_t word, uint32_t src, uint32_t *dst) {
    bool is64 = (word & 0xFFE0FFE0u) == 0xAA0003E0u;
    bool is32 = (word & 0x7FE0FFE0u) == 0x2A0003E0u;
    if (!is64 && !is32) { return false; }
    if (((word >> 16) & 0x1Fu) != src) { return false; }
    uint32_t reg = word & 0x1Fu;
    if (reg == 31) { return false; }   // xzr / sp cannot hold the height
    *dst = reg;
    return true;
}

/// The 3D target height, independent of the UI-resolution switch. A positive
/// `endfieldRenderTargetHeight` wins; 0 means window height x scaler.
static int32_t ef_rt_read_target_height(void) {
    NSInteger customHeight = PlaySettings.shared.endfieldRenderTargetHeight;
    if (customHeight > 0) { return (int32_t)customHeight; }
    CGFloat height = PlaySettings.shared.windowSizeHeight;
    double scaler = PlaySettings.shared.customScaler;
    return (int32_t)llround(height * scaler);
}

static bool ef_rt_height_valid(void) {
    return ef_rt_target_height > 0 && ef_rt_target_height <= 0xFFFF;
}

/// Replace the two moves that copy the caller's heights into callee-saved registers.
/// `backWord` / `taauWord` are the original `mov` instructions, used both to verify the
/// site and to preserve the destination registers chosen by this build's compiler.
static bool ef_rt_apply_patch(uint32_t *backSite, uint32_t *taauSite,
                              uint32_t backWord, uint32_t taauWord,
                              const char *source) {
    if (backSite == NULL || taauSite == NULL || !ef_rt_height_valid()) {
        EndfieldRuntimeLog(@"[ZEF] render target: invalid site or target height %d",
                           ef_rt_target_height);
        return false;
    }

    uint32_t backDst = 0;
    uint32_t taauDst = 0;
    if (!ef_rt_mov_dst(backWord, 2, &backDst)
        || !ef_rt_mov_dst(taauWord, 1, &taauDst)) {
        EndfieldRuntimeLog(@"[ZEF] render target: unexpected move pair %08X %08X",
                           backWord, taauWord);
        return false;
    }

    uint32_t originalBack = 0;
    uint32_t originalTaau = 0;
    if (!EndfieldRuntimeReadMemory(backSite, &originalBack, sizeof(originalBack))
        || !EndfieldRuntimeReadMemory(taauSite, &originalTaau, sizeof(originalTaau))) {
        return false;
    }

    uint32_t newBack = ef_rt_movz(backDst, (uint32_t)ef_rt_target_height);
    uint32_t newTaau = ef_rt_movz(taauDst, (uint32_t)ef_rt_target_height);
    if (originalBack == newBack && originalTaau == newTaau) {
        ef_rt_patched = true;
        return true;
    }
    if (originalBack != backWord || originalTaau != taauWord) {
        EndfieldRuntimeLog(@"[ZEF] render target: site changed (%08X %08X), not patched",
                           originalBack, originalTaau);
        return false;
    }

    // Write both, then verify. A failure on the second word restores the first one, so a
    // half-applied pair never remains.
    if (!EndfieldRuntimeWriteMemory(backSite, &newBack, sizeof(newBack))) {
        EndfieldRuntimeLog(@"[ZEF] render target: back-buffer write failed");
        return false;
    }
    if (!EndfieldRuntimeWriteMemory(taauSite, &newTaau, sizeof(newTaau))) {
        EndfieldRuntimeWriteMemory(backSite, &originalBack, sizeof(originalBack));
        EndfieldRuntimeLog(@"[ZEF] render target: TAAU write failed, restored back-buffer word");
        return false;
    }

    uint32_t readBack = 0;
    uint32_t readTaau = 0;
    if (!EndfieldRuntimeReadMemory(backSite, &readBack, sizeof(readBack))
        || !EndfieldRuntimeReadMemory(taauSite, &readTaau, sizeof(readTaau))
        || readBack != newBack || readTaau != newTaau) {
        EndfieldRuntimeWriteMemory(backSite, &originalBack, sizeof(originalBack));
        EndfieldRuntimeWriteMemory(taauSite, &originalTaau, sizeof(originalTaau));
        EndfieldRuntimeLog(@"[ZEF] render target: read-back mismatch, restored originals");
        return false;
    }

    ef_rt_patched = true;
    EndfieldRuntimeLog(@"[ZEF] render target: forced UpdateMaxResolution to %d @ %p (%s)",
                       ef_rt_target_height, (void *)backSite, source);
    return true;
}

/// Find the adjacent `mov ... , x2` / `mov ... , x1` pair at the method entry. It is at
/// +0x10/+0x14 in 1.5.3 and 1.7.2, but scanning a small window keeps the anchor alive
/// if a future compiler reorders the prologue.
static bool ef_rt_find_mov_pair(uint32_t *entry, uint32_t **backSite,
                                uint32_t **taauSite) {
    uint32_t words[32];
    if (entry == NULL
        || !EndfieldRuntimeReadMemory(entry, words, sizeof(words))) {
        return false;
    }
    for (int i = 0; i + 1 < 32; i++) {
        uint32_t dst = 0;
        if (ef_rt_mov_dst(words[i], 2, &dst)
            && ef_rt_mov_dst(words[i + 1], 1, &dst)) {
            *backSite = entry + i;
            *taauSite = entry + i + 1;
            return true;
        }
        if (ef_rt_mov_dst(words[i], 1, &dst)
            && ef_rt_mov_dst(words[i + 1], 2, &dst)) {
            *taauSite = entry + i;
            *backSite = entry + i + 1;
            return true;
        }
    }
    return false;
}

/// `HGResolutionSettings` is nested inside `HGRenderPipeline`, so il2cpp_class_from_name
/// is not reliable for it. Walk the declaring class's nested types by name instead; direct
/// name lookups cover builds that expose the nested name directly.
static void *ef_rt_resolution_settings_class(void) {
    void *pipeline = EndfieldRuntimeClass("HG.Rendering.Runtime", "HGRenderPipeline");
    if (pipeline != NULL) {
        typedef void *(*ef_nested_fn)(void *, void **);
        typedef const char *(*ef_class_name_fn)(void *);
        ef_nested_fn nested = (ef_nested_fn)dlsym(RTLD_DEFAULT,
                                                   "il2cpp_class_get_nested_types");
        ef_class_name_fn className = (ef_class_name_fn)dlsym(RTLD_DEFAULT,
                                                              "il2cpp_class_get_name");
        if (nested != NULL && className != NULL) {
            void *iter = NULL;
            for (int i = 0; i < 64; i++) {
                void *child = nested(pipeline, &iter);
                if (child == NULL) { break; }
                const char *name = className(child);
                if (name != NULL && strcmp(name, "HGResolutionSettings") == 0) {
                    return child;
                }
            }
        }
    }

    void *klass = EndfieldRuntimeClass("HG.Rendering.Runtime", "HGResolutionSettings");
    if (klass == NULL) {
        klass = EndfieldRuntimeClass("HG.Rendering.Runtime",
                                     "HGRenderPipeline.HGResolutionSettings");
    }
    return klass;
}

/// Metadata path: resolve `HGResolutionSettings.UpdateMaxResolution(int,int)` by name.
/// This survives the 1.5.3 -> 1.7.2 codegen change that breaks the old 20-word signature.
/// EndfieldRuntimeClass itself waits out il2cpp init; this retries until it answers.
static void ef_rt_metadata_attempt(int remaining) {
    if (!ef_rt_started || ef_rt_patched) { return; }
    if (!ef_rt_height_valid()) {
        EndfieldRuntimeNote("3d target", false);
        return;
    }

    void *klass = ef_rt_resolution_settings_class();
    if (klass != NULL) {
        void *method = EndfieldRuntimeMethod(klass, "UpdateMaxResolution", 2);
        uint32_t *entry = method != NULL
            ? (uint32_t *)EndfieldRuntimeMethodPointer(method) : NULL;
        uint32_t *backSite = NULL;
        uint32_t *taauSite = NULL;
        if (entry != NULL && ef_rt_find_mov_pair(entry, &backSite, &taauSite)) {
            if (ef_rt_apply_patch(backSite, taauSite,
                                  *backSite, *taauSite, "metadata")) {
                EndfieldRuntimeNote("3d target", true);
                return;
            }
        } else if (entry != NULL && !ef_rt_metadata_warned) {
            ef_rt_metadata_warned = true;
            EndfieldRuntimeLog(@"[ZEF] render target: metadata entry %p has no mov pair",
                               (void *)entry);
        }
    }

    if (remaining <= 0) {
        EndfieldRuntimeLog(@"[ZEF] render target: metadata lookup gave up");
        EndfieldRuntimeNote("3d target", false);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ef_rt_retry_ns),
                   dispatch_get_main_queue(), ^{
        ef_rt_metadata_attempt(remaining - 1);
    });
}

void EndfieldRenderTargetFixStart(void) {
    if (ef_rt_started || !EndfieldRuntimeIsGame()) { return; }
    ef_rt_started = true;
    // Read PlaySettings on the caller's (main) thread.
    ef_rt_target_height = ef_rt_read_target_height();
    if (!ef_rt_height_valid()) {
        EndfieldRuntimeLog(@"[ZEF] render target: invalid target height %d",
                           ef_rt_target_height);
        EndfieldRuntimeNote("3d target", false);
        return;
    }
    ef_rt_metadata_attempt(ef_rt_max_attempts);
}
