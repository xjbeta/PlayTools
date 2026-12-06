//
//  EndfieldRuntime.m
//  PlayTools
//
//  See EndfieldRuntime.h. Two deliberate choices keep this build-agnostic:
//    * the il2cpp API is resolved with dlsym, not with file offsets. Every il2cpp entry point
//      is exported by UnityFramework (241 of them in 1.5.3); only their addresses move
//      between builds, the names do not.
//    * writes go through mach_vm_write / VM_PROT_COPY and are read back, so a failed patch is
//      reported instead of silently half-applied.
//

#import "EndfieldRuntime.h"

#import <dlfcn.h>
#import <libkern/OSCacheControl.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <mach/mach.h>
#include <mach/vm_region.h>
#include <setjmp.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

// The iOS SDK ships <mach/mach_vm.h> as an "unsupported" stub, but both symbols exist in
// libsystem_kernel, so declare them here (EndfieldGamepadMap.m does the same).
extern kern_return_t mach_vm_write(vm_map_t target_task, mach_vm_address_t address,
                                   vm_offset_t data, mach_msg_type_number_t dataCnt);
extern kern_return_t mach_vm_protect(vm_map_t target_task, mach_vm_address_t address,
                                     mach_vm_size_t size, boolean_t set_maximum,
                                     vm_prot_t new_protection);
extern kern_return_t mach_vm_region(vm_map_t target_task, mach_vm_address_t *address,
                                    mach_vm_size_t *size, vm_region_flavor_t flavor,
                                    vm_region_info_t info, mach_msg_type_number_t *infoCnt,
                                    mach_port_t *object_name);
#ifndef VM_PROT_COPY
#define VM_PROT_COPY 0x10           // only defined in macOS' vm_prot.h
#endif

// The Endfield builds we know. Matching the bundle id is what keeps the fixes off every other
// app PlayTools is injected into. CN and international ship the same managed game code, so a
// single name-based implementation covers both.
static bool ef_rt_is_endfield_bundle(NSString *bundle) {
    return [bundle isEqualToString:@"com.hypergryph.endfield"]
        || [bundle isEqualToString:@"com.gryphline.endfield.ios"];
}

bool EndfieldRuntimeIsGame(void) {
    return ef_rt_is_endfield_bundle([NSBundle mainBundle].bundleIdentifier ?: @"");
}

// ---------------------------------------------------------------------------
// Install-status registry, so a failed patch is visible instead of only a log line buried among
// the rest.
// ---------------------------------------------------------------------------

#define EF_RT_MAX_NOTES 8
static struct { const char *name; int ok; } ef_rt_notes[EF_RT_MAX_NOTES];
static int ef_rt_note_count = 0;

void EndfieldRuntimeNote(const char *component, bool ok) {
    if (component == NULL || ef_rt_note_count >= EF_RT_MAX_NOTES) { return; }
    ef_rt_notes[ef_rt_note_count].name = component;
    ef_rt_notes[ef_rt_note_count].ok = ok ? 1 : 0;
    ef_rt_note_count += 1;
}

void EndfieldRuntimeLogStatus(void) {
    NSMutableString *line = [NSMutableString stringWithString:@"[ZEF] status:"];
    if (ef_rt_note_count == 0) {
        [line appendString:@" (nothing recorded)"];
    }
    for (int i = 0; i < ef_rt_note_count; i++) {
        [line appendFormat:@" %s=%@", ef_rt_notes[i].name, ef_rt_notes[i].ok ? @"OK" : @"FAILED"];
    }
    EndfieldRuntimeLog(@"%@", line);
}

void EndfieldRuntimeLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], message];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"pt_endfield.log"];
    FILE *file = fopen(path.UTF8String, "a");
    if (file == NULL) { return; }
    fputs(line.UTF8String, file);
    fclose(file);
}

// ---------------------------------------------------------------------------
// Shared install retry driver.
//
// Every fix that waits for il2cpp or a scene reports its progress through one 2 s timer here,
// so the cadence, the attempt budget and the give-up bookkeeping live in a single place.
// ---------------------------------------------------------------------------

@interface EFRetryEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) EndfieldRetryResult (^step)(void);
@property (nonatomic, copy) void (^giveUp)(void);
@property (nonatomic, assign) int remaining;
@property (nonatomic, assign) int total;
@end

@implementation EFRetryEntry
@end

static NSMutableArray<EFRetryEntry *> *ef_rt_retry_queue = nil;
static dispatch_source_t ef_rt_retry_timer = nil;
static const int64_t ef_rt_retry_interval_ns = 2 * NSEC_PER_SEC;

static void ef_rt_retry_tick(void) {
    if (!EndfieldRuntimeIsGame()) {
        [ef_rt_retry_queue removeAllObjects];
        return;
    }
    // Snapshot: a step may queue more work while we iterate.
    for (EFRetryEntry *entry in [ef_rt_retry_queue copy]) {
        if (![ef_rt_retry_queue containsObject:entry]) { continue; }
        EndfieldRetryResult result = entry.step != nil ? entry.step() : EndfieldRetryAbort;
        if (result == EndfieldRetryDone || result == EndfieldRetryAbort) {
            [ef_rt_retry_queue removeObject:entry];
            continue;
        }
        entry.remaining -= 1;
        if (entry.remaining > 0) { continue; }
        [ef_rt_retry_queue removeObject:entry];
        EndfieldRuntimeLog(@"[ZEF] %@: gave up after %d attempts",
                           entry.name, entry.total);
        if (entry.giveUp != nil) { entry.giveUp(); }
    }
}

static void ef_rt_retry_resume(void) {
    if (ef_rt_retry_timer != nil) { return; }
    ef_rt_retry_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                               dispatch_get_main_queue());
    dispatch_source_set_timer(ef_rt_retry_timer, DISPATCH_TIME_NOW,
                              (uint64_t)ef_rt_retry_interval_ns, 0);
    dispatch_source_set_event_handler(ef_rt_retry_timer, ^{
        ef_rt_retry_tick();
        if (ef_rt_retry_queue.count == 0) {
            dispatch_source_cancel(ef_rt_retry_timer);
            ef_rt_retry_timer = nil;
        }
    });
    dispatch_resume(ef_rt_retry_timer);
}

void EndfieldRuntimeRetryInstall(NSString *name, int maxAttempts,
                                 EndfieldRetryResult (^step)(void),
                                 void (^giveUp)(void)) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            EndfieldRuntimeRetryInstall(name, maxAttempts, step, giveUp);
        });
        return;
    }
    if (maxAttempts <= 0) { maxAttempts = 1; }
    if (ef_rt_retry_queue == nil) { ef_rt_retry_queue = [NSMutableArray array]; }
    EFRetryEntry *entry = [[EFRetryEntry alloc] init];
    entry.name = name.length > 0 ? name : @"install";
    entry.step = step;
    entry.giveUp = giveUp;
    entry.remaining = maxAttempts;
    entry.total = maxAttempts;
    [ef_rt_retry_queue addObject:entry];
    ef_rt_retry_resume();
}

// ---------------------------------------------------------------------------
// il2cpp entry points, resolved by symbol name.
// ---------------------------------------------------------------------------

typedef const void *(*ef_domain_get_fn)(void);
typedef const void **(*ef_domain_get_assemblies_fn)(const void *domain, size_t *size);
typedef const void *(*ef_assembly_get_image_fn)(const void *assembly);
typedef void *(*ef_class_from_name_fn)(const void *image, const char *nameSpace, const char *name);
typedef void *(*ef_class_get_method_from_name_fn)(void *klass, const char *name, int argsCount);
typedef void *(*ef_class_get_field_from_name_fn)(void *klass, const char *name);
typedef size_t (*ef_field_get_offset_fn)(void *field);
typedef void *(*ef_class_get_static_field_data_fn)(void *klass);
typedef size_t (*ef_image_get_class_count_fn)(const void *image);
typedef void *(*ef_image_get_class_fn)(const void *image, size_t index);
typedef const char *(*ef_class_get_name_fn)(void *klass);
typedef void *(*ef_runtime_invoke_fn)(void *method, void *object, void **params, void **exception);
typedef void *(*ef_string_new_fn)(const char *text);
typedef void *(*ef_object_unbox_fn)(void *object);

typedef struct {
    ef_domain_get_fn domain_get;
    ef_domain_get_assemblies_fn domain_get_assemblies;
    ef_assembly_get_image_fn assembly_get_image;
    ef_class_from_name_fn class_from_name;
    ef_class_get_method_from_name_fn class_get_method_from_name;
    ef_class_get_field_from_name_fn class_get_field_from_name;
    ef_field_get_offset_fn field_get_offset;
    ef_class_get_static_field_data_fn class_get_static_field_data;
    ef_image_get_class_count_fn image_get_class_count;
    ef_image_get_class_fn image_get_class;
    ef_class_get_name_fn class_get_name;
    ef_runtime_invoke_fn runtime_invoke;
    ef_string_new_fn string_new;
    ef_object_unbox_fn object_unbox;
    bool ready;
} ef_il2cpp_api;

static ef_il2cpp_api ef_api;

static void *ef_rt_symbol(const char *name) {
    return dlsym(RTLD_DEFAULT, name);
}

static bool ef_rt_load_api(void) {
    if (ef_api.ready) { return true; }
    ef_api.domain_get = (ef_domain_get_fn)ef_rt_symbol("il2cpp_domain_get");
    ef_api.domain_get_assemblies =
        (ef_domain_get_assemblies_fn)ef_rt_symbol("il2cpp_domain_get_assemblies");
    ef_api.assembly_get_image =
        (ef_assembly_get_image_fn)ef_rt_symbol("il2cpp_assembly_get_image");
    ef_api.class_from_name = (ef_class_from_name_fn)ef_rt_symbol("il2cpp_class_from_name");
    ef_api.class_get_method_from_name =
        (ef_class_get_method_from_name_fn)ef_rt_symbol("il2cpp_class_get_method_from_name");
    ef_api.class_get_field_from_name =
        (ef_class_get_field_from_name_fn)ef_rt_symbol("il2cpp_class_get_field_from_name");
    ef_api.field_get_offset =
        (ef_field_get_offset_fn)ef_rt_symbol("il2cpp_field_get_offset");
    ef_api.class_get_static_field_data =
        (ef_class_get_static_field_data_fn)ef_rt_symbol("il2cpp_class_get_static_field_data");
    ef_api.image_get_class_count =
        (ef_image_get_class_count_fn)ef_rt_symbol("il2cpp_image_get_class_count");
    ef_api.image_get_class =
        (ef_image_get_class_fn)ef_rt_symbol("il2cpp_image_get_class");
    ef_api.class_get_name =
        (ef_class_get_name_fn)ef_rt_symbol("il2cpp_class_get_name");
    ef_api.runtime_invoke =
        (ef_runtime_invoke_fn)ef_rt_symbol("il2cpp_runtime_invoke");
    ef_api.string_new =
        (ef_string_new_fn)ef_rt_symbol("il2cpp_string_new");
    ef_api.object_unbox =
        (ef_object_unbox_fn)ef_rt_symbol("il2cpp_object_unbox");
    ef_api.ready = ef_api.domain_get && ef_api.domain_get_assemblies
        && ef_api.assembly_get_image && ef_api.class_from_name
        && ef_api.class_get_method_from_name && ef_api.class_get_field_from_name
        && ef_api.field_get_offset && ef_api.class_get_static_field_data;
    if (!ef_api.ready) {
        EndfieldRuntimeLog(@"[ZEF] runtime: il2cpp API unavailable (not an il2cpp app yet?)");
    }
    return ef_api.ready;
}

// ---------------------------------------------------------------------------
// Readiness gate. il2cpp segfaults if its assembly list is queried before the runtime has
// finished initialising it. We do not probe it with a signal handler (a siglongjmp out of a
// fault can leave il2cpp's internal lock held, deadlocking the game); instead we simply do not
// touch il2cpp until the process has been up long enough for init to have completed, and the
// caller retries until then.
// ---------------------------------------------------------------------------

static int64_t ef_rt_load_ns = 0;

__attribute__((constructor)) static void ef_rt_record_load_time(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    ef_rt_load_ns = (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

/// Seconds since PlayTools was loaded (i.e. since the game process started).
static double ef_rt_uptime_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    int64_t now = (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
    if (ef_rt_load_ns == 0) { ef_rt_load_ns = now; }
    return (double)(now - ef_rt_load_ns) / 1000000000.0;
}

// The engine finishes il2cpp init a few seconds in; stay clear of that window as a first pass.
static const double ef_rt_min_uptime = 6.0;

// ---------------------------------------------------------------------------
// Crash-guarded probe. Before il2cpp has built its assembly list, querying it dereferences
// not-yet-initialised state and segfaults. A SIGSEGV/SIGBUS handler with sigsetjmp turns that
// into "not ready yet" for the caller, instead of taking the game down. The probe flag and the
// jump buffer are thread-local so only the probing thread is affected.
// ---------------------------------------------------------------------------

static __thread sigjmp_buf ef_rt_probe_jmp;
static __thread volatile sig_atomic_t ef_rt_probing = 0;

static void ef_rt_probe_handler(int sig, siginfo_t *info, void *context) {
    if (ef_rt_probing) {
        ef_rt_probing = 0;
        siglongjmp(ef_rt_probe_jmp, 1);
    }
    // Not our probe: this is a real crash. Restore the default action and re-raise.
    signal(sig, SIG_DFL);
    raise(sig);
}

void *EndfieldRuntimeClass(const char *nameSpace, const char *name) {
    if (!ef_rt_load_api()) { return NULL; }
    if (ef_rt_uptime_seconds() < ef_rt_min_uptime) { return NULL; }

    struct sigaction action;
    struct sigaction prevSegv;
    struct sigaction prevBus;
    memset(&action, 0, sizeof(action));
    action.sa_flags = SA_SIGINFO;
    action.sa_sigaction = ef_rt_probe_handler;
    sigemptyset(&action.sa_mask);
    sigaction(SIGSEGV, &action, &prevSegv);
    sigaction(SIGBUS, &action, &prevBus);

    void *result = NULL;
    if (sigsetjmp(ef_rt_probe_jmp, 1) == 0) {
        ef_rt_probing = 1;
        const void *domain = ef_api.domain_get();
        if (domain != NULL) {
            size_t count = 0;
            const void **assemblies = ef_api.domain_get_assemblies(domain, &count);
            if (assemblies != NULL) {
                // A "" namespace is not accepted by every il2cpp build; global types go
                // through the image scan below instead of a class_from_name call.
                bool viaName = nameSpace != NULL && nameSpace[0] != '\0';
                for (size_t i = 0; viaName && i < count; i++) {
                    const void *image = ef_api.assembly_get_image(assemblies[i]);
                    if (image == NULL) { continue; }
                    void *klass = ef_api.class_from_name(image, nameSpace, name);
                    if (klass != NULL) { result = klass; break; }
                }

                // Types in the global namespace do not answer a "" class_from_name lookup on
                // every build, and passing NULL there faults inside il2cpp. Enumerate the image
                // instead and match on the class name.
                if (result == NULL && ef_api.image_get_class_count != NULL
                    && ef_api.image_get_class != NULL && ef_api.class_get_name != NULL) {
                    for (size_t i = 0; i < count && result == NULL; i++) {
                        const void *image = ef_api.assembly_get_image(assemblies[i]);
                        if (image == NULL) { continue; }
                        size_t classes = ef_api.image_get_class_count(image);
                        for (size_t c = 0; c < classes; c++) {
                            void *klass = ef_api.image_get_class(image, c);
                            const char *className = klass != NULL ? ef_api.class_get_name(klass) : NULL;
                            if (className != NULL && strcmp(className, name) == 0) {
                                result = klass;
                                break;
                            }
                        }
                    }
                }
            }
        }
        ef_rt_probing = 0;
    } else {
        EndfieldRuntimeLog(@"[ZEF] runtime: il2cpp not ready yet (probe recovered)");
    }

    sigaction(SIGSEGV, &prevSegv, NULL);
    sigaction(SIGBUS, &prevBus, NULL);
    return result;
}

void *EndfieldRuntimeMethod(void *klass, const char *name, int argc) {
    if (klass == NULL || !ef_rt_load_api()) { return NULL; }
    return ef_api.class_get_method_from_name(klass, name, argc);
}

// Il2CppMethodPointer sits at the head of MethodInfo in every il2cpp layout we target.
void *EndfieldRuntimeMethodPointer(void *method) {
    if (method == NULL) { return NULL; }
    return *(void *volatile *)method;
}

void *EndfieldRuntimeStaticFieldAddress(void *klass, const char *name) {
    if (klass == NULL || !ef_rt_load_api()) { return NULL; }
    void *field = ef_api.class_get_field_from_name(klass, name);
    if (field == NULL) { return NULL; }
    void *data = ef_api.class_get_static_field_data(klass);
    if (data == NULL) { return NULL; }
    return (char *)data + ef_api.field_get_offset(field);
}

int EndfieldRuntimeFieldOffset(void *klass, const char *name) {
    if (klass == NULL || !ef_rt_load_api()) { return -1; }
    void *field = ef_api.class_get_field_from_name(klass, name);
    if (field == NULL) { return -1; }
    return (int)ef_api.field_get_offset(field);
}

void *EndfieldRuntimeImageBase(void) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name != NULL && strstr(name, "UnityFramework") != NULL) {
            return (void *)_dyld_get_image_header(i);
        }
    }
    return NULL;
}

bool EndfieldRuntimeImageIsUnityFramework(const void *header) {
    if (header == NULL) { return false; }
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        if (_dyld_get_image_header(i) == header) {
            const char *name = _dyld_get_image_name(i);
            return name != NULL && strstr(name, "UnityFramework") != NULL;
        }
    }
    return false;
}

void *EndfieldRuntimeStaticFieldData(void *klass) {
    if (klass == NULL || !ef_rt_load_api()) { return NULL; }
    return ef_api.class_get_static_field_data(klass);
}

void *EndfieldRuntimeScanText(const uint32_t *masks, const uint32_t *values, size_t count) {
    if (masks == NULL || values == NULL || count == 0) { return NULL; }
    void *base = EndfieldRuntimeImageBase();
    if (base == NULL) { return NULL; }
    const struct mach_header_64 *header = (const struct mach_header_64 *)base;
    if (header->magic != MH_MAGIC_64) { return NULL; }
    const unsigned char *cursor = (const unsigned char *)base + sizeof(struct mach_header_64);
    const unsigned char *limit = cursor + header->sizeofcmds;

    for (uint32_t i = 0; i < header->ncmds; i++) {
        if (cursor + sizeof(struct load_command) > limit) { break; }
        const struct load_command *command = (const struct load_command *)cursor;
        if (command->cmdsize < sizeof(struct load_command) || cursor + command->cmdsize > limit) {
            break;
        }
        if (command->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *segment = (const struct segment_command_64 *)command;
            if (strncmp(segment->segname, "__TEXT", sizeof(segment->segname)) == 0) {
                const struct section_64 *sections =
                    (const struct section_64 *)(cursor + sizeof(struct segment_command_64));
                for (uint32_t s = 0; s < segment->nsects; s++) {
                    if (strncmp(sections[s].sectname, "__text", sizeof(sections[s].sectname)) != 0) {
                        continue;
                    }
                    uint32_t *words = (uint32_t *)((uintptr_t)base + sections[s].addr);
                    size_t countWords = sections[s].size / 4;
                    for (size_t k = 0; k + count <= countWords; k++) {
                        bool matched = true;
                        for (size_t j = 0; j < count; j++) {
                            if ((words[k + j] & masks[j]) != values[j]) { matched = false; break; }
                        }
                        if (matched) { return (void *)&words[k]; }
                    }
                }
            }
        }
        cursor += command->cmdsize;
    }
    return NULL;
}

// ---------------------------------------------------------------------------
// Memory access. Writes must land or report failure - a half-applied patch is exactly what
// this whole approach is meant to avoid.
// ---------------------------------------------------------------------------

bool EndfieldRuntimeReadMemory(void *address, void *out, size_t length) {
    if (address == NULL || out == NULL || length == 0) { return false; }
    memcpy(out, address, length);
    return true;
}

/// Protection the page holding `address` currently has, so a temporary writable mapping can be
/// undone exactly.
static bool ef_rt_page_protection(void *address, vm_prot_t *protection) {
    mach_vm_address_t region = (mach_vm_address_t)address;
    mach_vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t objectName = MACH_PORT_NULL;
    kern_return_t kr = mach_vm_region(mach_task_self(), &region, &regionSize,
                                      VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                      &count, &objectName);
    if (objectName != MACH_PORT_NULL) {
        mach_port_deallocate(mach_task_self(), objectName);
    }
    if (kr != KERN_SUCCESS) { return false; }
    *protection = info.protection;
    return true;
}

bool EndfieldRuntimeWriteMemory(void *address, const void *bytes, size_t length) {
    if (address == NULL || bytes == NULL || length == 0) { return false; }
    kern_return_t kr = mach_vm_write(mach_task_self(), (mach_vm_address_t)address,
                                     (vm_offset_t)bytes, (mach_msg_type_number_t)length);
    if (kr != KERN_SUCCESS || memcmp(address, bytes, length) != 0) {
        // Fall back to making the pages writable. Every page the write touches has to be
        // covered: a 16-byte patch can start in the last bytes of one page, and protecting only
        // the first one leaves the memcpy to fault on the next (measured: KERN_PROTECTION_FAILURE
        // inside _platform_memmove while installing the text tap).
        long pageSize = sysconf(_SC_PAGESIZE);
        uintptr_t first = (uintptr_t)address & ~((uintptr_t)pageSize - 1);
        uintptr_t last = ((uintptr_t)address + length - 1) & ~((uintptr_t)pageSize - 1);
        size_t span = (size_t)(last - first) + (size_t)pageSize;

        // Put back exactly what was there: a hard-coded R|X restore would turn a writable heap
        // page into a non-writable one.
        vm_prot_t original = VM_PROT_READ | VM_PROT_EXECUTE;
        ef_rt_page_protection((void *)first, &original);

        kr = mach_vm_protect(mach_task_self(), (mach_vm_address_t)first,
                             (mach_vm_size_t)span, FALSE,
                             VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
        if (kr != KERN_SUCCESS) { return false; }
        memcpy(address, bytes, length);
        mach_vm_protect(mach_task_self(), (mach_vm_address_t)first,
                        (mach_vm_size_t)span, FALSE, original);
    }
    if (memcmp(address, bytes, length) != 0) { return false; }
    sys_icache_invalidate(address, length);
    return true;
}

void *EndfieldRuntimeHookMethod(void *method, void *replacement) {
    if (method == NULL || replacement == NULL) { return NULL; }
    void *previous = *(void *volatile *)method;
    if (previous == NULL) { return NULL; }
    if (!EndfieldRuntimeWriteMemory(method, &replacement, sizeof(replacement))) {
        return NULL;
    }
    return previous;
}

// ---------------------------------------------------------------------------
// Shared SettingParameter<T> override entry.
//
// Values are published only through the game's native
// `OverrideWithString()` + `MarkFeatureDirty()` path. The override flag is what keeps the
// value across tier changes, scene loads, and saved-table re-feeds; there is no vtable hook
// and no periodic re-write.
// ---------------------------------------------------------------------------

static const char *const ef_setting_field_value = "<paramValue>k__BackingField";

static const char *const ef_setting_pipeline_manager_class = "RenderPipelineManager";
static const char *const ef_setting_pipeline_static = "s_currentPipeline";
static const char *const ef_setting_pipeline_settings_field = "<settingParameters>k__BackingField";

/// Resolve the live `HGSettingParameters` object. The render pipeline is a managed singleton;
/// `settingParameters` is its backing field, so no method invocation is needed.
void *EndfieldSettingParameters(void) {
    void *managerClass = EndfieldRuntimeClass("UnityEngine.Rendering",
                                              ef_setting_pipeline_manager_class);
    if (managerClass == NULL) { return NULL; }
    void *slot = EndfieldRuntimeStaticFieldAddress(managerClass, ef_setting_pipeline_static);
    if (slot == NULL) { return NULL; }
    void *pipeline = *(void *volatile *)slot;
    if (pipeline == NULL) { return NULL; }

    void *pipelineClass = *(void *volatile *)pipeline;
    int settingsOffset =
        EndfieldRuntimeFieldOffset(pipelineClass, ef_setting_pipeline_settings_field);
    if (settingsOffset < 0) {
        void *hgPipelineClass = EndfieldRuntimeClass("HG.Rendering.Runtime", "HGRenderPipeline");
        if (hgPipelineClass != NULL) {
            settingsOffset =
                EndfieldRuntimeFieldOffset(hgPipelineClass, ef_setting_pipeline_settings_field);
        }
    }
    if (settingsOffset < 0) { return NULL; }
    return *(void **)((char *)pipeline + settingsOffset);
}

bool EndfieldSettingReadFloat(void *object, float *out) {
    if (object == NULL || out == NULL) { return false; }
    void *klass = *(void *volatile *)object;
    int offset = EndfieldRuntimeFieldOffset(klass, ef_setting_field_value);
    if (offset < 0) { return false; }
    *out = *(float *)((char *)object + offset);
    return true;
}

bool EndfieldSettingReadInt(void *object, int *out) {
    if (object == NULL || out == NULL) { return false; }
    void *klass = *(void *volatile *)object;
    int offset = EndfieldRuntimeFieldOffset(klass, ef_setting_field_value);
    if (offset < 0) { return false; }
    *out = *(int *)((char *)object + offset);
    return true;
}

static bool ef_setting_invoke_bool(void *object, const char *methodName, int argc,
                                   void **params, bool *out) {
    if (object == NULL || !ef_rt_load_api() || ef_api.runtime_invoke == NULL) {
        return false;
    }
    void *klass = *(void *volatile *)object;
    void *method = EndfieldRuntimeMethod(klass, methodName, argc);
    if (method == NULL) { return false; }

    void *exception = NULL;
    void *result = ef_api.runtime_invoke(method, object, params, &exception);
    if (exception != NULL) {
        EndfieldRuntimeLog(@"[ZEF] settings: %s raised an exception", methodName);
        return false;
    }
    bool value = false;
    if (result == NULL || ef_api.object_unbox == NULL) { return false; }
    value = *(bool *)ef_api.object_unbox(result);
    if (out != NULL) { *out = value; }
    return true;
}

/// Use the game's own `OverrideWithString` path. It sets the parameter's overridden flag and
/// lets the normal refresh pipeline publish the value. The flag is verified before returning:
/// a true result means the game accepted the value and marked the parameter overridden.
static bool ef_setting_override(void *object, const char *text) {
    if (object == NULL || text == NULL || !ef_rt_load_api()
        || ef_api.runtime_invoke == NULL || ef_api.string_new == NULL) {
        return false;
    }
    void *string = ef_api.string_new(text);
    if (string == NULL) { return false; }

    void *params[1] = { string };
    bool accepted = false;
    if (!ef_setting_invoke_bool(object, "OverrideWithString", 1, params, &accepted)) {
        return false;
    }
    if (!accepted) {
        EndfieldRuntimeLog(@"[ZEF] settings: OverrideWithString rejected %s", text);
        return false;
    }

    void *klass = *(void *volatile *)object;
    void *dirty = EndfieldRuntimeMethod(klass, "MarkFeatureDirty", 0);
    if (dirty == NULL) {
        EndfieldRuntimeLog(@"[ZEF] settings: MarkFeatureDirty unavailable after override");
        return false;
    }
    void *exception = NULL;
    ef_api.runtime_invoke(dirty, object, NULL, &exception);
    if (exception != NULL) {
        EndfieldRuntimeLog(@"[ZEF] settings: MarkFeatureDirty raised an exception");
        return false;
    }

    bool overridden = false;
    if (!ef_setting_invoke_bool(object, "get_overrided", 0, NULL, &overridden)
        || !overridden) {
        EndfieldRuntimeLog(@"[ZEF] settings: override flag not set after %s", text);
        return false;
    }
    return true;
}

bool EndfieldSettingOverrideFloat(void *object, float value) {
    char text[32];
    snprintf(text, sizeof(text), "%.9g", value);
    return ef_setting_override(object, text);
}

bool EndfieldSettingOverrideInt(void *object, int value) {
    char text[32];
    snprintf(text, sizeof(text), "%d", value);
    return ef_setting_override(object, text);
}

bool EndfieldSettingIsOverridden(void *object) {
    bool overridden = false;
    if (!ef_setting_invoke_bool(object, "get_overrided", 0, NULL, &overridden)) {
        return false;
    }
    return overridden;
}
