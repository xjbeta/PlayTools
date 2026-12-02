//
//  EndfieldPowerToastFix.h
//  PlayTools
//
//  Endfield factory power-toast suppression. See EndfieldPowerToastFix.m.
//

#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Silences the factory "power consumption exceeds generation" toast (text and frame) by
/// intercepting the text the toast is drawn with - Beyond.UI.UIText.SetAndResolveTextStyle -
/// and retiring the toast objects at the same moment. Name-based, fail-closed, and a no-op
/// outside Endfield or before the il2cpp image exposes the classes.
void EndfieldPowerToastFixStart(void);

#ifdef __cplusplus
}
#endif
