//
//  EndfieldHapticsMain.m — assembly entry + control (drain) thread
//
//  Startup: read stage -> start the control thread (logging + control plane) -> init output ->
//  install hooks (output + fix).
//  Control thread (150 ms/tick):
//    runtime duties: drain, logging, heartbeat (installs are driven by image load / pad connect)
//    hg_out_idle_tick() — upstream silent >= 0.1 s (matches official, STATE §104) -> start the
//                         drainer (feeds zeros so pulses fade out)
//    hg_log_flush() — flush the ring buffer to disk
//    heartbeat (every 6 s; every 30 s while quiet): [HB] counters + [EVT] force-settle +
//    [CTRL] controller list
//
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <unistd.h>

#import "EndfieldHapticsLog.h"
#import "EndfieldHapticsOut.h"
#import "EndfieldHapticsFix.h"
#import "../Endfield/EndfieldRuntime.h"

static void *hg_ctl_thread(void *arg) {
    int stage = (int)(intptr_t)arg;
    FILE *f = hg_log_begin(stage);
    if (!f) return NULL;

    for (;;) {
        hg_out_idle_tick();            // upstream stopped -> zero the 4 motors (else infinite players keep buzzing)

        hg_log_flush(f);

        // Heartbeat: one line every 6 s while active; drops to every 30 s while quiet.
        {
            static int hbTick = 0, hbPrev = 0, hbDropPrev = 0, hbIsoPrev = 1, hbQuiet = 0;
            if (++hbTick >= 40) {
                hbTick = 0;
                int total = hg_out_batches();
                int drop  = hg_log_dropped();
                int iso   = hg_out_isolate();
                BOOL idle = (total == hbPrev && drop == hbDropPrev && iso == hbIsoPrev);
                if (idle && ++hbQuiet < 5) {
                    // Quiet period: skip this line (only every 5th period = 30 s).
                } else {
                    hbQuiet = 0;
                    rlog("[HB] batches=%d new=%d isolate=%d dropped=%d",
                         total, total - hbPrev, iso, drop);
                }
                // The drop warning must be checked BEFORE hbDropPrev is updated; otherwise it
                // compares against the value just written and never fires.
                if (drop > hbDropPrev)
                    rlog("[HB] !! log lines dropped — ring buffer cannot keep up, data above is incomplete");
                hbPrev = total; hbDropPrev = drop; hbIsoPrev = iso;
                // Upstream silent for more than 1.2 s with an open segment -> force-settle
                // (otherwise "send a few zeros then stop" events never produce an [EVT] line).
                hg_out_settle_evt_if_idle();
                // Also look at the controller array: what it becomes when haptics stop flowing
                // is the key evidence for attributing the fault.
                hg_fix_log_ctrl_heartbeat();
            }
        }
        usleep(150 * 1000);
    }
    return NULL;
}

void EndfieldHapticsStart(void) {
    static bool started = false;
    if (started) { return; }
    if (!EndfieldRuntimeIsGame()) { return; }
    started = true;
    int stage = 1;

    pthread_t th;
    pthread_create(&th, NULL, hg_ctl_thread, (void *)(intptr_t)stage);
    pthread_detach(th);
    usleep(50 * 1000);                 // wait for the log thread and its path

    hg_out_init(stage);                // output side: parameter pool + [CFG]

    rlog("=== haptics dylib loaded (pid=%d, stage=%d) ===", getpid(), stage);
    rlog("[env] NSHomeDirectory=%s", [NSHomeDirectory() UTF8String]);

    hg_out_install();                  // A1/A2/A2b hooks
    hg_fix_install();                  // gate 1 (playerIndex) + data source (sink Consume)

    EndfieldRuntimeNote("haptics", true);
    rlog("=== install complete, waiting for haptics ===");
}
