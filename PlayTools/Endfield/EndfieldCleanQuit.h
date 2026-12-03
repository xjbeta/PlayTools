//
//  EndfieldCleanQuit.h
//  PlayTools
//
//  Ends the quit path before AppKit's `exit()` destructor phase, which is what crashes here.
//  See EndfieldCleanQuit.m for the measurements.
//

#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/// Endfield: makes quitting call `_exit(0)` after the app's own shutdown callbacks, instead of
/// letting `exit()` tear down the runtime under the game's live worker threads.
void EndfieldCleanQuitStart(void);

#ifdef __cplusplus
}
#endif
