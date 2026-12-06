//
//  EndfieldStreamingFix.m
//  PlayTools
//
//  What this changes
//  -----------------
//  The game swaps the real mesh for a baked HLOD mesh at a fixed distance. Those distances live
//  in the "Streaming" feature parameters and are picked by device tier at boot; there is no
//  in-game option for them. On a Mac the tier is conservative, so anything ~128 m out is already
//  the baked mesh.
//
//  Why a one-shot write is not enough
//  ----------------------------------
//  `HGRenderPipelineSettingHub.OverrideSettingParameter` writes once, and the game re-feeds its
//  saved setting table / re-applies the tier table at scene transitions. Every one of those paths
//  ends in `SettingParameter<T>.Refresh(bool)`, which recomputes the value and writes it back.
//  A plain backing-field write is therefore lost. The native `OverrideWithString()` sets the
//  overridden flag that `Refresh` respects, and `MarkFeatureDirty()` publishes the value
//  immediately. No polling and no vtable hook are involved.
//
//  Streaming and shadow use this native path exclusively. If the API is unavailable or a value
//  is rejected, the module logs and leaves that value unchanged; there is no Force fallback.
//
//  The ladder
//  ----------
//  Ring 1 (the real mesh) scales linearly, the outer rings by the k-th root of the multiplier -
//  they are barely visible, and scaling them linearly only burns memory. Bases are the values
//  the game actually resolves at 1x, not the code defaults (see lldb_stream_values.py):
//
//      chunkLoadRadius        128 * m
//      defaultLayerLoadRadius  96 * m          (where the real mesh ends)
//      hlod0LayerLoadRadius   256 * sqrt(m)
//      hlod1LayerLoadRadius  1024 * cbrt(m)
//      hlod2LayerLoadRadius  2048 * 4th root(m)
//      colliderLayerLoadRadius 128 * m         (never inside the default ring)
//      tinyLayerLoadRadius     96 * sqrt(m)     (companions of the real-mesh ring)
//      lightingLayerLoadRadius 96 * sqrt(m)
//
//  The low-memory trio is given the same ladder: its shipped values (128/512/1280) are lower
//  than the normal set, and mixing them with a scaled default ring can invert the order.
//
//  Why it survives a game update
//  -----------------------------
//  Nothing here is an offset. Class, static field, instance fields, the parameter class, the
//  method and its vtable slot are all looked up by name through il2cpp metadata
//  (EndfieldRuntime). If a rename makes any lookup fail, the module logs and returns - the game
//  runs unpatched.
//
//  Timing, copied from the other name-resolved hooks (see EndfieldRenderTargetFix.m): start
//  immediately and retry every 2 s for two minutes, letting EndfieldRuntimeClass's own six-second
//  il2cpp gate decide when the metadata is readable.
//
//  Probes at ~25 s and ~180 s read the values back and say whether the override held.
//

#import "EndfieldStreamingFix.h"
#import "EndfieldRuntime.h"

#import <PlayTools/PlayTools-Swift.h>

#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

// Everything the module needs from the game, by name.
static const char *const ef_ss_params_class = "StreamingSettingParameters";
static const char *const ef_ss_params_static = "s_parameters";
static const char *const ef_ss_field_chunk = "chunkLoadRadius";
static const char *const ef_ss_field_default = "defaultLayerLoadRadius";

// Shadow preset A, applied through the same SettingParameter refresh path as streaming.
// A single CSM cascade removes the internal cascade boundary; 2048 keeps the near field sharp.
// The values are fixed for now; once the visual result is accepted this becomes a PlaySettings
// toggle instead of being tied to the streaming multiplier.
static const char *const ef_ss_shadow_split_count = "<csmSplitCount>k__BackingField";
static const char *const ef_ss_shadow_tile_resolution =
    "<csmShadowMapTileResolution>k__BackingField";
static const char *const ef_ss_shadow_max_distance = "<csmMaxDistance>k__BackingField";
static const char *const ef_ss_shadow_fade_inner =
    "<csmFadeInnerDistance>k__BackingField";

static const int ef_ss_shadow_split_count_value = 1;
static const int ef_ss_shadow_tile_resolution_value = 2048;
static const float ef_ss_shadow_max_distance_value = 25.0f;
static const float ef_ss_shadow_fade_inner_value = 18.0f;

// Shadow preset A, published through the game's native OverrideWithString path. On success the
// overridden flag is what keeps the values; there is no RefreshInternal registration or fallback.
static bool ef_ss_shadow_set_int(void *param, int value) {
    if (!EndfieldSettingOverrideInt(param, value)) {
        EndfieldRuntimeLog(@"[ZEF] shadow: override int %d failed", value);
        return false;
    }
    EndfieldRuntimeLog(@"[ZEF] shadow: override int %d (overridden=%d)",
                       value, EndfieldSettingIsOverridden(param) ? 1 : 0);
    return true;
}

static bool ef_ss_shadow_set_float(void *param, float value) {
    if (!EndfieldSettingOverrideFloat(param, value)) {
        EndfieldRuntimeLog(@"[ZEF] shadow: override float %.0f failed", value);
        return false;
    }
    EndfieldRuntimeLog(@"[ZEF] shadow: override float %.0f (overridden=%d)",
                       value, EndfieldSettingIsOverridden(param) ? 1 : 0);
    return true;
}

static bool ef_ss_streaming_set_float(void *param, float value) {
    if (!EndfieldSettingOverrideFloat(param, value)) {
        EndfieldRuntimeLog(@"[ZEF] streaming: override float %.0f failed", value);
        return false;
    }
    return true;
}

// The shared runtime driver retries every 2 s; the probes re-read the values afterwards.
static const int64_t ef_ss_probe_ns = 25 * NSEC_PER_SEC;
static const int64_t ef_ss_probe_late_ns = 180 * NSEC_PER_SEC;

static bool ef_ss_started = false;
static bool ef_ss_done = false;
static double ef_ss_scale = 1.0;

/// One ring of the streaming ladder. `value = base * m^(1/root)` - ring 1 scales linearly, the
/// outer rings by the k-th root (they are barely visible; scaling them linearly only burns
/// memory).
typedef struct {
    const char *field;
    int base;
    double root;
} ef_ss_ring;

static const ef_ss_ring ef_ss_rings[] = {
    // Bases are the values the game actually resolves at 1x (not the code defaults):
    // gfx/assets/tools/lldb_stream_values.py, 2026-12-05, all paramSource=FromClosest.
    // chunk 128, default 96, hlod0 256, hlod1 1024, hlod2 2048, collider 128.
    { "chunkLoadRadius",                128,  1.0 },
    { "defaultLayerLoadRadius",          96,  1.0 },
    { "hlod0LayerLoadRadius",           256,  2.0 },
    { "hlod1LayerLoadRadius",          1024,  3.0 },
    { "hlod2LayerLoadRadius",          2048,  4.0 },
    // The low-memory trio ships lower (128/512/1280); give it the same ladder as the normal
    // set so the rings stay ordered whichever set the scene binds.
    { "hlod0LayerLoadRadiusLowMemory",  256,  2.0 },
    { "hlod1LayerLoadRadiusLowMemory", 1024,  3.0 },
    { "hlod2LayerLoadRadiusLowMemory", 2048,  4.0 },
    { "colliderLayerLoadRadius",        128,  1.0 },
    // Companions of the real-mesh ring: tiny props and lighting data sit at the same 96 m in the
    // shipped ladder, so they follow it. User asked for the square root, not linear.
    { "tinyLayerLoadRadius",             96,  2.0 },
    { "lightingLayerLoadRadius",         96,  2.0 },
};

static int ef_ss_ring_count(void) {
    return (int)(sizeof(ef_ss_rings) / sizeof(ef_ss_rings[0]));
}

static int ef_ss_round(double value) {
    return (int)lround(value);
}

static int ef_ss_ring_value(const ef_ss_ring *ring, double scale) {
    return ef_ss_round((double)ring->base * pow(scale, 1.0 / ring->root));
}

// ---------------------------------------------------------------------------
// The parameters we own: identity + value, so the refresh thunk can recognise an object
// without parsing strings.
// ---------------------------------------------------------------------------

/// Resolve the live HGSettingParameters object through the shared runtime helper.
static void *ef_ss_shadow_params(void) {
    return EndfieldSettingParameters();
}

/// Publish preset A through the native override path. A rejected value is logged and simply
/// leaves that parameter unchanged; there is no Force fallback.
static int ef_ss_apply_shadow(void) {
    void *params = ef_ss_shadow_params();
    if (params == NULL) { return 0; }
    void *klass = *(void *volatile *)params;

    int applied = 0;
    NSMutableString *summary = [NSMutableString string];

    int splitOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_split_count);
    int tileOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_tile_resolution);
    int maxOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_max_distance);
    int fadeOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_fade_inner);

    if (splitOffset >= 0) {
        void *param = *(void **)((char *)params + splitOffset);
        int old = -1;
        if (param != NULL && EndfieldSettingReadInt(param, &old)
            && ef_ss_shadow_set_int(param, ef_ss_shadow_split_count_value)) {
            applied += 1;
            [summary appendFormat:@"split %d->%d  ", old, ef_ss_shadow_split_count_value];
        }
    }
    if (tileOffset >= 0) {
        void *param = *(void **)((char *)params + tileOffset);
        int old = -1;
        if (param != NULL && EndfieldSettingReadInt(param, &old)
            && ef_ss_shadow_set_int(param, ef_ss_shadow_tile_resolution_value)) {
            applied += 1;
            [summary appendFormat:@"tile %d->%d  ", old, ef_ss_shadow_tile_resolution_value];
        }
    }
    if (maxOffset >= 0) {
        void *param = *(void **)((char *)params + maxOffset);
        float old = -1.0f;
        if (param != NULL && EndfieldSettingReadFloat(param, &old)
            && ef_ss_shadow_set_float(param, ef_ss_shadow_max_distance_value)) {
            applied += 1;
            [summary appendFormat:@"max %.0f->%.0f  ",
             old, ef_ss_shadow_max_distance_value];
        }
    }
    if (fadeOffset >= 0) {
        void *param = *(void **)((char *)params + fadeOffset);
        float old = -1.0f;
        if (param != NULL && EndfieldSettingReadFloat(param, &old)
            && ef_ss_shadow_set_float(param, ef_ss_shadow_fade_inner_value)) {
            applied += 1;
            [summary appendFormat:@"fade %.0f->%.0f  ",
             old, ef_ss_shadow_fade_inner_value];
        }
    }

    EndfieldRuntimeLog(@"[ZEF] shadow: preset A applied %d/4 parameters: %@",
                       applied, summary);
    return applied;
}

/// Publish the scaled values only through the native override path. The module reports success
/// only when every ring and all four shadow parameters accepted their values; a partial run is
/// retried by the shared driver.
static bool ef_ss_apply(void) {
    void *klass = EndfieldRuntimeClass("", ef_ss_params_class);
    if (klass == NULL) { return false; }

    void *slot = EndfieldRuntimeStaticFieldAddress(klass, ef_ss_params_static);
    if (slot == NULL) { return false; }
    void *params = *(void *volatile *)slot;
    if (params == NULL) { return false; }

    // Shadow preset A is independent of the streaming rings; publish it first. Both use the
    // same native override entry, never a RefreshInternal hook.
    int shadowApplied = ef_ss_apply_shadow();

    int chunkOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_field_chunk);
    int defaultOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_field_default);
    if (chunkOffset < 0 || defaultOffset < 0) { return false; }
    if (*(void **)((char *)params + chunkOffset) == NULL) { return false; }
    if (*(void **)((char *)params + defaultOffset) == NULL) { return false; }

    int applied = 0;
    int wanted = ef_ss_ring_count();
    NSMutableString *summary = [NSMutableString string];
    for (int i = 0; i < wanted; i++) {
        const ef_ss_ring *ring = &ef_ss_rings[i];
        int offset = EndfieldRuntimeFieldOffset(klass, ring->field);
        if (offset < 0) { continue; }
        void *param = *(void **)((char *)params + offset);
        if (param == NULL) { continue; }

        int value = ef_ss_ring_value(ring, ef_ss_scale);
        float old = -1.0f;
        if (!EndfieldSettingReadFloat(param, &old)) { continue; }
        if (!ef_ss_streaming_set_float(param, (float)value)) { continue; }

        applied += 1;
        [summary appendFormat:@"%s %.0f->%d  ", ring->field, old, value];
    }

    EndfieldRuntimeLog(@"[ZEF] streaming: x%.2f applied %d/%d parameters (native override), shadow %d/4: %@",
                       ef_ss_scale, applied, wanted, shadowApplied, summary);
    return applied == wanted && shadowApplied == 4;
}

// ---------------------------------------------------------------------------
// Scheduling.
// ---------------------------------------------------------------------------

/// Read-only check: are the values still ours?
static void ef_ss_probe_at(int64_t delay, bool late) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), ^{
        void *klass = EndfieldRuntimeClass("", ef_ss_params_class);
        void *slot = klass != NULL
            ? EndfieldRuntimeStaticFieldAddress(klass, ef_ss_params_static) : NULL;
        void *params = slot != NULL ? *(void *volatile *)slot : NULL;
        if (params == NULL) {
            EndfieldRuntimeLog(@"[ZEF] streaming: probe%s: s_parameters gone",
                               late ? " (late)" : "");
            return;
        }
        int chunkOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_field_chunk);
        int defaultOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_field_default);
        int hlod2Offset = EndfieldRuntimeFieldOffset(klass, "hlod2LayerLoadRadius");
        float chunk = -1.0f;
        float def = -1.0f;
        float hlod2 = -1.0f;
        bool ok = chunkOffset >= 0 && defaultOffset >= 0
            && EndfieldSettingReadFloat(*(void **)((char *)params + chunkOffset), &chunk)
            && EndfieldSettingReadFloat(*(void **)((char *)params + defaultOffset), &def)
            && (hlod2Offset < 0
                || EndfieldSettingReadFloat(*(void **)((char *)params + hlod2Offset), &hlod2));
        int wantChunk = ef_ss_round(128.0 * ef_ss_scale);
        int wantDefault = ef_ss_round(96.0 * ef_ss_scale);
        bool held = ok && ef_ss_round(chunk) == wantChunk && ef_ss_round(def) == wantDefault;
        EndfieldRuntimeLog(@"[ZEF] streaming: probe%s: chunk=%.0f default=%.0f hlod2=%.0f (%@)",
                           late ? " (late)" : "", chunk, def, hlod2,
                           held ? @"held" : @"DRIFTED");
    });
}

/// Read back the four shadow values without changing them.
static void ef_ss_probe_shadow_at(int64_t delay, bool late) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay), dispatch_get_main_queue(), ^{
        void *params = ef_ss_shadow_params();
        if (params == NULL) {
            EndfieldRuntimeLog(@"[ZEF] shadow: probe%s: settingParameters gone",
                               late ? " (late)" : "");
            return;
        }
        void *klass = *(void *volatile *)params;
        int splitOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_split_count);
        int tileOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_tile_resolution);
        int maxOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_max_distance);
        int fadeOffset = EndfieldRuntimeFieldOffset(klass, ef_ss_shadow_fade_inner);
        int split = -1;
        int tile = -1;
        float maxDistance = -1.0f;
        float fade = -1.0f;
        bool ok = splitOffset >= 0 && tileOffset >= 0 && maxOffset >= 0 && fadeOffset >= 0
            && EndfieldSettingReadInt(*(void **)((char *)params + splitOffset), &split)
            && EndfieldSettingReadInt(*(void **)((char *)params + tileOffset), &tile)
            && EndfieldSettingReadFloat(*(void **)((char *)params + maxOffset), &maxDistance)
            && EndfieldSettingReadFloat(*(void **)((char *)params + fadeOffset), &fade);
        bool held = ok
            && split == ef_ss_shadow_split_count_value
            && tile == ef_ss_shadow_tile_resolution_value
            && fabsf(maxDistance - ef_ss_shadow_max_distance_value) < 0.01f
            && fabsf(fade - ef_ss_shadow_fade_inner_value) < 0.01f;
        EndfieldRuntimeLog(@"[ZEF] shadow: probe%s: split=%d tile=%d max=%.1f fade=%.1f (%@)",
                           late ? " (late)" : "", split, tile, maxDistance, fade,
                           held ? @"held" : @"DRIFTED");
    });
}

static EndfieldRetryResult ef_ss_step(void) {
    if (ef_ss_done) { return EndfieldRetryDone; }
    if (ef_ss_apply()) {
        ef_ss_done = true;
        EndfieldRuntimeNote("streaming", true);
        ef_ss_probe_at(ef_ss_probe_ns, false);
        ef_ss_probe_at(ef_ss_probe_late_ns, true);
        ef_ss_probe_shadow_at(ef_ss_probe_ns, false);
        ef_ss_probe_shadow_at(ef_ss_probe_late_ns, true);
        return EndfieldRetryDone;
    }
    return EndfieldRetryAgain;
}

static void ef_ss_give_up(void) {
    void *klass = EndfieldRuntimeClass("", ef_ss_params_class);
    void *slot = klass != NULL
        ? EndfieldRuntimeStaticFieldAddress(klass, ef_ss_params_static) : NULL;
    EndfieldRuntimeLog(@"[ZEF] streaming: %s never resolved "
                       @"(class %p, s_parameters %p), not applied",
                       ef_ss_params_class, klass, slot);
    EndfieldRuntimeNote("streaming", false);
}

void EndfieldStreamingFixStart(void) {
    if (ef_ss_started || !EndfieldRuntimeIsGame()) { return; }
    ef_ss_started = true;

    // Read PlaySettings on the caller's (main) thread.
    double scale = PlaySettings.shared.endfieldStreamingScale;
    if (!(scale > 1.0)) {
        return;     // 1.0 (or unset) means "leave the game alone"
    }
    // The formula is only meaningful inside the range the setting's UI exposes. Clamp rather
    // than trust the plist: a typo like 10 would ask for a 2.5 km streaming ring.
    if (scale > 3.0) { scale = 3.0; }
    ef_ss_scale = scale;

    EndfieldRuntimeLog(@"[ZEF] streaming: start with x%.2f (native override only)",
                       ef_ss_scale);
    EndfieldRuntimeRetryInstall(@"streaming", 60, ^EndfieldRetryResult {
        return ef_ss_step();
    }, ^{
        ef_ss_give_up();
    });
}
