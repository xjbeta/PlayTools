//
//  PlayTools.h
//  PlayTools
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

//! Project version number for PlayTools.
FOUNDATION_EXPORT double PlayToolsVersionNumber;

//! Project version string for PlayTools.
FOUNDATION_EXPORT const unsigned char PlayToolsVersionString[];

#import "PTFakeMetaTouch.h"
#import "IOHIDEvent+KIF.h"
#import "UIApplication+Private.h"
#import "UIEvent+Private.h"
#import "UITouch+Private.h"

// This is the function that CFRunLoop calls to serve main dispatch queue
// Used by PlayInput to manually drain the queue
extern void _dispatch_main_queue_callback_4CF(void *);

// Preserve the Metal HUD menu across UIKit main-menu rebuilds on macOS.
void PTPreserveMetalHUDMenuItem(void);
void PTRestoreMetalHUDMenuItem(void);

extern void pt_set_time_delta(long delta);

// Endfield: makes the gamepad view/map button (⧉) open the map.
// See PlayTools/Endfield/EndfieldGamepadMap.h.
void EndfieldGamepadMapStart(void);

/// Endfield: installs the GCMouse delta scaling (see PlayTools/Endfield/EndfieldMouseDelta.h).
void EndfieldMouseDeltaStart(void);

/// Endfield: forces the render resolution at runtime (see Endfield/EndfieldResolutionFix.h).
void EndfieldResolutionFixStart(void);

/// Endfield: forces the 3D render target to the window resolution after settings refreshes
/// (see Endfield/EndfieldRenderTargetFix.h).
void EndfieldRenderTargetFixStart(void);

/// Endfield: doubles the target frame rate at runtime (see Endfield/EndfieldFpsFix.h).
void EndfieldFpsFixStart(void);

/// Endfield: widens the streaming (HLOD) load radii by the endfieldStreamingScale multiplier
/// (see Endfield/EndfieldStreamingFix.h).
void EndfieldStreamingFixStart(void);

/// Endfield: raises the global texture-streaming memory budget from
/// endfieldTextureStreamingBudget and pins MobileBudgetPercent to 0.5
/// (see Endfield/EndfieldTextureStreamingFix.h).
void EndfieldTextureStreamingFixStart(void);

/// Endfield: installs the gamepad haptics fix (see EndfieldHaptics/EndfieldHapticsMain.m).
void EndfieldHapticsStart(void);

/// Endfield: boosts the master volume above 100% by scaling the samples Wwise renders
/// (see Endfield/EndfieldVolumeFix.h). Driven by the endfieldVolumeBoost setting.
void EndfieldVolumeFixStart(void);

/// Endfield: suppresses the factory power-shortage toast (see Endfield/EndfieldPowerToastFix.h).
void EndfieldPowerToastFixStart(void);

/// Endfield: ends the quit path before AppKit's `exit()` destructor phase, which is what makes
/// every quit look like a crash (see Endfield/EndfieldCleanQuit.m).
void EndfieldCleanQuitStart(void);

/// Endfield: log a one-line summary of which runtime fixes installed.
void EndfieldRuntimeLogStatus(void);
