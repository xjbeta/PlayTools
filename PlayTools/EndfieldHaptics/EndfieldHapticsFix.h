//
//  EndfieldHapticsFix.h — gate 1 (claim GCController.playerIndex) + data source (sink L/R).
//  Claims the pad as player 1; falls back to a getter swizzle only if the property refuses 0.
//  The data source hooks AkMotionSink::Consume and takes the two channel peaks.
//  Output side lives in EndfieldHapticsOut.h.
//
#pragma once
#import <Foundation/Foundation.h>

void hg_fix_install(void);                 // install gate 1 + data source once, event-driven
void hg_fix_on_a1(id gameEngine, int idx); // called from the A1 hook: log controllers() count
void hg_fix_log_ctrl_heartbeat(void);      // heartbeat: [CTRL] controller list on change / every 10 beats
