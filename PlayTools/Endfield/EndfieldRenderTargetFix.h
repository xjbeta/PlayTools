//
//  EndfieldRenderTargetFix.h
//  PlayTools
//
//  Endfield 3D render-target fix, resolved through il2cpp metadata at runtime.
//  See EndfieldRenderTargetFix.m.
//

#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Publishes the PlayCover render-target height through the game's native
/// `SettingParameter<int>.OverrideWithString` path for
/// `taauResolveResolutionHeight` / `backBufferResolutionHeight`.
/// No instruction patch, no vtable hook, and no periodic re-write.
/// No-op when the setting object or either field cannot be resolved.
void EndfieldRenderTargetFixStart(void);

#ifdef __cplusplus
}
#endif
