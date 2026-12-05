//
//  EndfieldHapticsOut.h — [haptics output] public interface
//
//  Turns the sink's two channels (left/right) into four motors: A1/A2/A3 hooks, four locality
//  engines/players, minimum-intensity stretch and the allocation map (slow envelope -> grip,
//  transient -> that side's trigger). A3 only mutes the official path.
//  Gate 1 (playerIndex) and the data source live in EndfieldHapticsFix.h — keep them separate.
//
#pragma once
#import <Foundation/Foundation.h>

// The only runtime control interface (PlayCover can call it; other PlayTools modules may too):
//   key in split | minpct | lphz | trigth | trigcd | pulsedecay | gripbleed | isolate
//   isolate: 1 = we take over (default) / 0 = official pass-through (our motors stay silent)
//   Takes effect immediately (double-buffered atomic publish); no control file, no script.
void hg_haptics_set(const char *key, double value);

void hg_out_init(int stage);           // preallocate the parameter pool + [CFG] banner (once)
void hg_out_install(void);             // hook A1/A2/A2b (A3 follows the player's concrete class)
void hg_out_feed2(float vL, float vR, uint64_t t_us, float motorOut[4]);
                                       // new data source: sink's two channels -> four motors
                                       // motorOut (may be NULL) = [left grip, right grip,
                                       // left trigger, right trigger] for diagnostics
int  hg_out_batches(void);             // total frames from the new data source (heartbeat)
int  hg_out_isolate(void);             // current isolation state (1 = we take over, 0 = official)
void hg_out_settle_evt_if_idle(void);  // upstream silent >1.2 s -> close an open [EVT] segment
void hg_out_idle_tick(void);           // control tick: upstream silent >=0.1 s (matches official)
                                       // -> start the drainer (feeds zeros so pulses fade out)
