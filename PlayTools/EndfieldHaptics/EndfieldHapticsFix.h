//
//  EndfieldHapticsFix.h — [Gate 1 + data source] public interface
//
//  Root cause: the system reports `GCController.playerIndex` as -1 (unassigned), so the game
//  cannot match the pad and never creates the Wwise motion sink.
//    1. Gate 1: claim the pad for player 1 (`playerIndex = 0`); fall back to a getter swizzle
//       only when the real property refuses to take 0. The game then matches the pad and
//       builds its own sink.
//    2. Data source: hook `AkMotionSink::Consume` (located by instruction signature, works
//       across both builds) and take the two channel peaks per frame for the output side.
//    The old P1/P2 patches, retrigger and Rewired takeover are gone (see haptics/STATE.md §100).
//    The output side (4-motor fan-out) lives in EndfieldHapticsOut.h — keep them separate.
//
#pragma once
#import <Foundation/Foundation.h>

void hg_fix_install(void);                 // install gate 1 + data source once, event-driven
void hg_fix_on_a1(id gameEngine, int idx); // called from the A1 hook: log controllers() count
void hg_fix_log_ctrl_heartbeat(void);      // heartbeat: [CTRL] controller list on change / every 10 beats
