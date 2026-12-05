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

/// Forces HGResolutionSettings.UpdateMaxResolution to use the PlayCover render-target
/// height (window height x customScaler), even after the game refreshes its settings.
/// No-op when the method or its move pair cannot be resolved.
void EndfieldRenderTargetFixStart(void);

#ifdef __cplusplus
}
#endif
