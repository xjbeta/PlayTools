//
//  EndfieldPowerToastFix.m
//  PlayTools
//
//  Silences the factory power toast ("耗电功率已超过发电功率…"), text and frame.
//
//  THE PATH, measured with an lldb backtrace taken at the hook below:
//
//      CommonCallLuaModules.Call(object[], Type[])       <- C# -> Lua bridge
//        lua_pcall / luaV_execute
//          Luaobjectstring_voidCall(...)                 <- xLua string-argument glue
//            Beyond.UI.UIText.SetAndResolveTextStyle(string)   <- the text enters C#
//
//  Lua owns the toast; C# only ever sees the string, in this one method. So that entry is
//  patched: when the text is the power warning the original is not called, and the toast
//  instance is retired on the spot. Measured chain at that moment:
//
//      SpecialToastText -> SpecialToastImage -> SpecialToastLayout -> SpecialToast -> Main
//        -> CommonHudToastPanel
//
//  `Main` is the instance root and owns the frame, so retiring it takes the whole toast; the
//  named `SpecialToast` node three levels below is not enough on its own (an empty frame stays).
//
//  Everything reuses the existing runtime helpers - Class / Method / MethodPointer for lookup,
//  ReadMemory / WriteMemory for the patch, Log for the trace. No __TEXT patch on disk, no Lua
//  state, no save data. Matching is UTF-16 against the raw string, because at this point the
//  text still holds `<@toast.key>基础发电</>` placeholders instead of the colour tags.
//
//  Only this one entry is hooked. Text reaches TMP through several setters and all of them are
//  hotter than this one, so a second net there would widen the footprint without buying
//  anything; the toast was measured on this path, and the object-tree check below keeps a
//  label that merely mentions 发电功率 from being treated as the toast.
//

#import "EndfieldPowerToastFix.h"
#import "EndfieldRuntime.h"

#import <Foundation/Foundation.h>
#include <libkern/OSCacheControl.h>
#include <stdbool.h>
#include <sys/mman.h>

static const int ef_pt_max_attempts = 60;          // class lookup retries, 2 s apart
static const int64_t ef_pt_retry_ns = 2 * NSEC_PER_SEC;

static bool ef_pt_ready = false;
static int ef_pt_calls = 0;

static void *ef_pt_orig_uitext_style = NULL;

/// Il2CppString: length at +0x10, UTF-16 characters at +0x14.
static int32_t ef_pt_len(void *string) {
    return string != NULL ? *(int32_t *)((char *)string + 0x10) : 0;
}

static const uint16_t *ef_pt_chars(void *string) {
    return (const uint16_t *)((char *)string + 0x14);
}

static bool ef_pt_has(const uint16_t *hay, int32_t hlen, const uint16_t *needle, size_t nlen) {
    if (hay == NULL || hlen < (int32_t)nlen) { return false; }
    for (int32_t i = 0; i + (int32_t)nlen <= hlen; i++) {
        size_t j = 0;
        while (j < nlen && hay[i + j] == needle[j]) { j++; }
        if (j == nlen) { return true; }
    }
    return false;
}

/// The power warning, or NULL. Only the plain words are matched - see the note at the top.
static const char *ef_pt_hit(void *string) {
    int32_t len = ef_pt_len(string);
    if (len <= 3 || len > 2048) { return NULL; }
    const uint16_t *chars = ef_pt_chars(string);
    static const uint16_t consume[]  = {0x8017, 0x7535, 0x529F, 0x7387};  // 耗电功率
    static const uint16_t generate[] = {0x53D1, 0x7535, 0x529F, 0x7387};  // 发电功率
    static const uint16_t facPower[] = {'F', 'A', 'C', '_', 'P', 'O', 'W', 'E', 'R'};
    if (ef_pt_has(chars, len, consume, 4))  { return "耗电功率"; }
    if (ef_pt_has(chars, len, generate, 4)) { return "发电功率"; }
    if (ef_pt_has(chars, len, facPower, 8)) { return "FAC_POWER"; }
    return NULL;
}


#pragma mark - Entry patch

/// The one primitive these fixes need and the runtime does not have: patching a method's code
/// entry. Swapping the MethodInfo's methodPointer catches only calls that go through that
/// MethodInfo - reflection, delegates, the Lua bridge - while compiled C# calls jump straight
/// to the address, which is why the first attempt logged zero calls.
///
/// 16 bytes become `ldr x16, #8 ; br x16 ; <replacement>`, and the trampoline runs the four
/// instructions that were displaced before continuing at target+16. A prologue that is
/// PC-relative cannot be relocated, so nothing is written in that case (fail-closed).
static bool ef_pt_is_pcrel(uint32_t word) {
    if ((word & 0x9F000000u) == 0x90000000u) { return true; }  // adrp
    if ((word & 0x9F000000u) == 0x10000000u) { return true; }  // adr
    if ((word & 0xFC000000u) == 0x14000000u) { return true; }  // b
    if ((word & 0xFC000000u) == 0x94000000u) { return true; }  // bl
    if ((word & 0x3B000000u) == 0x18000000u) { return true; }  // ldr (literal)
    if ((word & 0x7E000000u) == 0x34000000u) { return true; }  // cbz / cbnz
    if ((word & 0x7E000000u) == 0x36000000u) { return true; }  // tbz / tbnz
    return false;
}

static void *ef_pt_patch(void *target, void *replacement) {
    if (target == NULL || replacement == NULL) { return NULL; }

    uint32_t prologue[4];
    if (!EndfieldRuntimeReadMemory(target, prologue, sizeof(prologue))) { return NULL; }
    for (int i = 0; i < 4; i++) {
        if (ef_pt_is_pcrel(prologue[i])) {
            EndfieldRuntimeLog(@"[ZEF] hook: %p starts with a PC-relative instruction, "
                                "not patched", target);
            return NULL;
        }
    }

    // Fill the trampoline while its page is writable, then flip it to executable. Writing
    // straight into a MAP_JIT page faults until the thread lifts its write protection.
    size_t pageSize = (size_t)sysconf(_SC_PAGESIZE);
    uint8_t *trampoline = mmap(NULL, pageSize, PROT_READ | PROT_WRITE,
                               MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (trampoline == MAP_FAILED) { return NULL; }

    const uint32_t loadJump = 0x58000050u;   // ldr x16, #8
    const uint32_t branch = 0xD61F0200u;     // br  x16
    memcpy(trampoline, prologue, 16);
    memcpy(trampoline + 16, &loadJump, 4);
    memcpy(trampoline + 20, &branch, 4);
    uint64_t resume = (uint64_t)target + 16;
    memcpy(trampoline + 24, &resume, 8);

    if (mprotect(trampoline, pageSize, PROT_READ | PROT_EXEC) != 0) {
        munmap(trampoline, pageSize);
        return NULL;
    }
    sys_icache_invalidate(trampoline, 32);

    uint8_t code[16];
    memcpy(code, &loadJump, 4);
    memcpy(code + 4, &branch, 4);
    uint64_t destination = (uint64_t)replacement;
    memcpy(code + 8, &destination, 8);
    if (!EndfieldRuntimeWriteMemory(target, code, sizeof(code))) {
        munmap(trampoline, pageSize);
        return NULL;
    }
    sys_icache_invalidate(target, sizeof(code));
    return trampoline;
}

#pragma mark - Unity entry points

// il2cpp instance methods are plain C functions taking the object first, so the resolved
// entries are called directly and value returns come back in w0.
typedef void *(*ef_pt_object_fn)(void *self);
typedef void *(*ef_pt_parent_fn)(void *self);
typedef void (*ef_pt_setactive_fn)(void *self, bool value);
typedef void (*ef_pt_text_fn)(void *self, void *value);

static void *ef_pt_entry(const char *ns, const char *klassName, const char *name, int argc) {
    void *klass = EndfieldRuntimeClass(ns, klassName);
    if (klass == NULL) { return NULL; }
    void *method = EndfieldRuntimeMethod(klass, name, argc);
    return method != NULL ? EndfieldRuntimeMethodPointer(method) : NULL;
}

/// Exact UTF-16 comparison against a node's name, so the toast is identified by the tree it
/// sits in rather than by depth alone.
static bool ef_pt_name_is(void *gameObject, const uint16_t *want, int32_t wantLen) {
    ef_pt_object_fn get_name = (ef_pt_object_fn)ef_pt_entry("UnityEngine", "Object",
                                                             "get_name", 0);
    if (get_name == NULL || gameObject == NULL) { return false; }
    void *name = get_name(gameObject);
    if (name == NULL || ef_pt_len(name) != wantLen) { return false; }
    return memcmp(ef_pt_chars(name), want, (size_t)wantLen * 2) == 0;
}

/// Retire the toast the text belongs to, and only that: four levels up must be `Main` under
/// `CommonHudToastPanel`. A text elsewhere that merely mentions 发电功率 must not lose its
/// panel - deactivating a live UI node leaves its screen state stuck, so no exit key works.
/// Returns true when the text belongs to the toast (the caller then suppresses the text).
static bool ef_pt_hide(void *component) {
    ef_pt_object_fn getTransform = (ef_pt_object_fn)ef_pt_entry("UnityEngine", "Component",
                                                                "get_transform", 0);
    ef_pt_parent_fn getParent = (ef_pt_parent_fn)ef_pt_entry("UnityEngine", "Transform",
                                                             "get_parent", 0);
    ef_pt_object_fn getGameObject = (ef_pt_object_fn)ef_pt_entry("UnityEngine", "Component",
                                                                 "get_gameObject", 0);
    ef_pt_setactive_fn setActive = (ef_pt_setactive_fn)ef_pt_entry("UnityEngine", "GameObject",
                                                                   "SetActive", 1);
    if (getTransform == NULL || getParent == NULL || getGameObject == NULL || setActive == NULL) {
        return false;
    }

    void *nodes[6] = { NULL };
    void *transform = getTransform(component);
    for (int depth = 0; depth < 6 && transform != NULL; depth++) {
        nodes[depth] = getGameObject(transform);
        transform = getParent(transform);
    }

    static const uint16_t kMain[] = {'M','a','i','n'};
    static const uint16_t kPanel[] = {'C','o','m','m','o','n','H','u','d','T','o','a','s','t',
                                      'P','a','n','e','l'};
    if (!ef_pt_name_is(nodes[4], kMain, 4)
        || !ef_pt_name_is(nodes[5], kPanel, (int32_t)(sizeof(kPanel) / sizeof(kPanel[0])))) {
        return false;
    }

    setActive(nodes[4], false);
    EndfieldRuntimeLog(@"[ZEF] text tap: toast Main -> inactive (%p)", nodes[4]);
    return true;
}

#pragma mark - Hooks

static void ef_pt_note(const char *where, void *self, void *value) {
    ef_pt_calls += 1;
    if (ef_pt_hit(value) == NULL && ef_pt_calls > 3) { return; }
    EndfieldRuntimeLog(@"[ZEF] text tap: call %d via %s (%p) len=%d",
                       ef_pt_calls, where, self, (int)ef_pt_len(value));
}

static void ef_pt_uitext_style(void *self, void *value) {
    ef_pt_note("UIText.SetAndResolveTextStyle", self, value);
    if (ef_pt_hit(value) != NULL && ef_pt_hide(self)) { return; }
    ((ef_pt_text_fn)ef_pt_orig_uitext_style)(self, value);
}

static void *ef_pt_hook(void *klass, const char *name, int argc, void *replacement) {
    void *method = EndfieldRuntimeMethod(klass, name, argc);
    if (method == NULL) { return NULL; }
    void *entry = EndfieldRuntimeMethodPointer(method);
    return entry != NULL ? ef_pt_patch(entry, replacement) : NULL;
}

static void ef_pt_install(void) {
    if (ef_pt_ready) { return; }

    // UIText.set_text is a virtual-invoke thunk that reshuffles the argument registers, so it
    // is deliberately not hooked: a two-argument replacement would hand the game garbage.
    void *uiText = EndfieldRuntimeClass("Beyond.UI", "UIText");
    if (uiText != NULL && ef_pt_orig_uitext_style == NULL) {
        ef_pt_orig_uitext_style = ef_pt_hook(uiText, "SetAndResolveTextStyle", 1,
                                             (void *)ef_pt_uitext_style);
    }

    if (ef_pt_orig_uitext_style == NULL) { return; }
    ef_pt_ready = true;
    EndfieldRuntimeNote("text tap", true);
    EndfieldRuntimeLog(@"[ZEF] text tap: installed (UIText style=yes)");
}

#pragma mark - Install

static void ef_pt_attempt(int remaining) {
    if (ef_pt_ready || !EndfieldRuntimeIsGame()) { return; }
    ef_pt_install();
    if (ef_pt_ready) { return; }
    if (remaining <= 0) {
        EndfieldRuntimeLog(@"[ZEF] text tap: gave up, classes never resolved");
        EndfieldRuntimeNote("text tap", false);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ef_pt_retry_ns),
                   dispatch_get_main_queue(), ^{ ef_pt_attempt(remaining - 1); });
}

void EndfieldPowerToastFixStart(void) {
    if (ef_pt_ready || !EndfieldRuntimeIsGame()) { return; }
    ef_pt_attempt(ef_pt_max_attempts);
}
