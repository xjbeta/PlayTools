//
//  EndfieldTextureStreamingFix.h
//  PlayTools
//
//  Raises the global texture-streaming memory budget and pins MobileBudgetPercent to 0.5 through
//  the game's native SettingParameter override path. Kept separate from EndfieldStreamingFix so
//  the budget can be tested without changing the HLOD radii. Zero disables the module; resolution
//  is by il2cpp metadata at runtime, so a game update that renames a parameter leaves the game
//  unpatched.
//

#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Overrides `textureStreamingBudget` to the configured MB value. The value is clamped to a
/// conservative range before it is published. No-op when the setting is zero or lookup fails.
void EndfieldTextureStreamingFixStart(void);

#ifdef __cplusplus
}
#endif
