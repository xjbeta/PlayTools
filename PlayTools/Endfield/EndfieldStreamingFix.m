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
//  Why overriding is not enough
//  ----------------------------
//  `HGRenderPipelineSettingHub.OverrideSettingParameter` writes once, and the game re-feeds its
//  saved setting table / re-applies the tier table at scene transitions. Every one of those paths
//  ends in `SettingParameter<T>.Refresh(bool)`, which recomputes the value and writes it back.
//  Polling after the fact was ruled out: it races, and it leaves a window where the game reads
//  the defaults again.
//
//  The hook
//  --------
//  `Refresh(bool)` is non-virtual, but it finishes with a virtual call to `RefreshInternal()`
//  (abstract on the base, Slot 4, overridden per T). The float instantiation is what every
//  streaming radius is. So:
//
//      1. write our scaled values into the real parameter objects (not clones) - consumers that
//         cached the object see them;
//      2. locate the vtable entry of `SettingParameter<float>.RefreshInternal` and point it at
//         our thunk - every later refresh of *any* float parameter lands there, whatever
//         upstream did to trigger it (feed, tier change, reload, reset).
//
//  The thunk chains to the original first (so the game's own bookkeeping stays intact) and then
//  re-applies our number if the refreshed object is one of ours. Matching is by object identity,
//  recorded when the values are installed, so no name parsing is involved.
//
//  The vtable entry is found by scanning the class for the { code pointer, MethodInfo pointer }
//  pair, and the patch is written with EndfieldRuntimeWriteMemory and read back, like every other
//  name-resolved fix here. If the entry cannot be found the module says so and keeps the plain
//  value write - never a half-installed hook.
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
//  Probes at ~25 s and ~180 s read the values back and say whether the hook held.
//

#import "EndfieldStreamingFix.h"
#import "EndfieldRuntime.h"

#import <PlayTools/PlayTools-Swift.h>

#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <mach/mach.h>
#include <mach/vm_region.h>

extern kern_return_t mach_vm_region(vm_map_t target_task, mach_vm_address_t *address,
                                    mach_vm_size_t *size, vm_region_flavor_t flavor,
                                    vm_region_info_t info, mach_msg_type_number_t *infoCnt,
                                    mach_port_t *object_name);

// Everything the module needs from the game, by name.
static const char *const ef_ss_params_class = "StreamingSettingParameters";
static const char *const ef_ss_params_static = "s_parameters";
static const char *const ef_ss_field_chunk = "chunkLoadRadius";
static const char *const ef_ss_field_default = "defaultLayerLoadRadius";

// `SettingParameter<float>` and its base, all resolved by name on the inflated class.
static const char *const ef_ss_field_value = "<paramValue>k__BackingField";
static const char *const ef_ss_field_default_value = "<defaultValue>k__BackingField";
static const char *const ef_ss_refresh_name = "RefreshInternal";

// Same cadence as the other Endfield hooks: 2 s x 60, starting at launch.
static const int ef_ss_max_attempts = 60;
static const int64_t ef_ss_retry_ns = 2 * NSEC_PER_SEC;
static const int64_t ef_ss_probe_ns = 25 * NSEC_PER_SEC;
static const int64_t ef_ss_probe_late_ns = 180 * NSEC_PER_SEC;

// How far past the class header the vtable is searched. il2cpp keeps the table inline at the end
// of Il2CppClass; 64 KB is far past any class this game has and still cheap to walk once.
static const size_t ef_ss_vtable_scan = 0x4000;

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

typedef struct {
    void *object;
    float value;
} ef_ss_target;

static ef_ss_target ef_ss_targets[16];
static int ef_ss_target_count = 0;

static float ef_ss_target_for(void *object) {
    for (int i = 0; i < ef_ss_target_count; i++) {
        if (ef_ss_targets[i].object == object) { return ef_ss_targets[i].value; }
    }
    return NAN;
}

/// `paramValue` of a `SettingParameter<float>`, or false when the field cannot be resolved.
static bool ef_ss_read_float(void *param, float *out) {
    if (param == NULL) { return false; }
    void *klass = *(void *volatile *)param;
    int offset = EndfieldRuntimeFieldOffset(klass, ef_ss_field_value);
    if (offset < 0) { return false; }
    *out = *(float *)((char *)param + offset);
    return true;
}

static bool ef_ss_write_float(void *param, float value) {
    if (param == NULL) { return false; }
    void *klass = *(void *volatile *)param;
    int offset = EndfieldRuntimeFieldOffset(klass, ef_ss_field_value);
    if (offset < 0) { return false; }
    *(float *)((char *)param + offset) = value;
    return true;
}

// ---------------------------------------------------------------------------
// The refresh hook: chain to the original, then put our number back.
// ---------------------------------------------------------------------------

static void (*ef_ss_refresh_original)(void *self) = NULL;
static void ef_ss_refresh_thunk(void *self) {
    if (ef_ss_refresh_original != NULL) {
        ef_ss_refresh_original(self);
    }
    float value = ef_ss_target_for(self);
    if (!isnan(value)) {
        ef_ss_write_float(self, value);
    }
}

/// True when `[address, address + length)` is entirely mapped and readable - the vtable scan
/// walks past the end of the class object, and a stray page boundary must not fault.
static bool ef_ss_readable(void *address, size_t length) {
    mach_vm_address_t cursor = (mach_vm_address_t)address;
    mach_vm_address_t end = cursor + length;
    while (cursor < end) {
        mach_vm_address_t region = cursor;
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t kr = mach_vm_region(mach_task_self(), &region, &size,
                                          VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                          &count, &object);
        if (object != MACH_PORT_NULL) {
            mach_port_deallocate(mach_task_self(), object);
        }
        if (kr != KERN_SUCCESS) { return false; }
        if ((info.protection & VM_PROT_READ) == 0) { return false; }
        if (size == 0) { return false; }
        cursor = region + size;
    }
    return true;
}

/// Point the vtable entry of `SettingParameter<float>.RefreshInternal` at our thunk.
/// Returns the offset it patched, or -1.
static intptr_t ef_ss_install_refresh_hook(void *klass) {
    void *method = EndfieldRuntimeMethod(klass, ef_ss_refresh_name, 0);
    if (method == NULL) { return -1; }
    void *code = EndfieldRuntimeMethodPointer(method);
    if (code == NULL) { return -1; }

    unsigned char *base = (unsigned char *)klass;
    size_t scan = ef_ss_vtable_scan;
    if (!ef_ss_readable(base, scan)) { scan = 0x1000; }
    if (!ef_ss_readable(base, scan)) { return -1; }

    for (size_t offset = 0; offset + 16 <= scan; offset += 8) {
        void *candidateCode = NULL;
        void *candidateMethod = NULL;
        memcpy(&candidateCode, base + offset, sizeof(candidateCode));
        memcpy(&candidateMethod, base + offset + 8, sizeof(candidateMethod));
        if (candidateCode != code || candidateMethod != method) { continue; }

        void *replacement = (void *)&ef_ss_refresh_thunk;
        if (!EndfieldRuntimeWriteMemory(base + offset, &replacement, sizeof(replacement))) {
            return -1;
        }
        ef_ss_refresh_original = (void (*)(void *))code;
        return (intptr_t)offset;
    }
    return -1;
}

// ---------------------------------------------------------------------------
// Installing our values.
// ---------------------------------------------------------------------------

/// Write the scaled value into every ring parameter, remember the objects, and install the
/// refresh hook once.
static bool ef_ss_apply(void) {
    void *klass = EndfieldRuntimeClass("", ef_ss_params_class);
    if (klass == NULL) { return false; }

    void *slot = EndfieldRuntimeStaticFieldAddress(klass, ef_ss_params_static);
    if (slot == NULL) { return false; }
    void *params = *(void *volatile *)slot;
    if (params == NULL) { return false; }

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
        ef_ss_read_float(param, &old);
        if (!ef_ss_write_float(param, (float)value)) { continue; }

        if (ef_ss_target_count < (int)(sizeof(ef_ss_targets) / sizeof(ef_ss_targets[0]))) {
            ef_ss_targets[ef_ss_target_count].object = param;
            ef_ss_targets[ef_ss_target_count].value = (float)value;
            ef_ss_target_count += 1;
        }
        applied += 1;
        [summary appendFormat:@"%s %.0f->%d  ", ring->field, old, value];
    }

    intptr_t hookOffset = -1;
    if (ef_ss_target_count > 0) {
        void *floatClass = *(void *volatile *)ef_ss_targets[0].object;
        hookOffset = ef_ss_install_refresh_hook(floatClass);
    }

    EndfieldRuntimeLog(@"[ZEF] streaming: x%.2f applied %d/%d parameters, refresh hook %@ "
                       @"(slot offset %ld): %@",
                       ef_ss_scale, applied, wanted,
                       hookOffset >= 0 ? @"installed" : @"NOT installed",
                       (long)hookOffset, summary);
    return applied >= 5;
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
            && ef_ss_read_float(*(void **)((char *)params + chunkOffset), &chunk)
            && ef_ss_read_float(*(void **)((char *)params + defaultOffset), &def)
            && (hlod2Offset < 0
                || ef_ss_read_float(*(void **)((char *)params + hlod2Offset), &hlod2));
        int wantChunk = ef_ss_round(128.0 * ef_ss_scale);
        int wantDefault = ef_ss_round(96.0 * ef_ss_scale);
        bool held = ok && ef_ss_round(chunk) == wantChunk && ef_ss_round(def) == wantDefault;
        EndfieldRuntimeLog(@"[ZEF] streaming: probe%s: chunk=%.0f default=%.0f hlod2=%.0f (%@)",
                           late ? " (late)" : "", chunk, def, hlod2,
                           held ? @"held" : @"DRIFTED");
    });
}

static void ef_ss_attempt(int remaining) {
    if (ef_ss_done || !EndfieldRuntimeIsGame()) { return; }

    if (ef_ss_apply()) {
        ef_ss_done = true;
        EndfieldRuntimeNote("streaming", true);
        ef_ss_probe_at(ef_ss_probe_ns, false);
        ef_ss_probe_at(ef_ss_probe_late_ns, true);
        return;
    }

    if (remaining <= 0) {
        void *klass = EndfieldRuntimeClass("", ef_ss_params_class);
        void *slot = klass != NULL
            ? EndfieldRuntimeStaticFieldAddress(klass, ef_ss_params_static) : NULL;
        EndfieldRuntimeLog(@"[ZEF] streaming: %s never resolved "
                           @"(class %p, s_parameters %p), not applied",
                           ef_ss_params_class, klass, slot);
        EndfieldRuntimeNote("streaming", false);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ef_ss_retry_ns),
                   dispatch_get_main_queue(), ^{ ef_ss_attempt(remaining - 1); });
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

    EndfieldRuntimeLog(@"[ZEF] streaming: start with x%.2f (RefreshInternal hook)",
                       ef_ss_scale);
    ef_ss_attempt(ef_ss_max_attempts);
}
