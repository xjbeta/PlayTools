//
//  EndfieldHapticsLog.h — logging base shared by output / fix / control
//
//  Threading: A3 runs on the audio thread, so producers write to a lock-free ring buffer and
//  the control thread flushes it to disk.
//
#pragma once
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>

// Microsecond wall clock (gettimeofday).
uint64_t now_us(void);

// Producer: any thread (including audio). Lock-free, allocation-free, never blocks.
// Each line gets an automatic HH:MM:SS.mmm prefix.
void rlog(const char *fmt, ...);

// Flatten a multi-line description into one line — NSSet/NSArray descriptions contain
// newlines, which would create timestamp-less fragments and break line/time filtering.
void hg_flat(char *out, size_t n, NSString *s);

// Number of lines dropped because the ring was full (must stay visible when logging
// everything; otherwise "not seen" and "dropped" are indistinguishable).
int hg_log_dropped(void);

// Open the log file and print the startup banner (tries HG_HAPTICS_LOG / container Data /
// tmpdir / /tmp in order). Returns NULL if all fail — the caller should bail out.
FILE *hg_log_begin(int stage);

// Consumer: write the lines currently in the ring to f and flush.
void hg_log_flush(FILE *f);
