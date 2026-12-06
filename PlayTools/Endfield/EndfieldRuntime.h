//
//  EndfieldRuntime.h
//  PlayTools
//
//  Shared plumbing for the runtime Endfield fixes (resolution + FPS). Everything here is
//  resolved by NAME - bundle id, il2cpp class/method, dlsym symbol - and applied to process
//  memory only. The on-disk UnityFramework binary is never touched.
//
//  Why this exists: the old PlayCover-side patches wrote fixed file offsets into the game's
//  UnityFramework on disk. Those offsets belong to one build (and differ between the CN and
//  international binaries), and a failed write left a corrupted binary behind. Resolving by
//  name and patching in memory makes one implementation work on both builds, and turns any
//  failure into a no-op: the game simply runs unpatched.
//

#pragma once

#import <Foundation/Foundation.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// True when the running app is an Endfield build (CN or international).
bool EndfieldRuntimeIsGame(void);

/// Record a component's install result, for the end-of-startup summary.
void EndfieldRuntimeNote(const char *component, bool ok);

/// Log a one-line summary of every recorded component (installed / failed).
void EndfieldRuntimeLogStatus(void);

/// Result of one attempt driven by EndfieldRuntimeRetryInstall.
typedef NS_ENUM(NSInteger, EndfieldRetryResult) {
    EndfieldRetryDone = 0,      // installed: drop the entry
    EndfieldRetryAgain,         // not ready: try again on the next tick
    EndfieldRetryAbort,         // can never succeed: drop the entry
};

/// Queue `step` on the shared install driver: it runs at once, then every 2 s until it reports
/// Done or Abort, or `maxAttempts` attempts have been made (then a give-up line is logged and
/// `giveUp` runs). This keeps every Endfield fix on one cadence instead of each module running
/// its own dispatch_after loop.
void EndfieldRuntimeRetryInstall(NSString *name, int maxAttempts,
                                 EndfieldRetryResult (^step)(void),
                                 void (^giveUp)(void));

/// Append a timestamped line to <container>/Data/pt_endfield.log.
void EndfieldRuntimeLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// Look up a managed class by namespace + name, scanning every loaded assembly.
/// Returns the Il2CppClass pointer, or NULL.
void *EndfieldRuntimeClass(const char *nameSpace, const char *name);

/// Look up a method on `klass` by name and declared parameter count.
/// Returns the MethodInfo pointer, or NULL.
void *EndfieldRuntimeMethod(void *klass, const char *name, int argc);

/// The native entry point stored at the head of a MethodInfo, or NULL.
void *EndfieldRuntimeMethodPointer(void *method);

/// Address of a static field's storage, or NULL.
void *EndfieldRuntimeStaticFieldAddress(void *klass, const char *name);

/// Instance-field offset (relative to the object pointer) for a field looked up by name,
/// including fields declared on a base class. Returns -1 when the field is unknown.
int EndfieldRuntimeFieldOffset(void *klass, const char *name);

/// Base address of the loaded UnityFramework image, or NULL.
void *EndfieldRuntimeImageBase(void);

/// Static-field storage block for a class (the il2cpp static_fields pointer), or NULL.
void *EndfieldRuntimeStaticFieldData(void *klass);

/// Scan the UnityFramework __text for a masked instruction pattern. Each entry is a 32-bit
/// little-endian word; a word matches when (word & mask) == value (mask 0 matches anything).
/// Returns the address of the first match, or NULL. Used to locate a patch site in a build
/// without hard-coding a file offset.
void *EndfieldRuntimeScanText(const uint32_t *masks, const uint32_t *values, size_t count);

/// True when `header` is the loaded UnityFramework image (used from a dyld add-image callback).
bool EndfieldRuntimeImageIsUnityFramework(const void *header);

/// Copy `length` bytes out of / into process memory. The write path also handles
/// read-only __TEXT pages (mach_vm_write, then VM_PROT_COPY) and verifies the result by
/// reading it back; it returns false when the bytes did not land.
bool EndfieldRuntimeReadMemory(void *address, void *out, size_t length);
bool EndfieldRuntimeWriteMemory(void *address, const void *bytes, size_t length);

/// Replace a managed method's native entry. Returns the previous entry (so the caller can
/// chain to it), or NULL when the write did not stick.
void *EndfieldRuntimeHookMethod(void *method, void *replacement);

/// Publish a `SettingParameter<T>` value through the game's own
/// `OverrideWithString` + `MarkFeatureDirty` path. This sets the overridden flag and lets the
/// normal setting pipeline publish the value; there is no fallback vtable hook or re-write.
/// Returns false when the API is unavailable, rejects the value, or the overridden flag did not
/// stick.
bool EndfieldSettingOverrideFloat(void *object, float value);
bool EndfieldSettingOverrideInt(void *object, int value);

/// Resolve the live `HGSettingParameters` object from the render-pipeline singleton
/// (`RenderPipelineManager.s_currentPipeline.<settingParameters>k__BackingField`).
void *EndfieldSettingParameters(void);

/// Read `get_overrided` through the runtime; false when the accessor is unavailable.
bool EndfieldSettingIsOverridden(void *object);

/// Read `SettingParameter<T>.paramValue` directly. Used by probes and by callers that
/// already have the object.
bool EndfieldSettingReadFloat(void *object, float *out);
bool EndfieldSettingReadInt(void *object, int *out);

#ifdef __cplusplus
}
#endif
