//
//  EndfieldTextureStreamingFix.m
//  PlayTools
//
//  The game picks a texture-streaming memory budget from `HGSettingParameters`. On a large map
//  the streaming manager can hit that budget and leave high-resolution character clothing at a
//  lower mip. This module raises the budget and pins the mobile budget percent through the same
//  native `OverrideWithString` path as the other Endfield fixes; it does not poll or hook
//  `RefreshInternal`.
//
//  Kept independent of EndfieldStreamingFix: the stream radius multiplier and the texture budget
//  are separate experiments. The value is read from `endfieldTextureStreamingBudget` (MB, zero
//  means off). Resolution is by il2cpp metadata at runtime; a failed lookup leaves the game
//  unpatched.
//

#import "EndfieldTextureStreamingFix.h"
#import "EndfieldRuntime.h"

#import <PlayTools/PlayTools-Swift.h>

#import <math.h>

static const char *const ef_ts_budget_field = "<textureStreamingBudget>k__BackingField";
static const char *const ef_ts_percent_field =
    "<textureStreamingMobileBudgetPercent>k__BackingField";

static const int ef_ts_min_budget = 512;
static const int ef_ts_max_budget = 8192;
static const float ef_ts_percent = 0.5f;

static const int64_t ef_ts_probe_ns = 25 * NSEC_PER_SEC;
static const int64_t ef_ts_probe_late_ns = 180 * NSEC_PER_SEC;

static bool ef_ts_started = false;
static bool ef_ts_done = false;
static int ef_ts_budget = 0;

/// Resolve the live budget and percent SettingParameter objects from the same settings instance.
static bool ef_ts_params(void **budget, void **percent) {
    void *params = EndfieldSettingParameters();
    if (params == NULL) { return false; }

    void *klass = *(void *volatile *)params;
    int budgetOffset = EndfieldRuntimeFieldOffset(klass, ef_ts_budget_field);
    int percentOffset = EndfieldRuntimeFieldOffset(klass, ef_ts_percent_field);
    if (budgetOffset < 0 || percentOffset < 0) { return false; }

    *budget = *(void **)((char *)params + budgetOffset);
    *percent = *(void **)((char *)params + percentOffset);
    return *budget != NULL && *percent != NULL;
}

static bool ef_ts_apply(void) {
    void *budgetParam = NULL;
    void *percentParam = NULL;
    if (!ef_ts_params(&budgetParam, &percentParam)) { return false; }

    int oldBudget = -1;
    float oldPercent = -1.0f;
    if (!EndfieldSettingReadInt(budgetParam, &oldBudget)) { return false; }
    if (!EndfieldSettingReadFloat(percentParam, &oldPercent)) { return false; }

    if (!EndfieldSettingOverrideInt(budgetParam, ef_ts_budget)) {
        EndfieldRuntimeLog(@"[ZEF] texture streaming: override %d MB failed", ef_ts_budget);
        return false;
    }
    if (!EndfieldSettingOverrideFloat(percentParam, ef_ts_percent)) {
        EndfieldRuntimeLog(@"[ZEF] texture streaming: override percent %.2f failed",
                           ef_ts_percent);
        return false;
    }

    EndfieldRuntimeLog(@"[ZEF] texture streaming: budget %d->%d MB, percent %.2f->%.2f "
                       @"(overridden=%d/%d)",
                       oldBudget, ef_ts_budget, oldPercent, ef_ts_percent,
                       EndfieldSettingIsOverridden(budgetParam) ? 1 : 0,
                       EndfieldSettingIsOverridden(percentParam) ? 1 : 0);
    return true;
}

static void ef_ts_probe_at(int64_t delay, bool late) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), ^{
        void *budgetParam = NULL;
        void *percentParam = NULL;
        int budget = -1;
        float percent = -1.0f;
        bool read = ef_ts_params(&budgetParam, &percentParam)
            && EndfieldSettingReadInt(budgetParam, &budget)
            && EndfieldSettingReadFloat(percentParam, &percent);
        bool overridden = budgetParam != NULL && percentParam != NULL
            && EndfieldSettingIsOverridden(budgetParam)
            && EndfieldSettingIsOverridden(percentParam);
        bool held = read && budget == ef_ts_budget
            && fabsf(percent - ef_ts_percent) < 0.0001f && overridden;

        EndfieldRuntimeLog(@"[ZEF] texture streaming: probe%s: budget=%d percent=%.2f "
                           @"overridden=%d (%@)",
                           late ? " (late)" : "", budget, percent, overridden ? 1 : 0,
                           held ? @"held" : @"DRIFTED");
    });
}

static EndfieldRetryResult ef_ts_step(void) {
    if (ef_ts_done) { return EndfieldRetryDone; }
    if (ef_ts_apply()) {
        ef_ts_done = true;
        EndfieldRuntimeNote("textureStreaming", true);
        ef_ts_probe_at(ef_ts_probe_ns, false);
        ef_ts_probe_at(ef_ts_probe_late_ns, true);
        return EndfieldRetryDone;
    }
    return EndfieldRetryAgain;
}

static void ef_ts_give_up(void) {
    EndfieldRuntimeLog(@"[ZEF] texture streaming: %s / %s never resolved, not applied",
                       ef_ts_budget_field, ef_ts_percent_field);
    EndfieldRuntimeNote("textureStreaming", false);
}

void EndfieldTextureStreamingFixStart(void) {
    if (ef_ts_started || !EndfieldRuntimeIsGame()) { return; }
    ef_ts_started = true;

    int budget = (int)PlaySettings.shared.endfieldTextureStreamingBudget;
    if (budget <= 0) { return; }
    if (budget < ef_ts_min_budget) { budget = ef_ts_min_budget; }
    if (budget > ef_ts_max_budget) { budget = ef_ts_max_budget; }
    ef_ts_budget = budget;

    EndfieldRuntimeLog(@"[ZEF] texture streaming: start with budget %d MB, percent %.2f "
                       @"(native override)",
                       ef_ts_budget, ef_ts_percent);
    EndfieldRuntimeRetryInstall(@"textureStreaming", 60, ^EndfieldRetryResult {
        return ef_ts_step();
    }, ^{
        ef_ts_give_up();
    });
}
