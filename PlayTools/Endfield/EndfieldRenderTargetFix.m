//
//  EndfieldRenderTargetFix.m
//  PlayTools
//
//  The game reads `taauResolveResolutionHeight` / `backBufferResolutionHeight` from
//  HGSettingParameters and passes them to HGResolutionSettings.UpdateMaxResolution on scene
//  changes and graphics-setting changes. On iOS both parameters are 1080, so a 4K window still
//  gets a 1080p 3D target.
//
//  Publish both values through the game's native `OverrideWithString` + `MarkFeatureDirty` path.
//  The overridden flag keeps them across the later settings refresh; no instruction patch and no
//  periodic re-write are involved. The pipeline's own refresh still reaches UpdateMaxResolution
//  with the overridden values.
//
//  Fail-closed: if the setting object or either field is missing, nothing is forced and the game
//  runs with its own values.
//

#import "EndfieldRenderTargetFix.h"
#import "EndfieldRuntime.h"

#import <PlayTools/PlayTools-Swift.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdint.h>

static bool ef_rt_started = false;
static bool ef_rt_done = false;
static int32_t ef_rt_target_height = 0;

static const char *const ef_rt_taau_field = "<taauResolveResolutionHeight>k__BackingField";
static const char *const ef_rt_back_field = "<backBufferResolutionHeight>k__BackingField";
static const int64_t ef_rt_probe_ns = 25 * NSEC_PER_SEC;
static const int64_t ef_rt_probe_late_ns = 180 * NSEC_PER_SEC;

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

static void ef_rt_probe_at(int64_t delay, bool late) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay),
                   dispatch_get_main_queue(), ^{
        void *params = EndfieldSettingParameters();
        if (params == NULL) {
            EndfieldRuntimeLog(@"[ZEF] render target: probe%s: settingParameters gone",
                               late ? " (late)" : "");
            return;
        }
        void *klass = *(void *volatile *)params;
        int taauOffset = EndfieldRuntimeFieldOffset(klass, ef_rt_taau_field);
        int backOffset = EndfieldRuntimeFieldOffset(klass, ef_rt_back_field);
        if (taauOffset < 0 || backOffset < 0) {
            EndfieldRuntimeLog(@"[ZEF] render target: probe%s: fields missing",
                               late ? " (late)" : "");
            return;
        }
        int taau = -1;
        int back = -1;
        bool ok = EndfieldSettingReadInt(*(void **)((char *)params + taauOffset), &taau)
            && EndfieldSettingReadInt(*(void **)((char *)params + backOffset), &back);
        bool held = ok && taau == ef_rt_target_height && back == ef_rt_target_height;
        EndfieldRuntimeLog(@"[ZEF] render target: probe%s: taau=%d back=%d (%@)",
                           late ? " (late)" : "", taau, back, held ? @"held" : @"DRIFTED");
    });
}

static EndfieldRetryResult ef_rt_step(void) {
    if (ef_rt_done) { return EndfieldRetryDone; }
    if (!ef_rt_height_valid()) {
        EndfieldRuntimeLog(@"[ZEF] render target: invalid target height %d", ef_rt_target_height);
        EndfieldRuntimeNote("3d target", false);
        return EndfieldRetryAbort;
    }

    void *params = EndfieldSettingParameters();
    if (params == NULL) { return EndfieldRetryAgain; }
    void *klass = *(void *volatile *)params;
    int taauOffset = EndfieldRuntimeFieldOffset(klass, ef_rt_taau_field);
    int backOffset = EndfieldRuntimeFieldOffset(klass, ef_rt_back_field);
    if (taauOffset < 0 || backOffset < 0) { return EndfieldRetryAgain; }

    void *taau = *(void **)((char *)params + taauOffset);
    void *back = *(void **)((char *)params + backOffset);
    if (taau == NULL || back == NULL) { return EndfieldRetryAgain; }

    int oldTaau = -1;
    int oldBack = -1;
    if (!EndfieldSettingReadInt(taau, &oldTaau) || !EndfieldSettingReadInt(back, &oldBack)) {
        return EndfieldRetryAgain;
    }

    if (!EndfieldSettingOverrideInt(taau, ef_rt_target_height)) {
        return EndfieldRetryAgain;
    }
    if (!EndfieldSettingOverrideInt(back, ef_rt_target_height)) {
        EndfieldSettingOverrideInt(taau, oldTaau);
        EndfieldRuntimeLog(@"[ZEF] render target: back override failed, restored taau");
        return EndfieldRetryAgain;
    }

    ef_rt_done = true;
    EndfieldRuntimeNote("3d target", true);
    EndfieldRuntimeLog(@"[ZEF] render target: override taau %d->%d, back %d->%d (native override)",
                       oldTaau, ef_rt_target_height, oldBack, ef_rt_target_height);
    ef_rt_probe_at(ef_rt_probe_ns, false);
    ef_rt_probe_at(ef_rt_probe_late_ns, true);
    return EndfieldRetryDone;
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
    EndfieldRuntimeRetryInstall(@"3d target", 60, ^EndfieldRetryResult {
        return ef_rt_step();
    }, ^{
        EndfieldRuntimeLog(@"[ZEF] render target: HGSettingParameters fields never resolved, "
                           @"not applied");
        EndfieldRuntimeNote("3d target", false);
    });
}
