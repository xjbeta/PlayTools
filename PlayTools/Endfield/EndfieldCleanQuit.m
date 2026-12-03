//
//  EndfieldCleanQuit.m
//  PlayTools
//
//  Why the game "crashes" on every quit under PlayCover, and what this does about it.
//
//  On device the OS kills an iOS app; it never runs a full C++ shutdown with live threads. Under
//  PlayCover, AppKit's -[NSApplication terminate:] ends in exit(), and exit() calls
//  __cxa_finalize_ranges(), which runs every loaded image's static destructors. By then the game
//  still has its native worker threads running (MemoryPackWorker-0/1, IL2CPP Threadpool worker),
//  so those workers walk state that the destructors have already freed and take the process down
//  with SIGSEGV. It happens after the game has quit, which is why it shows up only as one crash
//  report per quit.
//
//  Measured on CN 1.7.2 (com.hypergryph.endfield), 25 crash logs 2026-11-26 .. 12-03:
//    * 23 have the main thread in -[NSApplication terminate:] -> exit -> __cxa_finalize_ranges
//      and the faulting thread on a worker, mostly at pthread_getspecific+4 with a wild address
//      (e.g. 0xf98ea2802d53f5b8, "not in any region");
//    * UnityFramework+0xf4d5d58 accounts for 14 of them and +0xf931cd8 for 6 - two fixed sites;
//    * the other two are a CrashSight thread fault and a PlayTools text-tap install fault.
//
//  The first attempt replayed the UIKit shutdown callbacks before quitting. Measured on
//  2026-12-03 17:56 that is worse, not better: forcing the app through background while the
//  Unity render thread still presents throws on "Sync Present Thread", CrashSight catches it and
//  aborts 11 s later, before the process ever leaves. So this version replays nothing.
//
//  Instead it lets the system's own shutdown run untouched - AppKit still delivers whatever
//  willTerminate/background callbacks a real quit delivers, so the game writes its state as
//  usual - and only stops at the very last step: exit() is interposed, and when the quit is in
//  progress it flushes and leaves with _exit(0). The destructor sweep never runs, the workers
//  never get a chance to walk freed memory, and no callback is invented.
//
//  Gated on the Endfield bundles, same as the other runtime fixes.
//

#import "EndfieldCleanQuit.h"
#import "EndfieldRuntime.h"

#import <PlayTools/PlayTools-Swift.h>

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static bool ef_cq_terminating = false;
static IMP ef_cq_original_terminate = NULL;

/// Grace before leaving: the shutdown callbacks AppKit already ran may have queued writes.
static const useconds_t ef_cq_grace_us = 200 * 1000;

/// Replacement for exit(). Reached from AppKit's -[NSApplication terminate:] on the main thread,
/// i.e. after every real shutdown callback has run. `_exit` skips __cxa_finalize_ranges.
__attribute__((noreturn))
static void ef_cq_exit(int status) {
    if (!ef_cq_terminating) {
        // Not our quit: keep libc semantics, minus a destructor sweep we would only be guessing at.
        fflush(NULL);
        _exit(status);
    }

    EndfieldRuntimeLog(@"[ZEF] clean quit: exit intercepted");
    usleep(ef_cq_grace_us);
    fflush(NULL);
    EndfieldRuntimeLog(@"[ZEF] clean quit: _exit(0)");
    _exit(0);
}

typedef struct {
    const void *replacement;
    const void *replacee;
} ef_cq_interpose_pair;

/// dyld applies __DATA,__interpose for every image loaded at launch, so exit() reached from any
/// library - including AppKit's own binding - lands in ef_cq_exit.
__attribute__((used))
static const ef_cq_interpose_pair ef_cq_exit_interpose
    __attribute__((section("__DATA,__interpose"))) = {
        (const void *)ef_cq_exit, (const void *)exit
    };

/// Only marks the quit so ef_cq_exit knows this exit is the one to intercept; the original
/// implementation still runs, and it is the one that ends in exit().
static void ef_cq_terminate(id self, SEL _cmd, id sender) {
    if (ef_cq_terminating || ef_cq_original_terminate == NULL) {
        if (ef_cq_original_terminate != NULL) {
            ((void (*)(id, SEL, id))ef_cq_original_terminate)(self, _cmd, sender);
        }
        return;
    }

    ef_cq_terminating = true;
    EndfieldRuntimeLog(@"[ZEF] clean quit: terminate intercepted");

    ((void (*)(id, SEL, id))ef_cq_original_terminate)(self, _cmd, sender);

    // Reached only when AppKit cancelled the quit (a delegate said no).
    ef_cq_terminating = false;
    EndfieldRuntimeLog(@"[ZEF] clean quit: terminate cancelled, left alone");
}

void EndfieldCleanQuitStart(void) {
    if (ef_cq_terminating || !EndfieldRuntimeIsGame()) { return; }

    Class application = NSClassFromString(@"NSApplication");
    SEL terminate = NSSelectorFromString(@"terminate:");
    Method method = application != Nil ? class_getInstanceMethod(application, terminate) : NULL;
    if (method == NULL) {
        EndfieldRuntimeLog(@"[ZEF] clean quit: -[NSApplication terminate:] not found, skipped");
        EndfieldRuntimeNote("clean quit", false);
        return;
    }

    ef_cq_original_terminate = method_getImplementation(method);
    class_replaceMethod(application, terminate, (IMP)ef_cq_terminate,
                        method_getTypeEncoding(method));
    EndfieldRuntimeNote("clean quit", true);
    EndfieldRuntimeLog(@"[ZEF] clean quit: installed");
}
