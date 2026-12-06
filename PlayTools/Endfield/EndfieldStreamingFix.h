//
//  EndfieldStreamingFix.h
//  PlayTools
//
//  Widens the streaming ladder from the `endfieldStreamingScale` setting (1.0 = what the game
//  picked for this device): publishes the scaled radii into the live `SettingParameter<float>`
//  objects through the game's native `OverrideWithString` + `MarkFeatureDirty` path. Also applies
//  the single-cascade shadow preset through the same path. There is no `RefreshInternal` vtable
//  hook and no periodic re-write; resolution is through il2cpp metadata at runtime. See
//  EndfieldStreamingFix.m and EndfieldRuntime.h.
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
