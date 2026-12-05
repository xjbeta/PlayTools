//
//  EndfieldStreamingFix.h
//  PlayTools
//
//  Widens the streaming ladder from the `endfieldStreamingScale` setting (1.0 = what the game
//  picked for this device): writes the scaled radii into the live `SettingParameter<float>`
//  objects and hooks `RefreshInternal` so the hub's later refreshes re-apply them. Resolved
//  through il2cpp metadata at runtime. See EndfieldStreamingFix.m.
//

#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Scales the streaming ladder (chunk 128, default 96, hlod 256/1024/2048, collider 128 times the
/// configured multiplier, outer rings by its k-th root; 1.0 ... 3.0). Scale 1.0 is a no-op, as is
/// a failed lookup (game update): nothing is written and the game runs unpatched.
void EndfieldStreamingFixStart(void);

#ifdef __cplusplus
}
#endif
