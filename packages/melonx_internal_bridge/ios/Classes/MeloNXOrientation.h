#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Copy of the libretro / Dolphin / ARMSX2 orientation coordinator under this
/// pod's own names (pods must not import each other): wraps
/// application:supportedInterfaceOrientationsForWindow: as a chain so the
/// engine currently on screen decides the allowed orientations and nothing
/// remains once it is dismissed.
///
/// Lets an embedded MeloNX (Switch) session rotate to portrait when the player
/// selected a portrait or dual-orientation Switch skin even though Info.plist
/// and lib/main.dart lock the Flutter menus to landscape.
FOUNDATION_EXPORT void MeloNXOrientationInstall(void);

/// Mask requested by the MeloNX session on screen; 0 restores the app's normal
/// orientations. Main thread.
FOUNDATION_EXPORT void MeloNXOrientationSetGameMask(UIInterfaceOrientationMask mask);
FOUNDATION_EXPORT UIInterfaceOrientationMask MeloNXOrientationGameMask(void);
/// YES once the delegate method is in place (for diagnostics and tests).
FOUNDATION_EXPORT BOOL MeloNXOrientationIsInstalled(void);

NS_ASSUME_NONNULL_END
