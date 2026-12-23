#import "../Public/RewindTranslation.h"

#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdatomic.h>

// =============================================================================
// Runtime-Safe GameController Protocols (Zero Link Dependency on GameController)
// =============================================================================

@protocol RBGCButtonLike <NSObject>
@property(nonatomic, readonly, getter=isPressed) BOOL pressed;
@optional
@property(nonatomic, readonly) float value;
@end

@protocol RBGCAxisLike <NSObject>
@property(nonatomic, readonly) float value;
@end

@protocol RBGCDirectionPadLike <NSObject>
@property(nonatomic, readonly) id<RBGCButtonLike> up;
@property(nonatomic, readonly) id<RBGCButtonLike> down;
@property(nonatomic, readonly) id<RBGCButtonLike> left;
@property(nonatomic, readonly) id<RBGCButtonLike> right;
@property(nonatomic, readonly) id<RBGCAxisLike> xAxis;
@property(nonatomic, readonly) id<RBGCAxisLike> yAxis;
@end

@protocol RBGCExtendedGamepadLike <NSObject>
@property(nonatomic, readonly) id<RBGCDirectionPadLike> dpad;
@property(nonatomic, readonly) id<RBGCDirectionPadLike> leftThumbstick;
@property(nonatomic, readonly) id<RBGCDirectionPadLike> rightThumbstick;
@property(nonatomic, readonly) id<RBGCButtonLike> buttonA;
@property(nonatomic, readonly) id<RBGCButtonLike> buttonB;
@property(nonatomic, readonly) id<RBGCButtonLike> buttonX;
@property(nonatomic, readonly) id<RBGCButtonLike> buttonY;
@property(nonatomic, readonly) id<RBGCButtonLike> leftShoulder;
@property(nonatomic, readonly) id<RBGCButtonLike> rightShoulder;
@property(nonatomic, readonly) id<RBGCButtonLike> leftTrigger;
@property(nonatomic, readonly) id<RBGCButtonLike> rightTrigger;
@optional
@property(nonatomic, readonly, nullable) id<RBGCButtonLike> leftThumbstickButton;
@property(nonatomic, readonly, nullable) id<RBGCButtonLike> rightThumbstickButton;
@property(nonatomic, readonly, nullable) id<RBGCButtonLike> buttonMenu;
@property(nonatomic, readonly, nullable) id<RBGCButtonLike> buttonOptions;
@property(nonatomic, readonly, nullable) id<RBGCButtonLike> buttonHome;
@end

@protocol RBGCMicroGamepadLike <NSObject>
@property(nonatomic, readonly) id<RBGCDirectionPadLike> dpad;
@property(nonatomic, readonly) id<RBGCButtonLike> buttonA;
@property(nonatomic, readonly) id<RBGCButtonLike> buttonX;
@optional
@property(nonatomic, readonly, nullable) id<RBGCButtonLike> buttonMenu;
@end

@protocol RBGCControllerLike <NSObject>
+ (NSArray<id<RBGCControllerLike>> *)controllers;
@property(nonatomic, readonly, nullable) id<RBGCExtendedGamepadLike> extendedGamepad;
@property(nonatomic, readonly, nullable) id<RBGCMicroGamepadLike> microGamepad;
@end

typedef void (^RBAlertActionHandlerBlock)(UIAlertAction *action);

typedef struct {
    BOOL hasController;
    BOOL up;
    BOOL down;
    BOOL left;
    BOOL right;
    BOOL confirm;
    BOOL back;
    BOOL secondary;
    BOOL pagePrev;
    BOOL pageNext;
    BOOL menuTrigger;
    float rightStickY;
} RBGamepadInputSnapshot;

static const void *kRBAlertActionHandlerKey = &kRBAlertActionHandlerKey;

static const float kRBStickNavThreshold = 0.55f;
static const float kRBRightStickDeadzone = 0.25f;
static const CFTimeInterval kRBRepeatInitialDelay = 0.34;
static const CFTimeInterval kRBRepeatInterval = 0.11;
static const CFTimeInterval kRBWindowGraceSeconds = 3.0;
static const NSInteger kRBPageJumpRows = 5;

static NSInteger gRBInputCaptureSuspensionCount = 0;
static __strong RBMenuGamepadNavigator *gRBActiveNavigator = nil;

// =============================================================================
// Public-API UIAlertAction Handler Capture (Zero Private APIs)
// =============================================================================

@interface UIAlertAction (RBMenuGamepadNavigatorCapture)
+ (instancetype)rb_gamepadActionWithTitle:(nullable NSString *)title
                                    style:(UIAlertActionStyle)style
                                  handler:(void (^ _Nullable)(UIAlertAction *action))handler;
@end

@implementation UIAlertAction (RBMenuGamepadNavigatorCapture)

+ (instancetype)rb_gamepadActionWithTitle:(nullable NSString *)title
                                    style:(UIAlertActionStyle)style
                                  handler:(void (^ _Nullable)(UIAlertAction *action))handler {
    UIAlertAction *action = [self rb_gamepadActionWithTitle:title style:style handler:handler];
    if (action != nil && handler != nil) {
        objc_setAssociatedObject(action,
                                 kRBAlertActionHandlerKey,
                                 [handler copy],
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    return action;
}

@end

// =============================================================================
// Public-API UIAlertController Gamepad UIPress Filter (Prevents Auto-Cancel)
// =============================================================================
// On iOS 14.5+, UIKit synthesizes UIPressTypeMenu events for GameController
// Start/Menu and B presses (with press.key == nil). UIAlertController treats
// UIPressTypeMenu as Cancel, immediately closing menus opened with Select+Start.
// Filtering controller-synthesized presses while RBMenuGamepadNavigator owns the
// alert preserves physical keyboard input (press.key != nil) and all touch input.

static BOOL RBAlertShouldFilterGamepadPresses(UIAlertController *alert);
static BOOL RBNavShouldFilterGamepadPresses(UINavigationController *nav);
static BOOL RBAlertShouldSuppressNativeFocus(UIAlertController *alert);
static BOOL RBNavShouldSuppressNativeFocus(UINavigationController *nav);

static BOOL RBShouldSwallowGamepadAlertPress(UIPress *press) {
    if (press == nil) return NO;
    if (@available(iOS 13.4, *)) {
        if (press.key != nil) return NO;
    }
    switch (press.type) {
        case UIPressTypeMenu:
        case UIPressTypeSelect:
        case UIPressTypeUpArrow:
        case UIPressTypeDownArrow:
        case UIPressTypeLeftArrow:
        case UIPressTypeRightArrow:
        case UIPressTypePlayPause:
            return YES;
        default:
            return NO;
    }
}

static NSSet<UIPress *> *RBFilterGamepadAlertPresses(NSSet<UIPress *> *presses) {
    if (presses.count == 0) return presses;
    NSMutableSet<UIPress *> *kept = nil;
    for (UIPress *press in presses) {
        if (RBShouldSwallowGamepadAlertPress(press)) {
            if (kept == nil) {
                kept = [presses mutableCopy];
            }
            [kept removeObject:press];
        }
    }
    return kept != nil ? kept : presses;
}

static void RBStripMenuPressRecognizersInView(UIView *_Nullable view) {
    if (view == nil) return;
    for (UIGestureRecognizer *gr in view.gestureRecognizers) {
        if ([gr.allowedPressTypes containsObject:@(UIPressTypeMenu)]) {
            NSMutableArray<NSNumber *> *kept = [NSMutableArray array];
            for (NSNumber *type in gr.allowedPressTypes) {
                if (type.integerValue != UIPressTypeMenu) {
                    [kept addObject:type];
                }
            }
            gr.allowedPressTypes = kept;
        }
    }
}

static void RBSwizzleInstanceMethod(Class cls, SEL originalSel, SEL swizzledSel) {
    Method originalMethod = class_getInstanceMethod(cls, originalSel);
    Method swizzledMethod = class_getInstanceMethod(cls, swizzledSel);
    if (originalMethod == NULL || swizzledMethod == NULL) return;
    // Add onto cls first if inherited from UIResponder so UIResponder itself is never mutated.
    BOOL didAdd = class_addMethod(cls,
                                  originalSel,
                                  method_getImplementation(swizzledMethod),
                                  method_getTypeEncoding(swizzledMethod));
    if (didAdd) {
        class_replaceMethod(cls,
                            swizzledSel,
                            method_getImplementation(originalMethod),
                            method_getTypeEncoding(originalMethod));
    } else {
        method_exchangeImplementations(originalMethod, swizzledMethod);
    }
}

@interface UIAlertController (RBMenuGamepadNavigatorPressFilter)
- (void)rb_gamepadPressesBegan:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (void)rb_gamepadPressesChanged:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (void)rb_gamepadPressesEnded:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (void)rb_gamepadPressesCancelled:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (BOOL)rb_gamepadShouldUpdateFocusInContext:(UIFocusUpdateContext *)context;
- (NSArray<id<UIFocusEnvironment>> *)rb_gamepadPreferredFocusEnvironments;
@end

@implementation UIAlertController (RBMenuGamepadNavigatorPressFilter)

- (void)rb_gamepadPressesBegan:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBAlertShouldFilterGamepadPresses(self)) {
        RBStripMenuPressRecognizersInView(self.viewIfLoaded);
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_gamepadPressesBegan:filtered withEvent:event];
        return;
    }
    [self rb_gamepadPressesBegan:presses withEvent:event];
}

- (void)rb_gamepadPressesChanged:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBAlertShouldFilterGamepadPresses(self)) {
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_gamepadPressesChanged:filtered withEvent:event];
        return;
    }
    [self rb_gamepadPressesChanged:presses withEvent:event];
}

- (void)rb_gamepadPressesEnded:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBAlertShouldFilterGamepadPresses(self)) {
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_gamepadPressesEnded:filtered withEvent:event];
        return;
    }
    [self rb_gamepadPressesEnded:presses withEvent:event];
}

- (void)rb_gamepadPressesCancelled:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBAlertShouldFilterGamepadPresses(self)) {
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_gamepadPressesCancelled:filtered withEvent:event];
        return;
    }
    [self rb_gamepadPressesCancelled:presses withEvent:event];
}

- (BOOL)rb_gamepadShouldUpdateFocusInContext:(UIFocusUpdateContext *)context {
    if (RBAlertShouldSuppressNativeFocus(self) && context.nextFocusedItem != nil) {
        return NO;
    }
    return [self rb_gamepadShouldUpdateFocusInContext:context];
}

- (NSArray<id<UIFocusEnvironment>> *)rb_gamepadPreferredFocusEnvironments {
    if (RBAlertShouldSuppressNativeFocus(self)) {
        return @[];
    }
    return [self rb_gamepadPreferredFocusEnvironments];
}

@end

@interface UINavigationController (RBMenuGamepadNavigatorPressFilter)
- (void)rb_navGamepadPressesBegan:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (void)rb_navGamepadPressesChanged:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (void)rb_navGamepadPressesEnded:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (void)rb_navGamepadPressesCancelled:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event;
- (BOOL)rb_navGamepadShouldUpdateFocusInContext:(UIFocusUpdateContext *)context;
- (NSArray<id<UIFocusEnvironment>> *)rb_navGamepadPreferredFocusEnvironments;
@end

@implementation UINavigationController (RBMenuGamepadNavigatorPressFilter)

- (void)rb_navGamepadPressesBegan:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBNavShouldFilterGamepadPresses(self)) {
        RBStripMenuPressRecognizersInView(self.viewIfLoaded);
        RBStripMenuPressRecognizersInView(self.viewIfLoaded.superview);
        RBStripMenuPressRecognizersInView(self.presentationController.containerView);
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_navGamepadPressesBegan:filtered withEvent:event];
        return;
    }
    [self rb_navGamepadPressesBegan:presses withEvent:event];
}

- (void)rb_navGamepadPressesChanged:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBNavShouldFilterGamepadPresses(self)) {
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_navGamepadPressesChanged:filtered withEvent:event];
        return;
    }
    [self rb_navGamepadPressesChanged:presses withEvent:event];
}

- (void)rb_navGamepadPressesEnded:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBNavShouldFilterGamepadPresses(self)) {
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_navGamepadPressesEnded:filtered withEvent:event];
        return;
    }
    [self rb_navGamepadPressesEnded:presses withEvent:event];
}

- (void)rb_navGamepadPressesCancelled:(NSSet<UIPress *> *)presses withEvent:(nullable UIPressesEvent *)event {
    if (RBNavShouldFilterGamepadPresses(self)) {
        NSSet<UIPress *> *filtered = RBFilterGamepadAlertPresses(presses);
        if (filtered.count == 0) return;
        [self rb_navGamepadPressesCancelled:filtered withEvent:event];
        return;
    }
    [self rb_navGamepadPressesCancelled:presses withEvent:event];
}

- (BOOL)rb_navGamepadShouldUpdateFocusInContext:(UIFocusUpdateContext *)context {
    if (RBNavShouldSuppressNativeFocus(self) && context.nextFocusedItem != nil) {
        return NO;
    }
    return [self rb_navGamepadShouldUpdateFocusInContext:context];
}

- (NSArray<id<UIFocusEnvironment>> *)rb_navGamepadPreferredFocusEnvironments {
    if (RBNavShouldSuppressNativeFocus(self)) {
        return @[];
    }
    return [self rb_navGamepadPreferredFocusEnvironments];
}

@end

static NSArray<id<RBGCControllerLike>> *RBConnectedControllers(void) {
    Class gcClass = NSClassFromString(@"GCController");
    SEL sel = @selector(controllers);
    if (gcClass == Nil || ![gcClass respondsToSelector:sel]) {
        return @[];
    }
    id (*getter)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    id result = getter(gcClass, sel);
    return [result isKindOfClass:[NSArray class]] ? (NSArray<id<RBGCControllerLike>> *)result : @[];
}

static BOOL RBOptionalButtonPressed(id object, SEL selector) {
    if (object == nil || ![object respondsToSelector:selector]) return NO;
    id<RBGCButtonLike> (*getter)(id, SEL) = (id<RBGCButtonLike> (*)(id, SEL))objc_msgSend;
    id<RBGCButtonLike> button = getter(object, selector);
    return button != nil && button.isPressed;
}

static BOOL RBTriggerButtonPressed(id<RBGCButtonLike> _Nullable button) {
    if (button == nil) return NO;
    if (button.isPressed) return YES;
    if ([button respondsToSelector:@selector(value)]) {
        return button.value > 0.50f;
    }
    return NO;
}

// =============================================================================
// User-Configurable In-Game Menu Shortcut (Lock-Free Cached Bitmask)
// =============================================================================

typedef NS_OPTIONS(uint32_t, RBShortcutBit) {
    RBShortcutBitSelect    = (1u << 0),
    RBShortcutBitStart     = (1u << 1),
    RBShortcutBitHome      = (1u << 2),
    RBShortcutBitL1        = (1u << 3),
    RBShortcutBitR1        = (1u << 4),
    RBShortcutBitL2        = (1u << 5),
    RBShortcutBitR2        = (1u << 6),
    RBShortcutBitL3        = (1u << 7),
    RBShortcutBitR3        = (1u << 8),
    RBShortcutBitDpadUp    = (1u << 9),
    RBShortcutBitDpadDown  = (1u << 10),
    RBShortcutBitDpadLeft  = (1u << 11),
    RBShortcutBitDpadRight = (1u << 12),
    RBShortcutBitA         = (1u << 13),
    RBShortcutBitB         = (1u << 14),
    RBShortcutBitX         = (1u << 15),
    RBShortcutBitY         = (1u << 16),

    RBShortcutMaskButtons   = (1u << 17) - 1u,
    RBShortcutDefaultCombo  = RBShortcutBitSelect | RBShortcutBitStart,
    RBShortcutFlagReady     = (1u << 30),
    RBShortcutFlagAllowHome = (1u << 31),
};

static NSString *const kRBShortcutSpecDefaultsKey = @"flutter.in_game_menu_shortcut_v1";
static NSString *const kRBShortcutAllowHomeDefaultsKey = @"flutter.in_game_menu_shortcut_allow_home_v1";

static _Atomic uint32_t gRBShortcutPacked = 0u;

static uint32_t RBShortcutBitForToken(NSString *token) {
    if ([token isEqualToString:@"select"] || [token isEqualToString:@"options"]) return RBShortcutBitSelect;
    if ([token isEqualToString:@"start"] || [token isEqualToString:@"menu"]) return RBShortcutBitStart;
    if ([token isEqualToString:@"home"]) return RBShortcutBitHome;
    if ([token isEqualToString:@"l1"] || [token isEqualToString:@"lb"]) return RBShortcutBitL1;
    if ([token isEqualToString:@"r1"] || [token isEqualToString:@"rb"]) return RBShortcutBitR1;
    if ([token isEqualToString:@"l2"] || [token isEqualToString:@"lt"]) return RBShortcutBitL2;
    if ([token isEqualToString:@"r2"] || [token isEqualToString:@"rt"]) return RBShortcutBitR2;
    if ([token isEqualToString:@"l3"]) return RBShortcutBitL3;
    if ([token isEqualToString:@"r3"]) return RBShortcutBitR3;
    if ([token isEqualToString:@"dpad_up"] || [token isEqualToString:@"up"]) return RBShortcutBitDpadUp;
    if ([token isEqualToString:@"dpad_down"] || [token isEqualToString:@"down"]) return RBShortcutBitDpadDown;
    if ([token isEqualToString:@"dpad_left"] || [token isEqualToString:@"left"]) return RBShortcutBitDpadLeft;
    if ([token isEqualToString:@"dpad_right"] || [token isEqualToString:@"right"]) return RBShortcutBitDpadRight;
    if ([token isEqualToString:@"a"]) return RBShortcutBitA;
    if ([token isEqualToString:@"b"]) return RBShortcutBitB;
    if ([token isEqualToString:@"x"]) return RBShortcutBitX;
    if ([token isEqualToString:@"y"]) return RBShortcutBitY;
    return 0u;
}

static uint32_t RBParseShortcutMask(NSString * _Nullable rawSpec) {
    if (![rawSpec isKindOfClass:[NSString class]] || rawSpec.length == 0) {
        return RBShortcutDefaultCombo;
    }
    NSString *trimmed = [[rawSpec stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    if (trimmed.length == 0) return RBShortcutDefaultCombo;
    if ([trimmed hasPrefix:@"custom:"]) {
        trimmed = [trimmed substringFromIndex:7];
    }

    NSArray<NSString *> *parts = [trimmed componentsSeparatedByString:@"+"];
    uint32_t mask = 0u;
    NSUInteger count = 0;
    for (NSString *part in parts) {
        NSString *tok = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (tok.length == 0) continue;
        const uint32_t bit = RBShortcutBitForToken(tok);
        if (bit == 0u) return RBShortcutDefaultCombo;
        if ((mask & bit) == 0u) {
            mask |= bit;
            ++count;
        }
    }
    // Single-button shortcut is only permitted for Home; all other combos require 2..4 buttons.
    if (count == 1 && mask == RBShortcutBitHome) {
        return RBShortcutBitHome;
    }
    if (count >= 2 && count <= 4) {
        return mask;
    }
    return RBShortcutDefaultCombo;
}

static NSString *RBFormatShortcutMask(uint32_t mask) {
    static const uint32_t kOrderedBits[] = {
        RBShortcutBitHome, RBShortcutBitSelect, RBShortcutBitStart,
        RBShortcutBitL1, RBShortcutBitR1, RBShortcutBitL2, RBShortcutBitR2,
        RBShortcutBitL3, RBShortcutBitR3,
        RBShortcutBitDpadUp, RBShortcutBitDpadDown, RBShortcutBitDpadLeft, RBShortcutBitDpadRight,
        RBShortcutBitA, RBShortcutBitB, RBShortcutBitX, RBShortcutBitY,
    };
    static NSString *const kOrderedNames[] = {
        @"home", @"select", @"start",
        @"l1", @"r1", @"l2", @"r2",
        @"l3", @"r3",
        @"dpad_up", @"dpad_down", @"dpad_left", @"dpad_right",
        @"a", @"b", @"x", @"y",
    };
    NSMutableArray<NSString *> *tokens = [NSMutableArray array];
    const NSUInteger n = sizeof(kOrderedBits) / sizeof(kOrderedBits[0]);
    for (NSUInteger i = 0; i < n; ++i) {
        if ((mask & kOrderedBits[i]) != 0u) {
            [tokens addObject:kOrderedNames[i]];
        }
    }
    return tokens.count > 0 ? [tokens componentsJoinedByString:@"+"] : @"select+start";
}

void RBMenuGamepadShortcutReload(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *rawSpec = [defaults stringForKey:kRBShortcutSpecDefaultsKey];
    const uint32_t comboMask = RBParseShortcutMask(rawSpec);
    id allowHomeObj = [defaults objectForKey:kRBShortcutAllowHomeDefaultsKey];
    const BOOL allowHome = (allowHomeObj == nil) ? YES : [defaults boolForKey:kRBShortcutAllowHomeDefaultsKey];

    uint32_t packed = (comboMask & RBShortcutMaskButtons) | RBShortcutFlagReady;
    if (allowHome || comboMask == RBShortcutBitHome) {
        packed |= RBShortcutFlagAllowHome;
    }
    atomic_store_explicit(&gRBShortcutPacked, packed, memory_order_release);
}

static uint32_t RBShortcutCurrentPacked(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        RBMenuGamepadShortcutReload();
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(__unused NSNotification *note) {
                                                        RBMenuGamepadShortcutReload();
                                                    }];
    });
    uint32_t packed = atomic_load_explicit(&gRBShortcutPacked, memory_order_acquire);
    if ((packed & RBShortcutFlagReady) == 0u) {
        RBMenuGamepadShortcutReload();
        packed = atomic_load_explicit(&gRBShortcutPacked, memory_order_acquire);
    }
    return packed;
}

NSString *RBMenuGamepadShortcutSpec(void) {
    const uint32_t packed = RBShortcutCurrentPacked();
    return RBFormatShortcutMask(packed & RBShortcutMaskButtons);
}

BOOL RBMenuGamepadShortcutMatchesPad(id _Nullable extendedGamepad) {
    if (extendedGamepad == nil) return NO;
    id<RBGCExtendedGamepadLike> pad = (id<RBGCExtendedGamepadLike>)extendedGamepad;
    const uint32_t packed = RBShortcutCurrentPacked();
    const uint32_t comboMask = packed & RBShortcutMaskButtons;
    const BOOL allowHome = (packed & RBShortcutFlagAllowHome) != 0u;

    if (allowHome && RBOptionalButtonPressed(pad, @selector(buttonHome))) {
        return YES;
    }
    if (comboMask == 0u || comboMask == RBShortcutBitHome) {
        return (comboMask == RBShortcutBitHome) && RBOptionalButtonPressed(pad, @selector(buttonHome));
    }

    if ((comboMask & RBShortcutBitSelect) != 0u && !RBOptionalButtonPressed(pad, @selector(buttonOptions))) return NO;
    if ((comboMask & RBShortcutBitStart) != 0u && !RBOptionalButtonPressed(pad, @selector(buttonMenu))) return NO;
    if ((comboMask & RBShortcutBitHome) != 0u && !RBOptionalButtonPressed(pad, @selector(buttonHome))) return NO;
    if ((comboMask & RBShortcutBitL1) != 0u && !pad.leftShoulder.isPressed) return NO;
    if ((comboMask & RBShortcutBitR1) != 0u && !pad.rightShoulder.isPressed) return NO;
    if ((comboMask & RBShortcutBitL2) != 0u && !RBTriggerButtonPressed(pad.leftTrigger)) return NO;
    if ((comboMask & RBShortcutBitR2) != 0u && !RBTriggerButtonPressed(pad.rightTrigger)) return NO;
    if ((comboMask & RBShortcutBitL3) != 0u && !RBOptionalButtonPressed(pad, @selector(leftThumbstickButton))) return NO;
    if ((comboMask & RBShortcutBitR3) != 0u && !RBOptionalButtonPressed(pad, @selector(rightThumbstickButton))) return NO;
    if ((comboMask & RBShortcutBitDpadUp) != 0u && !pad.dpad.up.isPressed) return NO;
    if ((comboMask & RBShortcutBitDpadDown) != 0u && !pad.dpad.down.isPressed) return NO;
    if ((comboMask & RBShortcutBitDpadLeft) != 0u && !pad.dpad.left.isPressed) return NO;
    if ((comboMask & RBShortcutBitDpadRight) != 0u && !pad.dpad.right.isPressed) return NO;
    if ((comboMask & RBShortcutBitA) != 0u && !pad.buttonA.isPressed) return NO;
    if ((comboMask & RBShortcutBitB) != 0u && !pad.buttonB.isPressed) return NO;
    if ((comboMask & RBShortcutBitX) != 0u && !pad.buttonX.isPressed) return NO;
    if ((comboMask & RBShortcutBitY) != 0u && !pad.buttonY.isPressed) return NO;
    return YES;
}

BOOL RBMenuGamepadShortcutIsPressed(void) {
    NSArray<id<RBGCControllerLike>> *controllers = RBConnectedControllers();
    for (id<RBGCControllerLike> controller in controllers) {
        if (RBMenuGamepadShortcutMatchesPad(controller.extendedGamepad)) {
            return YES;
        }
    }
    return NO;
}

static RBGamepadInputSnapshot RBPollAllControllers(void) {
    RBGamepadInputSnapshot snap;
    memset(&snap, 0, sizeof(snap));

    NSArray<id<RBGCControllerLike>> *controllers = RBConnectedControllers();
    for (id<RBGCControllerLike> controller in controllers) {
        id<RBGCExtendedGamepadLike> pad = controller.extendedGamepad;
        if (pad != nil) {
            snap.hasController = YES;
            id<RBGCDirectionPadLike> dpad = pad.dpad;
            id<RBGCDirectionPadLike> lstick = pad.leftThumbstick;
            id<RBGCDirectionPadLike> rstick = pad.rightThumbstick;
            const float lx = lstick.xAxis.value;
            const float ly = lstick.yAxis.value;
            const float ry = rstick.yAxis.value;

            if (dpad.up.isPressed || ly > kRBStickNavThreshold) snap.up = YES;
            if (dpad.down.isPressed || ly < -kRBStickNavThreshold) snap.down = YES;
            if (dpad.left.isPressed || lx < -kRBStickNavThreshold) snap.left = YES;
            if (dpad.right.isPressed || lx > kRBStickNavThreshold) snap.right = YES;

            if (pad.buttonA.isPressed) snap.confirm = YES;
            if (pad.buttonB.isPressed) snap.back = YES;
            if (pad.buttonX.isPressed) snap.secondary = YES;
            if (pad.leftShoulder.isPressed) snap.pagePrev = YES;
            if (pad.rightShoulder.isPressed) snap.pageNext = YES;

            if (fabsf(ry) > fabsf(snap.rightStickY)) {
                snap.rightStickY = ry;
            }

            if (RBMenuGamepadShortcutMatchesPad(pad)) {
                snap.menuTrigger = YES;
            }
            continue;
        }

        id<RBGCMicroGamepadLike> micro = controller.microGamepad;
        if (micro != nil) {
            snap.hasController = YES;
            id<RBGCDirectionPadLike> dpad = micro.dpad;
            if (dpad.up.isPressed || dpad.yAxis.value > kRBStickNavThreshold) snap.up = YES;
            if (dpad.down.isPressed || dpad.yAxis.value < -kRBStickNavThreshold) snap.down = YES;
            if (dpad.left.isPressed || dpad.xAxis.value < -kRBStickNavThreshold) snap.left = YES;
            if (dpad.right.isPressed || dpad.xAxis.value > kRBStickNavThreshold) snap.right = YES;
            if (micro.buttonA.isPressed) snap.confirm = YES;
            if (RBOptionalButtonPressed(micro, @selector(buttonMenu))) snap.back = YES;
            if (micro.buttonX.isPressed) snap.secondary = YES;
        }
    }
    return snap;
}

// =============================================================================
// View Hierarchy Helpers
// =============================================================================

static BOOL RBViewIsVisible(UIView * _Nullable view) {
    return view != nil && !view.hidden && view.alpha > 0.01;
}

static BOOL RBIndexPathIsValidInTableView(UITableView * _Nullable tableView, NSIndexPath * _Nullable ip) {
    if (tableView == nil || ip == nil) return NO;
    if (ip.section < 0 || ip.section >= tableView.numberOfSections) return NO;
    return (ip.row >= 0 && ip.row < [tableView numberOfRowsInSection:ip.section]);
}

static const CACornerMask kRBAllCornersMask =
    (kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner | kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner);

static CGFloat RBDetectCornerRadiusInView(UIView * _Nullable view, CGRect targetRect) {
    if (view == nil) return 0.0;
    const CGFloat maxR = MIN(targetRect.size.width, targetRect.size.height) * 0.5;
    if (maxR <= 1.0) return 0.0;
    if (view.layer.cornerRadius > 0.5 && view.layer.maskedCorners != 0) {
        return MIN(view.layer.cornerRadius, maxR);
    }
    const CGSize refSize = view.bounds.size;
    if (refSize.width < 10.0 || refSize.height < 10.0) return 0.0;
    for (UIView *sub in view.subviews) {
        if (!RBViewIsVisible(sub)) continue;
        const CGSize sz = sub.bounds.size;
        if (fabs(sz.width - refSize.width) <= 8.0 && fabs(sz.height - refSize.height) <= 8.0) {
            if (sub.layer.cornerRadius > 0.5 && sub.layer.maskedCorners != 0) {
                return MIN(sub.layer.cornerRadius, maxR);
            }
            for (UIView *sub2 in sub.subviews) {
                if (!RBViewIsVisible(sub2)) continue;
                const CGSize sz2 = sub2.bounds.size;
                if (fabs(sz2.width - refSize.width) <= 8.0 &&
                    fabs(sz2.height - refSize.height) <= 8.0 &&
                    sub2.layer.cornerRadius > 0.5 &&
                    sub2.layer.maskedCorners != 0) {
                    return MIN(sub2.layer.cornerRadius, maxR);
                }
            }
        }
    }
    return 0.0;
}

static void RBSafeVerticalInsetsForTableView(UITableView *tableView,
                                             UIViewController * _Nullable vc,
                                             CGFloat *outTopInset,
                                             CGFloat *outBottomInset) {
    UIEdgeInsets adjusted = tableView.adjustedContentInset;
    CGFloat topInset = MAX(0.0, adjusted.top);
    CGFloat bottomInset = MAX(0.0, adjusted.bottom);

    // On iOS 26 (Liquid Glass) in landscape, the translucent navigation bar and
    // floating pill buttons (e.g. "Reprendre") can extend slightly below
    // tableView.adjustedContentInset.top. Measure the real navigation bar and its
    // visible controls inside tableView's superview so focused rows never tuck
    // behind the blurred bar.
    UINavigationBar *navBar = vc.navigationController.navigationBar;
    if (navBar != nil && !navBar.hidden && navBar.alpha > 0.01 &&
        !vc.navigationController.navigationBarHidden &&
        navBar.window != nil && tableView.superview != nil &&
        navBar.window == tableView.window) {
        const CGFloat tableMinY = CGRectGetMinY(tableView.frame);
        const CGFloat maxReasonableTop = tableView.bounds.size.height * 0.45;
        CGRect barInSuper = [navBar convertRect:navBar.bounds toView:tableView.superview];
        CGFloat barBottomInTable = CGRectGetMaxY(barInSuper) - tableMinY;

        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithArray:navBar.subviews];
        while (queue.count > 0) {
            UIView *cur = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (!RBViewIsVisible(cur)) continue;
            if ([cur isKindOfClass:[UIControl class]] && cur.bounds.size.height >= 20.0) {
                CGRect ctrlInSuper = [cur convertRect:cur.bounds toView:tableView.superview];
                const CGFloat ctrlBottom = CGRectGetMaxY(ctrlInSuper) - tableMinY;
                if (ctrlBottom > barBottomInTable && ctrlBottom < maxReasonableTop) {
                    barBottomInTable = ctrlBottom;
                }
            }
            [queue addObjectsFromArray:cur.subviews];
        }

        if (barBottomInTable > topInset && barBottomInTable < maxReasonableTop) {
            topInset = barBottomInTable;
        }
    }

    if (outTopInset != NULL) *outTopInset = topInset;
    if (outBottomInset != NULL) *outBottomInset = bottomInset;
}

static void RBSafeVerticalInsetsForAlertScrollView(UIScrollView *scrollView,
                                                   UIAlertController * _Nullable alert,
                                                   CGFloat *outTopInset,
                                                   CGFloat *outBottomInset) {
    UIEdgeInsets adjusted = scrollView.adjustedContentInset;
    CGFloat topInset = MAX(0.0, adjusted.top);
    CGFloat bottomInset = MAX(0.0, adjusted.bottom);

    // On iOS 26 popover ActionSheets, the floating title/message header can overlap
    // the top of the action scroll container beyond adjustedContentInset.top.
    if (alert != nil && alert.isViewLoaded && scrollView.superview != nil &&
        alert.view.window == scrollView.window &&
        (alert.title.length > 0 || alert.message.length > 0)) {
        UIView *root = alert.view;
        UIView *scanRoot = (root.superview != nil && root.superview != root.window) ? root.superview : root;
        const CGFloat scrollMinY = CGRectGetMinY(scrollView.frame);
        const CGFloat maxReasonableTop = scrollView.bounds.size.height * 0.45;
        CGFloat headerBottomInScroll = topInset;
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:scanRoot];
        while (queue.count > 0) {
            UIView *cur = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (!RBViewIsVisible(cur)) continue;
            if ([cur isKindOfClass:[UILabel class]] && ![cur isDescendantOfView:scrollView]) {
                UILabel *lbl = (UILabel *)cur;
                const BOOL isTitle = (alert.title.length > 0 && [lbl.text isEqualToString:alert.title]);
                const BOOL isMessage = (alert.message.length > 0 && [lbl.text isEqualToString:alert.message]);
                if (isTitle || isMessage) {
                    CGRect hdrInSuper = [lbl convertRect:lbl.bounds toView:scrollView.superview];
                    const CGFloat bottom = CGRectGetMaxY(hdrInSuper) - scrollMinY;
                    if (bottom > headerBottomInScroll && bottom < maxReasonableTop) {
                        headerBottomInScroll = bottom;
                    }
                }
            }
            [queue addObjectsFromArray:cur.subviews];
        }
        if (headerBottomInScroll > topInset && headerBottomInScroll < maxReasonableTop) {
            topInset = headerBottomInScroll;
        }
    }

    if (outTopInset != NULL) *outTopInset = topInset;
    if (outBottomInset != NULL) *outBottomInset = bottomInset;
}

static UITableView * _Nullable RBFindTableViewInViewController(UIViewController * _Nullable vc) {
    if (vc == nil || !vc.isViewLoaded) return nil;
    if ([vc isKindOfClass:[UITableViewController class]]) {
        UITableView *tv = ((UITableViewController *)vc).tableView;
        return RBViewIsVisible(tv) ? tv : nil;
    }
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:vc.view];
    while (queue.count > 0) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur)) continue;
        if ([cur isKindOfClass:[UITableView class]]) {
            return (UITableView *)cur;
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    return nil;
}

static BOOL RBScrollViewOverflowsVertically(UIScrollView * _Nullable sv) {
    if (sv == nil) return NO;
    const UIEdgeInsets inset = sv.adjustedContentInset;
    const CGFloat totalH = sv.contentSize.height + inset.top + inset.bottom;
    return (sv.bounds.size.height > 1.0 && totalH > sv.bounds.size.height + 1.0);
}

static UIScrollView * _Nullable RBFindScrollableAlertScrollView(UIView * _Nullable container,
                                                                UIAlertController * _Nullable alert) {
    if (alert == nil || !alert.isViewLoaded) return nil;
    UIView *root = alert.view;
    UIWindow *window = root.window;

    // 1. Walk ALL ancestors of `container` up to the window (not stopping at alert.view,
    // because iOS popover sheets may host the real scrolling container above alert.view).
    // Prefer an ancestor UIScrollView that actually overflows vertically so a non-scrolling
    // inner wrapper UIScrollView never shadows the real scrollable list.
    UIScrollView *bestEnabledOverflow = nil;
    UIScrollView *bestAnyOverflow = nil;
    UIScrollView *firstAncestor = nil;
    UIView *cursor = container.superview;
    while (cursor != nil && cursor != window) {
        if ([cursor isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)cursor;
            if (firstAncestor == nil) firstAncestor = sv;
            if (RBScrollViewOverflowsVertically(sv)) {
                if (sv.isScrollEnabled && bestEnabledOverflow == nil) {
                    bestEnabledOverflow = sv;
                } else if (bestAnyOverflow == nil) {
                    bestAnyOverflow = sv;
                }
            }
        }
        cursor = cursor.superview;
    }
    if (bestEnabledOverflow != nil) return bestEnabledOverflow;
    if (bestAnyOverflow != nil) return bestAnyOverflow;

    // 2. Fallback BFS inside alert.view (and popover superview if distinct from window)
    // to locate the vertically overflowing UIScrollView with the largest scrollable span.
    UIView *scanRoot = root;
    if (root.superview != nil && root.superview != window) {
        scanRoot = root.superview;
    }
    UIScrollView *bestScanned = nil;
    BOOL bestContainsTarget = NO;
    CGFloat bestOverflow = 1.0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:scanRoot];
    while (queue.count > 0) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur)) continue;
        if ([cur isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)cur;
            const UIEdgeInsets inset = sv.adjustedContentInset;
            const CGFloat overflow = (sv.contentSize.height + inset.top + inset.bottom) - sv.bounds.size.height;
            if (sv.bounds.size.height > 1.0 && overflow > 1.0) {
                const BOOL containsTarget = (container != nil && [container isDescendantOfView:sv]);
                const BOOL better =
                    (bestScanned == nil) ||
                    (containsTarget && !bestContainsTarget) ||
                    (containsTarget == bestContainsTarget &&
                     ((sv.isScrollEnabled && !bestScanned.isScrollEnabled) ||
                      (sv.isScrollEnabled == bestScanned.isScrollEnabled && overflow > bestOverflow + 1.0)));
                if (better) {
                    bestContainsTarget = containsTarget;
                    bestOverflow = overflow;
                    bestScanned = sv;
                }
            }
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    if (bestScanned != nil) return bestScanned;
    return firstAncestor;
}

static UIScrollView * _Nullable RBFindScrollViewInView(UIView * _Nullable root) {
    if (!RBViewIsVisible(root)) return nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur)) continue;
        if ([cur isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)cur;
            if (sv.isScrollEnabled) return sv;
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    return nil;
}

static __kindof UIControl * _Nullable RBFindControlOfClass(Class cls, UIView * _Nullable root) {
    if (!RBViewIsVisible(root)) return nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur)) continue;
        if ([cur isKindOfClass:cls]) {
            UIControl *ctrl = (UIControl *)cur;
            if (ctrl.enabled && ctrl.userInteractionEnabled) {
                return ctrl;
            }
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    return nil;
}

static UISegmentedControl * _Nullable RBFindHeaderSegmentedControl(UIViewController * _Nullable vc,
                                                                   UITableView * _Nullable tableView) {
    if (vc == nil) return nil;
    UIView *titleView = vc.navigationItem.titleView;
    if (titleView != nil) {
        UISegmentedControl *seg = RBFindControlOfClass([UISegmentedControl class], titleView);
        if (seg != nil && seg.numberOfSegments > 1) return seg;
    }
    if (tableView.tableHeaderView != nil) {
        UISegmentedControl *seg = RBFindControlOfClass([UISegmentedControl class], tableView.tableHeaderView);
        if (seg != nil && seg.numberOfSegments > 1) return seg;
    }
    if (vc.isViewLoaded) {
        // Look for a segmented control outside table cells (e.g. top filter bar).
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:vc.view];
        while (queue.count > 0) {
            UIView *cur = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (!RBViewIsVisible(cur)) continue;
            if ([cur isKindOfClass:[UITableViewCell class]]) continue;
            if ([cur isKindOfClass:[UISegmentedControl class]]) {
                UISegmentedControl *seg = (UISegmentedControl *)cur;
                if (seg.enabled && seg.userInteractionEnabled && seg.numberOfSegments > 1) {
                    return seg;
                }
            }
            [queue addObjectsFromArray:cur.subviews];
        }
    }
    return nil;
}

static NSArray<UIControl *> *RBCollectFocusableControlsInView(UIView * _Nullable root) {
    if (!RBViewIsVisible(root)) return @[];
    NSMutableArray<UIControl *> *controls = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur)) continue;
        if ([cur isKindOfClass:[UIButton class]] ||
            [cur isKindOfClass:[UISwitch class]] ||
            [cur isKindOfClass:[UISlider class]] ||
            [cur isKindOfClass:[UISegmentedControl class]]) {
            UIControl *ctrl = (UIControl *)cur;
            if (ctrl.enabled && ctrl.userInteractionEnabled &&
                ctrl.bounds.size.width >= 10.0 && ctrl.bounds.size.height >= 10.0) {
                [controls addObject:ctrl];
                continue;
            }
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    [controls sortUsingComparator:^NSComparisonResult(UIControl *a, UIControl *b) {
        CGRect ra = [a convertRect:a.bounds toView:root];
        CGRect rb = [b convertRect:b.bounds toView:root];
        if (fabs(CGRectGetMidY(ra) - CGRectGetMidY(rb)) > 14.0) {
            return CGRectGetMidY(ra) < CGRectGetMidY(rb) ? NSOrderedAscending : NSOrderedDescending;
        }
        return CGRectGetMidX(ra) < CGRectGetMidX(rb) ? NSOrderedAscending : NSOrderedDescending;
    }];
    return controls;
}

static NSArray<NSIndexPath *> *RBAllIndexPathsInTableView(UITableView *tableView) {
    if (tableView == nil) return @[];
    const NSInteger sections = tableView.numberOfSections;
    if (sections <= 0) return @[];
    NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
    for (NSInteger s = 0; s < sections; ++s) {
        const NSInteger rows = [tableView numberOfRowsInSection:s];
        for (NSInteger r = 0; r < rows; ++r) {
            [paths addObject:[NSIndexPath indexPathForRow:r inSection:s]];
        }
    }
    return paths;
}

static NSArray<UIAlertAction *> *RBOrderedEnabledAlertActions(UIAlertController *alert) {
    if (alert == nil) return @[];
    NSMutableArray<UIAlertAction *> *regular = [NSMutableArray array];
    NSMutableArray<UIAlertAction *> *cancels = [NSMutableArray array];
    for (UIAlertAction *action in alert.actions) {
        if (!action.enabled) continue;
        if (alert.preferredStyle == UIAlertControllerStyleActionSheet &&
            action.style == UIAlertActionStyleCancel) {
            [cancels addObject:action];
        } else {
            [regular addObject:action];
        }
    }
    [regular addObjectsFromArray:cancels];
    return regular;
}

static BOOL RBAdjustSlider(UISlider *slider, NSInteger direction) {
    if (slider == nil || !slider.enabled || direction == 0) return NO;
    IMP baseInc = [UISlider instanceMethodForSelector:@selector(accessibilityIncrement)];
    IMP currInc = [slider methodForSelector:@selector(accessibilityIncrement)];
    if (currInc != baseInc) {
        if (direction > 0) [slider accessibilityIncrement];
        else [slider accessibilityDecrement];
        return YES;
    }
    const float minV = slider.minimumValue;
    const float maxV = slider.maximumValue;
    const float range = maxV - minV;
    if (!(range > 0.0f) || !isfinite(range)) return NO;

    float step = (range <= 20.0f && fabsf(range - roundf(range)) < 1e-4f) ? 1.0f : (range / 20.0f);
    const float before = slider.value;
    float target = fminf(maxV, fmaxf(minV, before + (float)direction * step));
    if (fabsf(target - before) < 1e-6f) return NO;

    slider.value = target;
    [slider sendActionsForControlEvents:UIControlEventValueChanged];
    [slider sendActionsForControlEvents:UIControlEventTouchUpInside];

    // If a custom cell snapped the value back to `before` due to a coarser step, retry with range/10.
    if (fabsf(slider.value - before) < 1e-6f && step < (range / 10.0f)) {
        const float larger = fminf(maxV, fmaxf(minV, before + (float)direction * (range / 10.0f)));
        if (fabsf(larger - before) >= 1e-6f) {
            slider.value = larger;
            [slider sendActionsForControlEvents:UIControlEventValueChanged];
            [slider sendActionsForControlEvents:UIControlEventTouchUpInside];
        }
    }
    return YES;
}

static BOOL RBAdjustSegmentedControl(UISegmentedControl *seg, NSInteger direction, BOOL wrap) {
    if (seg == nil || !seg.enabled || seg.numberOfSegments <= 1 || direction == 0) return NO;
    const NSInteger count = (NSInteger)seg.numberOfSegments;
    NSInteger current = seg.selectedSegmentIndex;
    if (current < 0 || current >= count) current = 0;

    for (NSInteger step = 1; step <= count; ++step) {
        NSInteger candidate = current + direction * step;
        if (wrap) {
            candidate = ((candidate % count) + count) % count;
        } else if (candidate < 0 || candidate >= count) {
            return NO;
        }
        if ([seg isEnabledForSegmentAtIndex:(NSUInteger)candidate]) {
            if (candidate == current) return NO;
            seg.selectedSegmentIndex = candidate;
            [seg sendActionsForControlEvents:UIControlEventValueChanged];
            return YES;
        }
    }
    return NO;
}

static BOOL RBTriggerBarButtonItem(UIBarButtonItem * _Nullable item) {
    if (item == nil || !item.enabled) return NO;
    if (item.target != nil && item.action != NULL) {
        return [UIApplication.sharedApplication sendAction:item.action
                                                        to:item.target
                                                      from:item
                                                  forEvent:nil];
    }
    if ([item.customView isKindOfClass:[UIControl class]]) {
        UIControl *ctrl = (UIControl *)item.customView;
        if (ctrl.enabled) {
            [ctrl sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
    }
    return NO;
}

// =============================================================================
// RBMenuGamepadNavigator Implementation
// =============================================================================

@interface RBMenuGamepadNavigator ()
@property(nonatomic, weak, nullable) UIViewController *menuRoot;
@property(nonatomic, copy, nullable) dispatch_block_t onRequestClose;
@property(nonatomic, strong, nullable) CADisplayLink *displayLink;
@property(nonatomic, strong) UIView *focusView;
@property(nonatomic, strong) NSMapTable<UIViewController *, NSIndexPath *> *tableFocusMap;
@property(nonatomic, strong) NSMapTable<UIViewController *, NSNumber *> *alertFocusMap;
@property(nonatomic, strong) NSMapTable<UIViewController *, NSNumber *> *controlFocusMap;
@property(nonatomic, strong) NSMapTable<UIView *, NSNumber *> *savedAllowsFocusMap;
@property(nonatomic, weak, nullable) UIViewController *lastTargetVC;
@property(nonatomic, assign) CGSize lastTableViewportSize;
@property(nonatomic, strong, nullable) NSIndexPath *pendingScrollIndexPath;
@property(nonatomic, weak, nullable) UITableView *pendingScrollTableView;
@property(nonatomic, assign) CFTimeInterval pendingScrollCheckAfterTimestamp;
@property(nonatomic, assign) CFTimeInterval pendingScrollUntilTimestamp;
@property(nonatomic, assign) BOOL pendingScrollPinTop;
@property(nonatomic, assign) BOOL pendingScrollPinBottom;
@property(nonatomic, assign) BOOL currentActionIsRepeat;
@property(nonatomic, strong, readwrite, nullable) NSIndexPath *focusedIndexPath;
@property(nonatomic, assign, readwrite) NSInteger focusedAlertActionIndex;
@property(nonatomic, assign) BOOL attached;
@property(nonatomic, assign) BOOL hasSeenWindow;
@property(nonatomic, assign) BOOL activatingAlert;
@property(nonatomic, assign) BOOL controllerWasConnected;
@property(nonatomic, assign) CFTimeInterval attachTimestamp;
@property(nonatomic, assign) CFTimeInterval lastTickTimestamp;

// Edge & key-repeat tracking
@property(nonatomic, assign) BOOL prevUp;
@property(nonatomic, assign) BOOL prevDown;
@property(nonatomic, assign) BOOL prevLeft;
@property(nonatomic, assign) BOOL prevRight;
@property(nonatomic, assign) BOOL prevConfirm;
@property(nonatomic, assign) BOOL prevBack;
@property(nonatomic, assign) BOOL prevSecondary;
@property(nonatomic, assign) BOOL prevPagePrev;
@property(nonatomic, assign) BOOL prevPageNext;
@property(nonatomic, assign) RBMenuGamepadAction repeatingAction;
@property(nonatomic, assign) BOOL hasRepeatingAction;
@property(nonatomic, assign) CFTimeInterval nextRepeatTimestamp;
- (nullable UIViewController *)activeTargetViewController;
@end

static BOOL RBAlertShouldFilterGamepadPresses(UIAlertController *alert) {
    RBMenuGamepadNavigator *nav = gRBActiveNavigator;
    if (nav == nil || !nav.attached || gRBInputCaptureSuspensionCount > 0) return NO;
    UIViewController *active = [nav activeTargetViewController];
    return (active == alert || nav.menuRoot == alert);
}

static BOOL RBNavShouldFilterGamepadPresses(UINavigationController *nav) {
    RBMenuGamepadNavigator *ctrl = gRBActiveNavigator;
    if (ctrl == nil || !ctrl.attached || gRBInputCaptureSuspensionCount > 0) return NO;
    UIViewController *active = [ctrl activeTargetViewController];
    return (ctrl.menuRoot == nav || active == nav || active.navigationController == nav);
}

static BOOL RBActiveNavigatorHasGamepad(RBMenuGamepadNavigator * _Nullable nav) {
    if (nav == nil || !nav.attached || gRBInputCaptureSuspensionCount > 0) return NO;
    return nav.controllerWasConnected || (RBConnectedControllers().count > 0);
}

static BOOL RBAlertShouldSuppressNativeFocus(UIAlertController *alert) {
    RBMenuGamepadNavigator *nav = gRBActiveNavigator;
    if (!RBActiveNavigatorHasGamepad(nav)) return NO;
    UIViewController *active = [nav activeTargetViewController];
    return (active == alert || nav.menuRoot == alert);
}

static BOOL RBNavShouldSuppressNativeFocus(UINavigationController *nav) {
    RBMenuGamepadNavigator *ctrl = gRBActiveNavigator;
    if (!RBActiveNavigatorHasGamepad(ctrl)) return NO;
    UIViewController *active = [ctrl activeTargetViewController];
    return (ctrl.menuRoot == nav || active == nav || active.navigationController == nav);
}

@implementation RBMenuGamepadNavigator

+ (void)load {
    [self installAlertActionSupport];
}

+ (void)installAlertActionSupport {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = [UIAlertAction class];
        Method original = class_getClassMethod(cls, @selector(actionWithTitle:style:handler:));
        Method replacement = class_getClassMethod(cls, @selector(rb_gamepadActionWithTitle:style:handler:));
        if (original != NULL && replacement != NULL) {
            method_exchangeImplementations(original, replacement);
        }
        Class alertCls = [UIAlertController class];
        RBSwizzleInstanceMethod(alertCls, @selector(pressesBegan:withEvent:), @selector(rb_gamepadPressesBegan:withEvent:));
        RBSwizzleInstanceMethod(alertCls, @selector(pressesChanged:withEvent:), @selector(rb_gamepadPressesChanged:withEvent:));
        RBSwizzleInstanceMethod(alertCls, @selector(pressesEnded:withEvent:), @selector(rb_gamepadPressesEnded:withEvent:));
        RBSwizzleInstanceMethod(alertCls, @selector(pressesCancelled:withEvent:), @selector(rb_gamepadPressesCancelled:withEvent:));
        RBSwizzleInstanceMethod(alertCls, @selector(shouldUpdateFocusInContext:), @selector(rb_gamepadShouldUpdateFocusInContext:));
        RBSwizzleInstanceMethod(alertCls, @selector(preferredFocusEnvironments), @selector(rb_gamepadPreferredFocusEnvironments));
        Class navCls = [UINavigationController class];
        RBSwizzleInstanceMethod(navCls, @selector(pressesBegan:withEvent:), @selector(rb_navGamepadPressesBegan:withEvent:));
        RBSwizzleInstanceMethod(navCls, @selector(pressesChanged:withEvent:), @selector(rb_navGamepadPressesChanged:withEvent:));
        RBSwizzleInstanceMethod(navCls, @selector(pressesEnded:withEvent:), @selector(rb_navGamepadPressesEnded:withEvent:));
        RBSwizzleInstanceMethod(navCls, @selector(pressesCancelled:withEvent:), @selector(rb_navGamepadPressesCancelled:withEvent:));
        RBSwizzleInstanceMethod(navCls, @selector(shouldUpdateFocusInContext:), @selector(rb_navGamepadShouldUpdateFocusInContext:));
        RBSwizzleInstanceMethod(navCls, @selector(preferredFocusEnvironments), @selector(rb_navGamepadPreferredFocusEnvironments));
    });
}

+ (void)beginInputCaptureSuspension {
    void (^work)(void) = ^{
        gRBInputCaptureSuspensionCount += 1;
        if (gRBActiveNavigator != nil) {
            gRBActiveNavigator.focusView.hidden = YES;
            gRBActiveNavigator.hasRepeatingAction = NO;
            [gRBActiveNavigator restoreSuppressedNativeFocus];
        }
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

+ (void)endInputCaptureSuspension {
    void (^work)(void) = ^{
        if (gRBInputCaptureSuspensionCount > 0) {
            gRBInputCaptureSuspensionCount -= 1;
        }
        if (gRBInputCaptureSuspensionCount == 0 && gRBActiveNavigator != nil) {
            [gRBActiveNavigator captureInitialControllerState];
        }
    };
    if (NSThread.isMainThread) work();
    else dispatch_async(dispatch_get_main_queue(), work);
}

+ (instancetype)attachToMenuRoot:(UIViewController *)menuRoot
                  onRequestClose:(nullable dispatch_block_t)onRequestClose {
    [self installAlertActionSupport];
    if (gRBActiveNavigator != nil) {
        [gRBActiveNavigator detach];
    }
    RBMenuGamepadNavigator *navigator = [[RBMenuGamepadNavigator alloc] initWithMenuRoot:menuRoot
                                                                          onRequestClose:onRequestClose];
    gRBActiveNavigator = navigator;
    [navigator start];
    return navigator;
}

+ (void)detachFromMenuRoot:(nullable UIViewController *)menuRoot {
    if (gRBActiveNavigator == nil) return;
    if (menuRoot == nil || gRBActiveNavigator.menuRoot == menuRoot || gRBActiveNavigator.menuRoot == nil) {
        [gRBActiveNavigator detach];
    }
}

- (instancetype)initWithMenuRoot:(UIViewController *)menuRoot
                  onRequestClose:(nullable dispatch_block_t)onRequestClose {
    self = [super init];
    if (!self) return nil;
    _menuRoot = menuRoot;
    _onRequestClose = [onRequestClose copy];
    _tableFocusMap = [NSMapTable weakToStrongObjectsMapTable];
    _alertFocusMap = [NSMapTable weakToStrongObjectsMapTable];
    _controlFocusMap = [NSMapTable weakToStrongObjectsMapTable];
    _savedAllowsFocusMap = [NSMapTable weakToStrongObjectsMapTable];
    _focusedAlertActionIndex = NSNotFound;

    UIView *ring = [[UIView alloc] initWithFrame:CGRectZero];
    ring.userInteractionEnabled = NO;
    ring.isAccessibilityElement = NO;
    ring.accessibilityIdentifier = @"rewindbox.menu.gamepad.focus";
    UIColor *accent = [UIColor colorWithRed:0.55 green:0.43 blue:1.0 alpha:1.0];
    ring.backgroundColor = [accent colorWithAlphaComponent:0.16];
    ring.layer.borderColor = [accent colorWithAlphaComponent:0.96].CGColor;
    ring.layer.borderWidth = 2.5;
    ring.layer.cornerRadius = 11.0;
    ring.layer.cornerCurve = kCACornerCurveContinuous;
    ring.layer.maskedCorners = kRBAllCornersMask;
    ring.layer.zPosition = 0.0;
    ring.hidden = YES;
    _focusView = ring;
    return self;
}

- (void)dealloc {
    [self restoreSuppressedNativeFocus];
    [_displayLink invalidate];
    _displayLink = nil;
    [_focusView removeFromSuperview];
}

- (void)restoreSuppressedNativeFocus {
    if (@available(iOS 15.0, *)) {
        for (UIView *view in self.savedAllowsFocusMap) {
            NSNumber *saved = [self.savedAllowsFocusMap objectForKey:view];
            if (saved == nil) continue;
            if ([view isKindOfClass:[UICollectionView class]]) {
                ((UICollectionView *)view).allowsFocus = saved.boolValue;
            } else if ([view isKindOfClass:[UITableView class]]) {
                ((UITableView *)view).allowsFocus = saved.boolValue;
            }
        }
    }
    [self.savedAllowsFocusMap removeAllObjects];
}

- (void)suppressNativeFocusInViewController:(UIViewController *)vc {
    if (vc == nil || !vc.isViewLoaded || !RBActiveNavigatorHasGamepad(self)) return;
    UIView *root = vc.view;
    const BOOL isAlert = [vc isKindOfClass:[UIAlertController class]];
    NSMutableArray<UIView *> *roots = [NSMutableArray arrayWithObject:root];
    if (isAlert && root.superview != nil && root.superview != root.window) {
        [roots addObject:root.superview];
    }
    for (UIView *scanRoot in roots) {
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:scanRoot];
        while (queue.count > 0) {
            UIView *cur = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (cur == self.focusView) continue;
            if (@available(iOS 15.0, *)) {
                if ([cur isKindOfClass:[UICollectionView class]]) {
                    UICollectionView *cv = (UICollectionView *)cur;
                    if (cv.allowsFocus) {
                        if ([self.savedAllowsFocusMap objectForKey:cv] == nil) {
                            [self.savedAllowsFocusMap setObject:@(YES) forKey:cv];
                        }
                        cv.allowsFocus = NO;
                    }
                } else if ([cur isKindOfClass:[UITableView class]]) {
                    UITableView *tv = (UITableView *)cur;
                    if (tv.allowsFocus) {
                        if ([self.savedAllowsFocusMap objectForKey:tv] == nil) {
                            [self.savedAllowsFocusMap setObject:@(YES) forKey:tv];
                        }
                        tv.allowsFocus = NO;
                    }
                }
                if (isAlert) {
                    if (cur.focusEffect != nil) {
                        cur.focusEffect = nil;
                    }
                    if ([cur isKindOfClass:[UIControl class]]) {
                        UIControl *ctrl = (UIControl *)cur;
                        if (ctrl.highlighted) {
                            ctrl.highlighted = NO;
                        }
                    }
                }
            }
            [queue addObjectsFromArray:cur.subviews];
        }
    }
    if (root.window != nil) {
        UIFocusSystem *fs = [UIFocusSystem focusSystemForEnvironment:vc];
        if (fs != nil && [fs.focusedItem isKindOfClass:[UIView class]]) {
            UIView *focusedView = (UIView *)fs.focusedItem;
            BOOL insideManaged = [focusedView isDescendantOfView:root] ||
                (isAlert && root.superview != nil && root.superview != root.window &&
                 [focusedView isDescendantOfView:root.superview]);
            if (insideManaged) {
                [fs requestFocusUpdateToEnvironment:vc];
                [fs updateFocusIfNeeded];
            }
        }
    }
}

- (void)captureInitialControllerState {
    RBGamepadInputSnapshot snap = RBPollAllControllers();
    self.controllerWasConnected = snap.hasController;
    self.prevUp = snap.up;
    self.prevDown = snap.down;
    self.prevLeft = snap.left;
    self.prevRight = snap.right;
    self.prevConfirm = snap.confirm;
    self.prevBack = snap.back;
    self.prevSecondary = snap.secondary;
    self.prevPagePrev = snap.pagePrev;
    self.prevPageNext = snap.pageNext;
    self.hasRepeatingAction = NO;
}

- (void)start {
    self.attached = YES;
    self.attachTimestamp = CACurrentMediaTime();
    self.lastTickTimestamp = self.attachTimestamp;
    self.hasSeenWindow = (self.menuRoot.viewIfLoaded.window != nil);
    [self captureInitialControllerState];

    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    self.displayLink = link;

    [self syncFocusForActiveTargetShowingRing:self.controllerWasConnected];
}

- (void)detach {
    if (!self.attached) return;
    self.attached = NO;
    [self restoreSuppressedNativeFocus];
    [self.displayLink invalidate];
    self.displayLink = nil;
    [self.focusView removeFromSuperview];
    self.focusView.hidden = YES;
    self.focusedIndexPath = nil;
    self.focusedAlertActionIndex = NSNotFound;
    self.pendingScrollIndexPath = nil;
    self.pendingScrollTableView = nil;
    self.pendingScrollCheckAfterTimestamp = 0.0;
    self.pendingScrollUntilTimestamp = 0.0;
    self.currentActionIsRepeat = NO;
    if (gRBActiveNavigator == self) {
        gRBActiveNavigator = nil;
    }
}

// =============================================================================
// Active Target Resolution
// =============================================================================

- (nullable UIViewController *)activeTargetViewController {
    UIViewController *root = self.menuRoot;
    if (root == nil) return nil;

    UIViewController *cur = root;
    NSUInteger guard = 0;
    while (cur.presentedViewController != nil && !cur.presentedViewController.isBeingDismissed && guard < 16) {
        cur = cur.presentedViewController;
        ++guard;
    }
    guard = 0;
    while (guard < 8) {
        if ([cur isKindOfClass:[UINavigationController class]]) {
            UIViewController *top = ((UINavigationController *)cur).topViewController;
            if (top == nil || top == cur) break;
            cur = top;
        } else if ([cur isKindOfClass:[UITabBarController class]]) {
            UIViewController *sel = ((UITabBarController *)cur).selectedViewController;
            if (sel == nil || sel == cur) break;
            cur = sel;
        } else {
            break;
        }
        ++guard;
    }
    return cur;
}

// =============================================================================
// 60 Hz Polling Loop
// =============================================================================

- (void)tick:(CADisplayLink *)link {
    if (!self.attached) return;

    UIViewController *root = self.menuRoot;
    if (root == nil) {
        [self detach];
        return;
    }

    const CFTimeInterval now = CACurrentMediaTime();
    const CFTimeInterval dt = MIN(MAX(now - self.lastTickTimestamp, 0.0), 0.1);
    self.lastTickTimestamp = now;

    const BOOL inWindow = (root.viewIfLoaded.window != nil);
    if (inWindow) {
        self.hasSeenWindow = YES;
    } else if (self.hasSeenWindow && !root.isBeingPresented) {
        [self detach];
        return;
    } else if (!self.hasSeenWindow && !root.isBeingPresented &&
               root.presentingViewController == nil &&
               (now - self.attachTimestamp) > kRBWindowGraceSeconds) {
        [self detach];
        return;
    }

    if (gRBInputCaptureSuspensionCount > 0) {
        self.focusView.hidden = YES;
        self.hasRepeatingAction = NO;
        return;
    }

    RBGamepadInputSnapshot snap = RBPollAllControllers();
    self.controllerWasConnected = snap.hasController;

    if (!snap.hasController) {
        self.focusView.hidden = YES;
        [self restoreSuppressedNativeFocus];
        self.prevUp = self.prevDown = self.prevLeft = self.prevRight = NO;
        self.prevConfirm = self.prevBack = self.prevSecondary = NO;
        self.prevPagePrev = self.prevPageNext = NO;
        self.hasRepeatingAction = NO;
        return;
    }

    // Detect fresh button edges.
    const BOOL upEdge = snap.up && !self.prevUp;
    const BOOL downEdge = snap.down && !self.prevDown;
    const BOOL leftEdge = snap.left && !self.prevLeft;
    const BOOL rightEdge = snap.right && !self.prevRight;
    const BOOL confirmEdge = snap.confirm && !self.prevConfirm;
    const BOOL backEdge = snap.back && !self.prevBack;
    const BOOL secondaryEdge = snap.secondary && !self.prevSecondary;
    const BOOL pagePrevEdge = snap.pagePrev && !self.prevPagePrev;
    const BOOL pageNextEdge = snap.pageNext && !self.prevPageNext;

    self.prevUp = snap.up;
    self.prevDown = snap.down;
    self.prevLeft = snap.left;
    self.prevRight = snap.right;
    self.prevConfirm = snap.confirm;
    self.prevBack = snap.back;
    self.prevSecondary = snap.secondary;
    self.prevPagePrev = snap.pagePrev;
    self.prevPageNext = snap.pageNext;

    // Directional key-repeat state machine.
    BOOL repeatFired = NO;
    RBMenuGamepadAction repeatAction = RBMenuGamepadActionDown;
    if (upEdge) {
        self.hasRepeatingAction = YES;
        self.repeatingAction = RBMenuGamepadActionUp;
        self.nextRepeatTimestamp = now + kRBRepeatInitialDelay;
    } else if (downEdge) {
        self.hasRepeatingAction = YES;
        self.repeatingAction = RBMenuGamepadActionDown;
        self.nextRepeatTimestamp = now + kRBRepeatInitialDelay;
    } else if (leftEdge) {
        self.hasRepeatingAction = YES;
        self.repeatingAction = RBMenuGamepadActionLeft;
        self.nextRepeatTimestamp = now + kRBRepeatInitialDelay;
    } else if (rightEdge) {
        self.hasRepeatingAction = YES;
        self.repeatingAction = RBMenuGamepadActionRight;
        self.nextRepeatTimestamp = now + kRBRepeatInitialDelay;
    } else if (self.hasRepeatingAction) {
        const BOOL stillHeld =
            (self.repeatingAction == RBMenuGamepadActionUp && snap.up) ||
            (self.repeatingAction == RBMenuGamepadActionDown && snap.down) ||
            (self.repeatingAction == RBMenuGamepadActionLeft && snap.left) ||
            (self.repeatingAction == RBMenuGamepadActionRight && snap.right);
        if (!stillHeld) {
            self.hasRepeatingAction = NO;
        } else if (now >= self.nextRepeatTimestamp) {
            repeatFired = YES;
            repeatAction = self.repeatingAction;
            self.nextRepeatTimestamp = now + kRBRepeatInterval;
        }
    }

    self.currentActionIsRepeat = NO;
    if (backEdge) {
        [self performAction:RBMenuGamepadActionBack];
    } else if (confirmEdge) {
        [self performAction:RBMenuGamepadActionConfirm];
    } else if (secondaryEdge) {
        [self performAction:RBMenuGamepadActionSecondary];
    } else if (pagePrevEdge) {
        [self performAction:RBMenuGamepadActionPagePrevious];
    } else if (pageNextEdge) {
        [self performAction:RBMenuGamepadActionPageNext];
    } else if (upEdge) {
        [self performAction:RBMenuGamepadActionUp];
    } else if (downEdge) {
        [self performAction:RBMenuGamepadActionDown];
    } else if (leftEdge) {
        [self performAction:RBMenuGamepadActionLeft];
    } else if (rightEdge) {
        [self performAction:RBMenuGamepadActionRight];
    } else if (repeatFired) {
        self.currentActionIsRepeat = YES;
        [self performAction:repeatAction];
        self.currentActionIsRepeat = NO;
    }

    // Smooth right-stick vertical scrolling on tables / scroll views.
    if (fabsf(snap.rightStickY) > kRBRightStickDeadzone && dt > 0.0) {
        [self applyRightStickScroll:snap.rightStickY deltaTime:dt];
    }

    if (self.attached) {
        [self syncFocusForActiveTargetShowingRing:YES];
    }
}

- (void)applyRightStickScroll:(float)rightStickY deltaTime:(CFTimeInterval)dt {
    UIViewController *target = [self activeTargetViewController];
    if (target == nil) return;
    UIScrollView *scrollView = nil;
    if ([target isKindOfClass:[UIAlertController class]]) {
        scrollView = RBFindScrollableAlertScrollView(nil, (UIAlertController *)target);
    } else {
        scrollView = RBFindTableViewInViewController(target) ?: RBFindScrollViewInView(target.viewIfLoaded);
    }
    if (scrollView == nil) return;

    const CGFloat minOffsetY = -scrollView.adjustedContentInset.top;
    const CGFloat maxOffsetY = MAX(minOffsetY,
                                   scrollView.contentSize.height - scrollView.bounds.size.height +
                                   scrollView.adjustedContentInset.bottom);
    if (maxOffsetY <= minOffsetY + 1.0) return;

    // Positive stick Y is upward -> scroll content up (decrease contentOffset.y).
    self.pendingScrollIndexPath = nil;
    self.pendingScrollTableView = nil;
    self.pendingScrollUntilTimestamp = 0.0;
    const CGFloat delta = (CGFloat)(-rightStickY) * 560.0 * (CGFloat)dt;
    CGPoint offset = scrollView.contentOffset;
    offset.y = MIN(maxOffsetY, MAX(minOffsetY, offset.y + delta));
    [scrollView setContentOffset:offset animated:NO];
}

// =============================================================================
// Focus Synchronization & Highlight Rendering
// =============================================================================

- (void)syncFocusForActiveTargetShowingRing:(BOOL)showRing {
    UIViewController *target = [self activeTargetViewController];
    if (target == nil || !target.isViewLoaded) {
        self.focusView.hidden = YES;
        self.focusedIndexPath = nil;
        self.focusedAlertActionIndex = NSNotFound;
        return;
    }

    if (self.lastTargetVC != target) {
        self.lastTargetVC = target;
        self.activatingAlert = NO;
        self.pendingScrollIndexPath = nil;
        self.pendingScrollTableView = nil;
        self.pendingScrollUntilTimestamp = 0.0;
    }

    UIViewController *root = self.menuRoot;
    if (root != nil && ![root isKindOfClass:[UIAlertController class]]) {
        RBStripMenuPressRecognizersInView(root.viewIfLoaded);
        RBStripMenuPressRecognizersInView(root.viewIfLoaded.superview);
        RBStripMenuPressRecognizersInView(root.presentationController.containerView);
    }
    if (target.navigationController != nil) {
        RBStripMenuPressRecognizersInView(target.navigationController.viewIfLoaded);
        RBStripMenuPressRecognizersInView(target.navigationController.presentationController.containerView);
    }

    if ([target isKindOfClass:[UIAlertController class]]) {
        self.focusedIndexPath = nil;
        [self syncFocusForAlert:(UIAlertController *)target showRing:showRing];
        return;
    }

    self.focusedAlertActionIndex = NSNotFound;

    UITableView *tableView = RBFindTableViewInViewController(target);
    if (tableView != nil) {
        [self syncFocusForTableView:tableView inViewController:target showRing:showRing];
        return;
    }

    self.focusedIndexPath = nil;
    [self syncFocusForGenericViewController:target showRing:showRing];
}

- (void)syncFocusForTableView:(UITableView *)tableView
             inViewController:(UIViewController *)vc
                     showRing:(BOOL)showRing {
    NSArray<NSIndexPath *> *paths = RBAllIndexPathsInTableView(tableView);
    if (paths.count == 0) {
        self.focusedIndexPath = nil;
        self.focusView.hidden = YES;
        return;
    }

    NSIndexPath *focused = [self.tableFocusMap objectForKey:vc];
    if (focused == nil || ![paths containsObject:focused]) {
        // Clamp near previous section/row if table reloaded with fewer rows.
        if (focused != nil) {
            NSIndexPath *fallback = paths.lastObject;
            for (NSIndexPath *candidate in paths) {
                if (candidate.section > focused.section ||
                    (candidate.section == focused.section && candidate.row >= focused.row)) {
                    fallback = candidate;
                    break;
                }
            }
            focused = fallback;
        } else {
            focused = paths.firstObject;
        }
        [self.tableFocusMap setObject:focused forKey:vc];
    }
    self.focusedIndexPath = focused;

    // On foldable devices (e.g. iPhone Duo), folding or unfolding while an
    // in-game menu is open changes tableView.bounds dynamically. Force a layout
    // pass and re-scroll so the focused cell and highlight ring snap cleanly.
    const CGSize viewportSize = tableView.bounds.size;
    if (viewportSize.width > 1.0 && viewportSize.height > 1.0 &&
        !CGSizeEqualToSize(viewportSize, self.lastTableViewportSize)) {
        const BOOL hadPreviousSize =
            (self.lastTableViewportSize.width > 1.0 && self.lastTableViewportSize.height > 1.0);
        self.lastTableViewportSize = viewportSize;
        if (hadPreviousSize) {
            [tableView layoutIfNeeded];
            [tableView scrollToRowAtIndexPath:focused
                             atScrollPosition:UITableViewScrollPositionNone
                                     animated:NO];
            [tableView layoutIfNeeded];
            [self adjustTableOffsetToRevealIndexPath:focused
                                         inTableView:tableView
                                    inViewController:vc
                                              pinTop:[focused isEqual:paths.firstObject]
                                           pinBottom:[focused isEqual:paths.lastObject]
                                            animated:NO];
        }
    }

    // Settle self-sizing table drift after a gamepad jump/scroll (e.g. wrapping
    // from row 0 directly to the last row "Quitter le jeu" where multi-line
    // footers expand contentSize after the initial jump). Never fight a manual
    // finger drag or deceleration flick.
    if (tableView.isTracking || tableView.isDragging || tableView.isDecelerating) {
        self.pendingScrollIndexPath = nil;
        self.pendingScrollTableView = nil;
        self.pendingScrollUntilTimestamp = 0.0;
    } else if (self.pendingScrollTableView == tableView &&
               self.pendingScrollIndexPath != nil &&
               [self.pendingScrollIndexPath isEqual:focused]) {
        const CFTimeInterval now = CACurrentMediaTime();
        if (now > self.pendingScrollUntilTimestamp) {
            self.pendingScrollIndexPath = nil;
            self.pendingScrollTableView = nil;
            self.pendingScrollUntilTimestamp = 0.0;
        } else if (now >= self.pendingScrollCheckAfterTimestamp && RBIndexPathIsValidInTableView(tableView, focused)) {
            if ([tableView cellForRowAtIndexPath:focused] == nil) {
                UITableViewScrollPosition pos = UITableViewScrollPositionMiddle;
                if (self.pendingScrollPinBottom) pos = UITableViewScrollPositionBottom;
                else if (self.pendingScrollPinTop) pos = UITableViewScrollPositionTop;
                [tableView scrollToRowAtIndexPath:focused atScrollPosition:pos animated:NO];
                [tableView layoutIfNeeded];
            }
            [self adjustTableOffsetToRevealIndexPath:focused
                                         inTableView:tableView
                                    inViewController:vc
                                              pinTop:self.pendingScrollPinTop
                                           pinBottom:self.pendingScrollPinBottom
                                            animated:NO];
        }
    }

    if (!showRing) {
        self.focusView.hidden = YES;
        return;
    }

    [self suppressNativeFocusInViewController:vc];
    if (vc.navigationController != nil) {
        [self suppressNativeFocusInViewController:vc.navigationController];
    }

    UITableViewCell *cell = [tableView cellForRowAtIndexPath:focused];
    if (cell == nil) {
        self.focusView.hidden = YES;
        return;
    }

    // Convert from the cell's own coordinate space into tableView's coordinate space:
    // on iOS 18/26 InsetGrouped tables (especially in landscape with Dynamic Island /
    // safe-area margins), cell.superview is an internal inset wrapper view whose origin.x
    // is shifted, so raw cell.frame.origin.x reads as 0 instead of the card's real X.
    CGRect targetFrame = [cell convertRect:cell.bounds toView:tableView];
    if (cell.backgroundView != nil &&
        cell.backgroundView.bounds.size.width > 20.0 &&
        cell.backgroundView.bounds.size.height > 20.0 &&
        cell.backgroundView.bounds.size.width < cell.bounds.size.width - 2.0) {
        targetFrame = [cell.backgroundView convertRect:cell.backgroundView.bounds toView:tableView];
    }
    targetFrame = CGRectInset(targetFrame, 0.5, 0.5);

    if (CGRectIsEmpty(targetFrame) || targetFrame.size.width < 10.0 || targetFrame.size.height < 10.0) {
        self.focusView.hidden = YES;
        return;
    }

    // Hide the focus ring if the cell is mostly occluded behind the translucent
    // navigation bar or off-screen below the safe viewport (e.g. after manual scroll).
    CGFloat topInset = 0.0;
    CGFloat bottomInset = 0.0;
    RBSafeVerticalInsetsForTableView(tableView, vc, &topInset, &bottomInset);
    const CGFloat cellTopInViewport = CGRectGetMinY(targetFrame) - tableView.contentOffset.y;
    const CGFloat cellBottomInViewport = CGRectGetMaxY(targetFrame) - tableView.contentOffset.y;
    const CGFloat visibleOverlap =
        MIN(cellBottomInViewport, tableView.bounds.size.height - bottomInset) -
        MAX(cellTopInViewport, topInset);
    const CGFloat minVisibleRequired = MIN(targetFrame.size.height * 0.45, 36.0);
    if (visibleOverlap < minVisibleRequired) {
        self.focusView.hidden = YES;
        return;
    }

    CGFloat detectedRadius = RBDetectCornerRadiusInView(cell.backgroundView, targetFrame);
    if (detectedRadius <= 0.5) {
        detectedRadius = RBDetectCornerRadiusInView(cell, targetFrame);
    }

    CACornerMask maskedCorners = kRBAllCornersMask;
    CGFloat radius = (detectedRadius > 0.5) ? detectedRadius : 10.0;
    if (tableView.style == UITableViewStyleInsetGrouped) {
        const NSInteger rowsInSection = [tableView numberOfRowsInSection:focused.section];
        const BOOL isFirstInSection = (focused.row == 0);
        const BOOL isLastInSection = (focused.row >= rowsInSection - 1);
        CGFloat cardRadius = detectedRadius;
        if (cardRadius <= 0.5) {
            if (@available(iOS 26.0, *)) {
                cardRadius = MIN(26.0, targetFrame.size.height * 0.5);
            } else {
                cardRadius = 10.0;
            }
        }
        if (isFirstInSection && isLastInSection) {
            maskedCorners = kRBAllCornersMask;
            radius = cardRadius;
        } else if (isFirstInSection) {
            maskedCorners = (kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner);
            radius = cardRadius;
        } else if (isLastInSection) {
            maskedCorners = (kCALayerMinXMaxYCorner | kCALayerMaxXMaxYCorner);
            radius = cardRadius;
        } else {
            maskedCorners = kRBAllCornersMask;
            radius = 0.0;
        }
    }
    radius = MIN(radius, MIN(targetFrame.size.width, targetFrame.size.height) * 0.5);

    if (self.focusView.superview != tableView) {
        [self.focusView removeFromSuperview];
        [tableView addSubview:self.focusView];
    }
    self.focusView.frame = targetFrame;
    self.focusView.layer.cornerRadius = radius;
    self.focusView.layer.cornerCurve = kCACornerCurveContinuous;
    self.focusView.layer.maskedCorners = maskedCorners;
    self.focusView.hidden = NO;
    [tableView bringSubviewToFront:self.focusView];
}

- (nullable UILabel *)findPrimaryLabelInAlert:(UIAlertController *)alert
                                     forTitle:(NSString *)title {
    if (alert == nil || !alert.isViewLoaded || title.length == 0) return nil;
    UIView *root = alert.view;
    NSMutableArray<UILabel *> *matches = [NSMutableArray array];
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count > 0) {
        UIView *cur = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur) || cur == self.focusView) continue;
        if ([cur isKindOfClass:[UILabel class]]) {
            UILabel *label = (UILabel *)cur;
            if ([label.text isEqualToString:title]) {
                [matches addObject:label];
            }
        }
        [queue addObjectsFromArray:cur.subviews];
    }
    if (matches.count == 0) return nil;

    // Sort top-to-bottom in alert.view coordinates; if title/message matches action text,
    // the action button label always sits below the header label.
    [matches sortUsingComparator:^NSComparisonResult(UILabel *a, UILabel *b) {
        const CGFloat ya = CGRectGetMidY([a convertRect:a.bounds toView:root]);
        const CGFloat yb = CGRectGetMidY([b convertRect:b.bounds toView:root]);
        if (ya < yb) return NSOrderedAscending;
        if (ya > yb) return NSOrderedDescending;
        return NSOrderedSame;
    }];
    return matches.lastObject;
}

- (nullable UIView *)findActionContainerViewInAlert:(UIAlertController *)alert
                                          forAction:(UIAlertAction *)action
                                      outScrollView:(UIScrollView * _Nullable * _Nullable)outScrollView {
    if (alert == nil || !alert.isViewLoaded || action.title.length == 0) return nil;
    UIView *root = alert.view;
    UILabel *chosenLabel = [self findPrimaryLabelInAlert:alert forTitle:action.title];
    if (chosenLabel == nil) return nil;

    // Collect every label belonging to OTHER actions or the alert header/message so
    // the upward walk NEVER climbs into a shared horizontal button row container
    // (e.g. the 2-button "Annuler | Quitter le jeu" row on iOS 26 alerts).
    // Ignore duplicate vibrancy/shadow labels with identical text at the same spot.
    const CGRect chosenInRoot = [chosenLabel convertRect:chosenLabel.bounds toView:root];
    NSMutableArray<UILabel *> *forbiddenLabels = [NSMutableArray array];
    NSMutableArray<UIView *> *scan = [NSMutableArray arrayWithObject:root];
    while (scan.count > 0) {
        UIView *cur = scan.firstObject;
        [scan removeObjectAtIndex:0];
        if (!RBViewIsVisible(cur) || cur == self.focusView) continue;
        if ([cur isKindOfClass:[UILabel class]]) {
            UILabel *lbl = (UILabel *)cur;
            if (lbl != chosenLabel && lbl.text.length > 0) {
                if (![lbl.text isEqualToString:action.title]) {
                    [forbiddenLabels addObject:lbl];
                } else {
                    const CGRect lblInRoot = [lbl convertRect:lbl.bounds toView:root];
                    const CGFloat dx = fabs(CGRectGetMidX(lblInRoot) - CGRectGetMidX(chosenInRoot));
                    const CGFloat dy = fabs(CGRectGetMidY(lblInRoot) - CGRectGetMidY(chosenInRoot));
                    if (dx > 20.0 || dy > 20.0) {
                        [forbiddenLabels addObject:lbl];
                    }
                }
            }
        }
        [scan addObjectsFromArray:cur.subviews];
    }

    // Walk upward from the label to find the exclusive button container for this action.
    UIView *best = chosenLabel;
    UIView *cursor = chosenLabel.superview;
    BOOL hitSharedContainer = NO;
    while (cursor != nil && cursor != root) {
        if (!hitSharedContainer) {
            for (UILabel *other in forbiddenLabels) {
                if ([other isDescendantOfView:cursor]) {
                    hitSharedContainer = YES;
                    break;
                }
            }
        }
        if (!hitSharedContainer) {
            const CGSize sz = cursor.bounds.size;
            if (sz.height >= 28.0 && sz.height <= 90.0 && sz.width >= 44.0 &&
                sz.width <= root.bounds.size.width + 2.0 &&
                ![cursor isKindOfClass:[UIScrollView class]]) {
                best = cursor;
            }
        }
        cursor = cursor.superview;
    }
    if (outScrollView != NULL) {
        *outScrollView = RBFindScrollableAlertScrollView(best, alert);
    }
    return best;
}

- (NSArray<UIAlertAction *> *)navigableActionsForAlert:(UIAlertController *)alert {
    NSArray<UIAlertAction *> *ordered = RBOrderedEnabledAlertActions(alert);
    if (ordered.count <= 1 ||
        alert.preferredStyle != UIAlertControllerStyleActionSheet ||
        !alert.isViewLoaded ||
        alert.view.window == nil ||
        alert.popoverPresentationController == nil) {
        return ordered;
    }
    // In popover ActionSheets on iOS, UIKit intentionally omits the UIAlertActionStyleCancel
    // button view (tapping outside or pressing B cancels). Drop unrendered cancel actions
    // from Up/Down focus cycling so wrapping Up from row 0 lands directly on the bottom
    // visible action (e.g. "Close game") instead of an invisible ghost slot.
    BOOL hasRenderedNonCancel = NO;
    for (UIAlertAction *candidate in ordered) {
        if (candidate.style != UIAlertActionStyleCancel &&
            [self findPrimaryLabelInAlert:alert forTitle:candidate.title] != nil) {
            hasRenderedNonCancel = YES;
            break;
        }
    }
    if (!hasRenderedNonCancel) return ordered;
    NSMutableArray<UIAlertAction *> *visible = [NSMutableArray arrayWithCapacity:ordered.count];
    for (UIAlertAction *candidate in ordered) {
        if (candidate.style == UIAlertActionStyleCancel &&
            [self findPrimaryLabelInAlert:alert forTitle:candidate.title] == nil) {
            continue;
        }
        [visible addObject:candidate];
    }
    return visible.count > 0 ? visible : ordered;
}

- (void)syncFocusForAlert:(UIAlertController *)alert showRing:(BOOL)showRing {
    RBStripMenuPressRecognizersInView(alert.viewIfLoaded);
    RBStripMenuPressRecognizersInView(alert.viewIfLoaded.superview);
    RBStripMenuPressRecognizersInView(alert.presentationController.containerView);
    NSArray<UIAlertAction *> *actions = [self navigableActionsForAlert:alert];
    if (actions.count == 0) {
        self.focusedAlertActionIndex = NSNotFound;
        self.focusView.hidden = YES;
        return;
    }

    NSNumber *stored = [self.alertFocusMap objectForKey:alert];
    NSInteger idx = stored != nil ? stored.integerValue : NSNotFound;
    if (idx == NSNotFound || idx < 0 || idx >= (NSInteger)actions.count) {
        idx = 0;
        if (alert.preferredAction != nil) {
            NSUInteger prefIdx = [actions indexOfObject:alert.preferredAction];
            if (prefIdx != NSNotFound) idx = (NSInteger)prefIdx;
        }
        [self.alertFocusMap setObject:@(idx) forKey:alert];
    }
    self.focusedAlertActionIndex = idx;

    UIAlertAction *focusedAction = actions[(NSUInteger)idx];
    if (alert.preferredStyle == UIAlertControllerStyleAlert && alert.preferredAction != focusedAction) {
        alert.preferredAction = focusedAction;
    }

    if (!showRing) {
        self.focusView.hidden = YES;
        return;
    }

    [self suppressNativeFocusInViewController:alert];

    UIScrollView *scrollView = nil;
    UIView *container = [self findActionContainerViewInAlert:alert
                                                   forAction:focusedAction
                                               outScrollView:&scrollView];
    if (container == nil) {
        self.focusView.hidden = YES;
        return;
    }

    UIView *host = (scrollView != nil && [container isDescendantOfView:scrollView]) ? scrollView : alert.view;
    CGRect rect = [container convertRect:container.bounds toView:host];
    if ([container isKindOfClass:[UILabel class]]) {
        rect = CGRectInset(rect, -14.0, -8.0);
    } else {
        rect = CGRectInset(rect, 0.5, 0.5);
    }
    if (CGRectIsEmpty(rect) || rect.size.width < 10.0 || rect.size.height < 10.0) {
        self.focusView.hidden = YES;
        return;
    }

    CGFloat radius = RBDetectCornerRadiusInView(container, rect);
    if (radius <= 0.5) {
        if (@available(iOS 26.0, *)) {
            radius = (rect.size.height <= 64.0) ? (rect.size.height * 0.5) : 14.0;
        } else {
            radius = 11.0;
        }
    }
    radius = MIN(radius, MIN(rect.size.width, rect.size.height) * 0.5);

    if (self.focusView.superview != host) {
        [self.focusView removeFromSuperview];
        [host addSubview:self.focusView];
    }
    self.focusView.frame = rect;
    self.focusView.layer.cornerRadius = radius;
    self.focusView.layer.cornerCurve = kCACornerCurveContinuous;
    self.focusView.layer.maskedCorners = kRBAllCornersMask;
    self.focusView.hidden = NO;
    [host bringSubviewToFront:self.focusView];
}

- (void)syncFocusForGenericViewController:(UIViewController *)vc showRing:(BOOL)showRing {
    NSArray<UIControl *> *controls = RBCollectFocusableControlsInView(vc.viewIfLoaded);
    if (controls.count == 0) {
        self.focusView.hidden = YES;
        return;
    }
    NSNumber *stored = [self.controlFocusMap objectForKey:vc];
    NSInteger idx = stored != nil ? stored.integerValue : 0;
    if (idx < 0 || idx >= (NSInteger)controls.count) {
        idx = 0;
        [self.controlFocusMap setObject:@(idx) forKey:vc];
    }
    if (!showRing) {
        self.focusView.hidden = YES;
        return;
    }
    UIControl *ctrl = controls[(NSUInteger)idx];
    CGRect frame = CGRectInset([ctrl convertRect:ctrl.bounds toView:vc.view], -3.0, -3.0);
    if (self.focusView.superview != vc.view) {
        [self.focusView removeFromSuperview];
        [vc.view addSubview:self.focusView];
    }
    self.focusView.frame = frame;
    self.focusView.layer.cornerRadius = MAX(8.0, ctrl.layer.cornerRadius + 2.0);
    self.focusView.layer.cornerCurve = kCACornerCurveContinuous;
    self.focusView.layer.maskedCorners = kRBAllCornersMask;
    self.focusView.hidden = NO;
    [vc.view bringSubviewToFront:self.focusView];
}

// =============================================================================
// Discrete Action Dispatch
// =============================================================================

- (BOOL)performAction:(RBMenuGamepadAction)action {
    if (gRBInputCaptureSuspensionCount > 0) return NO;
    UIViewController *target = [self activeTargetViewController];
    if (target == nil) return NO;

    if ([target isKindOfClass:[UIAlertController class]]) {
        return [self handleAction:action onAlert:(UIAlertController *)target];
    }

    UITableView *tableView = RBFindTableViewInViewController(target);
    if (tableView != nil) {
        return [self handleAction:action onTableView:tableView inViewController:target];
    }

    return [self handleAction:action onGenericViewController:target];
}

#pragma mark - UIAlertController Navigation

- (BOOL)handleAction:(RBMenuGamepadAction)action onAlert:(UIAlertController *)alert {
    if (self.activatingAlert) return NO;
    NSArray<UIAlertAction *> *actions = [self navigableActionsForAlert:alert];

    if (action == RBMenuGamepadActionBack) {
        UIAlertAction *cancel = nil;
        for (UIAlertAction *candidate in alert.actions) {
            if (candidate.enabled && candidate.style == UIAlertActionStyleCancel) {
                cancel = candidate;
                break;
            }
        }
        if (cancel == nil && actions.count == 1) {
            cancel = actions.firstObject;
        }
        [self invokeAlertAction:cancel onAlert:alert];
        return YES;
    }

    if (actions.count == 0) return NO;

    [self syncFocusForAlert:alert showRing:self.controllerWasConnected];
    NSInteger idx = self.focusedAlertActionIndex;
    if (idx == NSNotFound || idx < 0 || idx >= (NSInteger)actions.count) idx = 0;

    if (action == RBMenuGamepadActionUp || action == RBMenuGamepadActionLeft ||
        action == RBMenuGamepadActionPagePrevious) {
        const NSInteger prevIdx = idx;
        idx = (idx - 1 + (NSInteger)actions.count) % (NSInteger)actions.count;
        const BOOL wrapped = (idx > prevIdx);
        [self.alertFocusMap setObject:@(idx) forKey:alert];
        self.focusedAlertActionIndex = idx;
        [self scrollFocusedAlertActionVisible:alert
                                       action:actions[(NSUInteger)idx]
                                      atIndex:idx
                                   totalCount:(NSInteger)actions.count
                                    largeJump:wrapped];
        [self syncFocusForAlert:alert showRing:self.controllerWasConnected];
        return YES;
    }

    if (action == RBMenuGamepadActionDown || action == RBMenuGamepadActionRight ||
        action == RBMenuGamepadActionPageNext) {
        const NSInteger prevIdx = idx;
        idx = (idx + 1) % (NSInteger)actions.count;
        const BOOL wrapped = (idx < prevIdx);
        [self.alertFocusMap setObject:@(idx) forKey:alert];
        self.focusedAlertActionIndex = idx;
        [self scrollFocusedAlertActionVisible:alert
                                       action:actions[(NSUInteger)idx]
                                      atIndex:idx
                                   totalCount:(NSInteger)actions.count
                                    largeJump:wrapped];
        [self syncFocusForAlert:alert showRing:self.controllerWasConnected];
        return YES;
    }

    if (action == RBMenuGamepadActionConfirm) {
        UIAlertAction *chosen = actions[(NSUInteger)idx];
        [self invokeAlertAction:chosen onAlert:alert];
        return YES;
    }

    return NO;
}

- (void)scrollFocusedAlertActionVisible:(UIAlertController *)alert
                                 action:(UIAlertAction *)action
                                atIndex:(NSInteger)idx
                             totalCount:(NSInteger)totalCount
                              largeJump:(BOOL)largeJump {
    UIScrollView *scrollView = nil;
    UIView *container = [self findActionContainerViewInAlert:alert
                                                   forAction:action
                                               outScrollView:&scrollView];
    if (scrollView == nil) {
        scrollView = RBFindScrollableAlertScrollView(container, alert);
    }
    if (scrollView == nil) return;

    const BOOL pinTop = (idx <= 0);
    const BOOL pinBottom = (totalCount > 0 && idx >= totalCount - 1);
    const BOOL animated = (!largeJump && !self.currentActionIsRepeat);

    // If UIKit hasn't realized the off-screen action label yet (e.g. UICollectionView-backed
    // ActionSheet on iOS 26), jump the scroll container first so the view materializes.
    if (container == nil) {
        if ([scrollView isKindOfClass:[UICollectionView class]]) {
            UICollectionView *cv = (UICollectionView *)scrollView;
            NSInteger remaining = idx;
            const NSInteger sections = cv.numberOfSections;
            for (NSInteger s = 0; s < sections; ++s) {
                const NSInteger items = [cv numberOfItemsInSection:s];
                if (remaining < items) {
                    UICollectionViewScrollPosition pos = UICollectionViewScrollPositionCenteredVertically;
                    if (pinTop) pos = UICollectionViewScrollPositionTop;
                    else if (pinBottom) pos = UICollectionViewScrollPositionBottom;
                    [cv scrollToItemAtIndexPath:[NSIndexPath indexPathForItem:remaining inSection:s]
                               atScrollPosition:pos
                                       animated:NO];
                    [cv layoutIfNeeded];
                    break;
                }
                remaining -= items;
            }
        } else if (RBScrollViewOverflowsVertically(scrollView)) {
            const UIEdgeInsets adjusted = scrollView.adjustedContentInset;
            const CGFloat minOffsetY = -adjusted.top;
            const CGFloat maxOffsetY = MAX(minOffsetY,
                                           scrollView.contentSize.height - scrollView.bounds.size.height + adjusted.bottom);
            CGFloat approxY = minOffsetY;
            if (pinBottom) {
                approxY = maxOffsetY;
            } else if (!pinTop && totalCount > 1) {
                approxY = minOffsetY + (maxOffsetY - minOffsetY) * ((CGFloat)idx / (CGFloat)(totalCount - 1));
            }
            [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, approxY) animated:NO];
            [scrollView layoutIfNeeded];
        }
        container = [self findActionContainerViewInAlert:alert
                                               forAction:action
                                           outScrollView:&scrollView];
        if (scrollView == nil) {
            scrollView = RBFindScrollableAlertScrollView(container, alert);
        }
        if (scrollView == nil || container == nil) return;
    }

    CGRect rect = [container convertRect:container.bounds toView:scrollView];
    if (CGRectIsEmpty(rect)) return;

    if (RBScrollViewOverflowsVertically(scrollView)) {
        const UIEdgeInsets adjusted = scrollView.adjustedContentInset;
        CGFloat topInset = 0.0;
        CGFloat bottomInset = 0.0;
        RBSafeVerticalInsetsForAlertScrollView(scrollView, alert, &topInset, &bottomInset);
        const CGFloat minOffsetY = -adjusted.top;
        const CGFloat maxOffsetY = MAX(minOffsetY,
                                       scrollView.contentSize.height - scrollView.bounds.size.height + adjusted.bottom);
        const CGFloat curY = scrollView.contentOffset.y;
        const CGFloat pad = 16.0;
        CGFloat targetY = curY;
        BOOL needsScroll = NO;

        if (pinTop) {
            targetY = minOffsetY;
            const CGFloat visibleBottomAtTop = minOffsetY + scrollView.bounds.size.height - bottomInset - pad;
            if (CGRectGetMaxY(rect) > visibleBottomAtTop) {
                targetY = MIN(maxOffsetY, MAX(minOffsetY, CGRectGetMinY(rect) - topInset - pad));
            }
            needsScroll = (fabs(curY - targetY) > 1.0);
        } else if (pinBottom) {
            const CGFloat rowBottomTarget = CGRectGetMaxY(rect) - scrollView.bounds.size.height + bottomInset + pad;
            const CGFloat rowTopLimit = CGRectGetMinY(rect) - topInset - pad;
            CGFloat desired = MAX(maxOffsetY, rowBottomTarget);
            if (desired > rowTopLimit) {
                desired = MAX(rowBottomTarget, rowTopLimit);
            }
            targetY = MIN(maxOffsetY, MAX(minOffsetY, desired));
            needsScroll = (fabs(curY - targetY) > 1.0);
        } else {
            const CGFloat visibleTop = curY + topInset + pad;
            const CGFloat visibleBottom = curY + scrollView.bounds.size.height - bottomInset - pad;
            if (CGRectGetMinY(rect) < visibleTop - 0.5) {
                targetY = MIN(maxOffsetY, MAX(minOffsetY, CGRectGetMinY(rect) - topInset - pad));
                needsScroll = (fabs(curY - targetY) > 1.0);
            } else if (CGRectGetMaxY(rect) > visibleBottom + 0.5) {
                targetY = MIN(maxOffsetY, MAX(minOffsetY, CGRectGetMaxY(rect) - scrollView.bounds.size.height + bottomInset + pad));
                needsScroll = (fabs(curY - targetY) > 1.0);
            }
        }

        if (needsScroll) {
            [scrollView setContentOffset:CGPointMake(scrollView.contentOffset.x, targetY) animated:animated];
            if (!animated) {
                [scrollView layoutIfNeeded];
            }
        }
        return;
    }

    [scrollView scrollRectToVisible:CGRectInset(rect, 0.0, -8.0) animated:animated];
}

- (void)invokeAlertAction:(nullable UIAlertAction *)action onAlert:(UIAlertController *)alert {
    if (self.activatingAlert) return;
    self.activatingAlert = YES;
    self.focusView.hidden = YES;

    RBAlertActionHandlerBlock handler =
        action != nil ? (RBAlertActionHandlerBlock)objc_getAssociatedObject(action, kRBAlertActionHandlerKey) : nil;
    __weak RBMenuGamepadNavigator *weakSelf = self;
    dispatch_block_t runHandler = ^{
        RBMenuGamepadNavigator *strongSelf = weakSelf;
        if (strongSelf != nil) {
            strongSelf.activatingAlert = NO;
            [strongSelf captureInitialControllerState];
        }
        if (handler != nil && action != nil) {
            handler(action);
        }
    };

    if (alert.presentingViewController != nil) {
        [alert dismissViewControllerAnimated:YES completion:runHandler];
    } else {
        runHandler();
    }
}

#pragma mark - UITableView Navigation

- (BOOL)handleAction:(RBMenuGamepadAction)action
         onTableView:(UITableView *)tableView
    inViewController:(UIViewController *)vc {
    if (action == RBMenuGamepadActionBack) {
        return [self navigateBackFromViewController:vc];
    }

    if (action == RBMenuGamepadActionSecondary) {
        if (RBTriggerBarButtonItem(vc.navigationItem.rightBarButtonItem)) {
            return YES;
        }
        return NO;
    }

    NSArray<NSIndexPath *> *paths = RBAllIndexPathsInTableView(tableView);

    if (action == RBMenuGamepadActionPagePrevious || action == RBMenuGamepadActionPageNext) {
        const NSInteger dir = (action == RBMenuGamepadActionPageNext) ? 1 : -1;
        UISegmentedControl *headerSeg = RBFindHeaderSegmentedControl(vc, tableView);
        if (headerSeg != nil && RBAdjustSegmentedControl(headerSeg, dir, YES)) {
            [self syncFocusForTableView:tableView inViewController:vc showRing:self.controllerWasConnected];
            return YES;
        }
        if (paths.count == 0) return NO;
        return [self moveTableFocusInTableView:tableView
                              inViewController:vc
                                         paths:paths
                                         delta:dir * kRBPageJumpRows
                                          wrap:NO];
    }

    if (paths.count == 0) {
        if (action == RBMenuGamepadActionLeft || action == RBMenuGamepadActionRight) {
            UISegmentedControl *headerSeg = RBFindHeaderSegmentedControl(vc, tableView);
            if (headerSeg != nil) {
                return RBAdjustSegmentedControl(headerSeg, action == RBMenuGamepadActionRight ? 1 : -1, NO);
            }
        }
        return NO;
    }

    [self syncFocusForTableView:tableView inViewController:vc showRing:self.controllerWasConnected];
    NSIndexPath *focused = self.focusedIndexPath;
    if (focused == nil) return NO;

    if (action == RBMenuGamepadActionUp) {
        return [self moveTableFocusInTableView:tableView inViewController:vc paths:paths delta:-1 wrap:YES];
    }
    if (action == RBMenuGamepadActionDown) {
        return [self moveTableFocusInTableView:tableView inViewController:vc paths:paths delta:1 wrap:YES];
    }

    // Ensure the focused cell is realized before inspecting embedded controls.
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:focused];
    if (cell == nil) {
        [tableView scrollToRowAtIndexPath:focused atScrollPosition:UITableViewScrollPositionNone animated:NO];
        [tableView layoutIfNeeded];
        cell = [tableView cellForRowAtIndexPath:focused];
    }

    if (action == RBMenuGamepadActionLeft || action == RBMenuGamepadActionRight) {
        const NSInteger dir = (action == RBMenuGamepadActionRight) ? 1 : -1;
        UISlider *slider = RBFindControlOfClass([UISlider class], cell);
        if (slider != nil) {
            return RBAdjustSlider(slider, dir);
        }
        UISegmentedControl *cellSeg = RBFindControlOfClass([UISegmentedControl class], cell);
        if (cellSeg != nil) {
            return RBAdjustSegmentedControl(cellSeg, dir, NO);
        }
        UISwitch *toggle = RBFindControlOfClass([UISwitch class], cell);
        if (toggle != nil) {
            const BOOL targetOn = (dir > 0);
            if (toggle.isOn != targetOn) {
                [toggle setOn:targetOn animated:YES];
                [toggle sendActionsForControlEvents:UIControlEventValueChanged];
                return YES;
            }
            return NO;
        }
        UISegmentedControl *headerSeg = RBFindHeaderSegmentedControl(vc, tableView);
        if (headerSeg != nil) {
            const BOOL changed = RBAdjustSegmentedControl(headerSeg, dir, NO);
            if (changed) {
                [self syncFocusForTableView:tableView inViewController:vc showRing:self.controllerWasConnected];
            }
            return changed;
        }
        return NO;
    }

    if (action == RBMenuGamepadActionConfirm) {
        // 1. Toggle embedded UISwitch (contentView or accessoryView).
        UISwitch *toggle = RBFindControlOfClass([UISwitch class], cell);
        if (toggle != nil) {
            [toggle setOn:!toggle.isOn animated:YES];
            [toggle sendActionsForControlEvents:UIControlEventValueChanged];
            return YES;
        }
        // 2. Cycle embedded UISegmentedControl.
        UISegmentedControl *cellSeg = RBFindControlOfClass([UISegmentedControl class], cell);
        if (cellSeg != nil) {
            return RBAdjustSegmentedControl(cellSeg, 1, YES);
        }
        // 3. Respect UITableViewDelegate selection if allowed.
        id<UITableViewDelegate> delegate = tableView.delegate;
        BOOL canSelect = tableView.allowsSelection;
        if (canSelect && [delegate respondsToSelector:@selector(tableView:shouldHighlightRowAtIndexPath:)]) {
            canSelect = [delegate tableView:tableView shouldHighlightRowAtIndexPath:focused];
        }
        NSIndexPath *selectedPath = focused;
        if (canSelect && [delegate respondsToSelector:@selector(tableView:willSelectRowAtIndexPath:)]) {
            selectedPath = [delegate tableView:tableView willSelectRowAtIndexPath:focused];
            if (selectedPath == nil) canSelect = NO;
        }
        if (canSelect && [delegate respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
            [tableView selectRowAtIndexPath:selectedPath animated:NO scrollPosition:UITableViewScrollPositionNone];
            [delegate tableView:tableView didSelectRowAtIndexPath:selectedPath];
            return YES;
        }
        // 4. Fallback: trigger embedded UIButton inside non-selectable custom cell.
        UIButton *button = RBFindControlOfClass([UIButton class], cell);
        if (button != nil) {
            [button sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        return NO;
    }

    return NO;
}

- (BOOL)adjustTableOffsetToRevealIndexPath:(NSIndexPath *)indexPath
                               inTableView:(UITableView *)tableView
                          inViewController:(UIViewController *)vc
                                    pinTop:(BOOL)pinTop
                                 pinBottom:(BOOL)pinBottom
                                  animated:(BOOL)animated {
    if (!RBIndexPathIsValidInTableView(tableView, indexPath)) return NO;
    UIEdgeInsets adjusted = tableView.adjustedContentInset;
    CGFloat topInset = 0.0;
    CGFloat bottomInset = 0.0;
    RBSafeVerticalInsetsForTableView(tableView, vc, &topInset, &bottomInset);

    const CGFloat topPadding = 24.0;
    const CGFloat bottomPadding = 24.0;
    const CGFloat minOffsetY = -adjusted.top;
    const CGFloat maxOffsetY = MAX(minOffsetY,
                                   tableView.contentSize.height - tableView.bounds.size.height + adjusted.bottom);
    const CGFloat curY = tableView.contentOffset.y;
    CGRect rowRect = [tableView rectForRowAtIndexPath:indexPath];

    CGFloat targetY = curY;
    BOOL needsScroll = NO;

    if (pinTop) {
        CGFloat desired = minOffsetY;
        if (!CGRectIsEmpty(rowRect)) {
            const CGFloat visibleBottomAtTop = minOffsetY + tableView.bounds.size.height - bottomInset - bottomPadding;
            if (CGRectGetMaxY(rowRect) > visibleBottomAtTop) {
                desired = CGRectGetMinY(rowRect) - topInset - topPadding;
            }
        }
        targetY = MIN(maxOffsetY, MAX(minOffsetY, desired));
        needsScroll = (fabs(curY - targetY) > 1.0);
    } else if (pinBottom) {
        CGFloat desired = maxOffsetY;
        if (!CGRectIsEmpty(rowRect)) {
            const CGFloat rowBottomTarget = CGRectGetMaxY(rowRect) - tableView.bounds.size.height + bottomInset + bottomPadding;
            const CGFloat rowTopLimit = CGRectGetMinY(rowRect) - topInset - topPadding;
            desired = MAX(rowBottomTarget, maxOffsetY);
            if (desired > rowTopLimit) {
                desired = MAX(rowBottomTarget, rowTopLimit);
            }
        }
        targetY = MIN(maxOffsetY, MAX(minOffsetY, desired));
        needsScroll = (fabs(curY - targetY) > 1.0);
    } else if (!CGRectIsEmpty(rowRect)) {
        const CGFloat visibleTop = curY + topInset + topPadding;
        const CGFloat visibleBottom = curY + tableView.bounds.size.height - bottomInset - bottomPadding;
        if (CGRectGetMinY(rowRect) < visibleTop - 0.5) {
            targetY = MIN(maxOffsetY, MAX(minOffsetY, CGRectGetMinY(rowRect) - topInset - topPadding));
            needsScroll = (fabs(curY - targetY) > 1.0);
        } else if (CGRectGetMaxY(rowRect) > visibleBottom + 0.5) {
            targetY = MIN(maxOffsetY, MAX(minOffsetY, CGRectGetMaxY(rowRect) - tableView.bounds.size.height + bottomInset + bottomPadding));
            needsScroll = (fabs(curY - targetY) > 1.0);
        }
    }

    if (needsScroll) {
        [tableView setContentOffset:CGPointMake(tableView.contentOffset.x, targetY) animated:animated];
        if (!animated) {
            [tableView layoutIfNeeded];
        }
    }
    return needsScroll;
}

- (BOOL)moveTableFocusInTableView:(UITableView *)tableView
                 inViewController:(UIViewController *)vc
                            paths:(NSArray<NSIndexPath *> *)paths
                            delta:(NSInteger)delta
                             wrap:(BOOL)wrap {
    if (paths.count == 0) return NO;
    NSIndexPath *current = [self.tableFocusMap objectForKey:vc];
    NSUInteger curIdx = current != nil ? [paths indexOfObject:current] : NSNotFound;
    NSInteger nextIdx = 0;
    if (curIdx == NSNotFound) {
        nextIdx = (delta >= 0) ? 0 : (NSInteger)paths.count - 1;
    } else {
        nextIdx = (NSInteger)curIdx + delta;
        if (wrap) {
            nextIdx = ((nextIdx % (NSInteger)paths.count) + (NSInteger)paths.count) % (NSInteger)paths.count;
        } else {
            nextIdx = MAX(0, MIN((NSInteger)paths.count - 1, nextIdx));
        }
    }

    NSIndexPath *nextPath = paths[(NSUInteger)nextIdx];
    [self.tableFocusMap setObject:nextPath forKey:vc];
    self.focusedIndexPath = nextPath;

    const BOOL isFirst = [nextPath isEqual:paths.firstObject];
    const BOOL isLast = [nextPath isEqual:paths.lastObject];
    const NSInteger jumpDistance = (curIdx == NSNotFound)
        ? (NSInteger)paths.count
        : labs(nextIdx - (NSInteger)curIdx);
    const BOOL wrapped = wrap && curIdx != NSNotFound &&
        ((delta < 0 && nextIdx > (NSInteger)curIdx) || (delta > 0 && nextIdx < (NSInteger)curIdx));
    const BOOL cellNotRealized = ([tableView cellForRowAtIndexPath:nextPath] == nil);
    const BOOL largeJump = (jumpDistance > 2 || wrapped || cellNotRealized);
    const CFTimeInterval now = CACurrentMediaTime();

    if (largeJump) {
        UITableViewScrollPosition pos = UITableViewScrollPositionMiddle;
        if (isLast) pos = UITableViewScrollPositionBottom;
        else if (isFirst) pos = UITableViewScrollPositionTop;
        else if (delta > 0) pos = UITableViewScrollPositionBottom;
        else if (delta < 0) pos = UITableViewScrollPositionTop;

        // Up to 2 synchronous realization passes so UIKit resolves self-sizing rows
        // and multi-line section footers before computing the final offset (prevents
        // jumping from row 0 directly to "Quitter le jeu" from landing above it).
        for (int pass = 0; pass < 2; ++pass) {
            [tableView scrollToRowAtIndexPath:nextPath atScrollPosition:pos animated:NO];
            [tableView layoutIfNeeded];
            if ([tableView cellForRowAtIndexPath:nextPath] != nil && pass == 0) {
                if (![self adjustTableOffsetToRevealIndexPath:nextPath
                                                  inTableView:tableView
                                             inViewController:vc
                                                       pinTop:isFirst
                                                    pinBottom:isLast
                                                     animated:NO]) {
                    break;
                }
            }
        }
        [self adjustTableOffsetToRevealIndexPath:nextPath
                                     inTableView:tableView
                                inViewController:vc
                                          pinTop:isFirst
                                       pinBottom:isLast
                                        animated:NO];
        self.pendingScrollCheckAfterTimestamp = now;
        self.pendingScrollUntilTimestamp = now + 0.45;
    } else {
        const BOOL useAnimated = !self.currentActionIsRepeat;
        [self adjustTableOffsetToRevealIndexPath:nextPath
                                     inTableView:tableView
                                inViewController:vc
                                          pinTop:isFirst
                                       pinBottom:isLast
                                        animated:useAnimated];
        self.pendingScrollCheckAfterTimestamp = useAnimated ? (now + 0.32) : now;
        self.pendingScrollUntilTimestamp = now + (useAnimated ? 0.55 : 0.35);
    }

    self.pendingScrollIndexPath = nextPath;
    self.pendingScrollTableView = tableView;
    self.pendingScrollPinTop = isFirst;
    self.pendingScrollPinBottom = isLast;

    [self syncFocusForTableView:tableView inViewController:vc showRing:self.controllerWasConnected];
    return YES;
}

#pragma mark - Generic UIViewController Navigation

- (BOOL)handleAction:(RBMenuGamepadAction)action onGenericViewController:(UIViewController *)vc {
    if (action == RBMenuGamepadActionBack) {
        return [self navigateBackFromViewController:vc];
    }
    if (action == RBMenuGamepadActionSecondary) {
        return RBTriggerBarButtonItem(vc.navigationItem.rightBarButtonItem);
    }

    NSArray<UIControl *> *controls = RBCollectFocusableControlsInView(vc.viewIfLoaded);
    if (controls.count == 0) return NO;

    NSNumber *stored = [self.controlFocusMap objectForKey:vc];
    NSInteger idx = stored != nil ? stored.integerValue : 0;
    if (idx < 0 || idx >= (NSInteger)controls.count) idx = 0;

    UIControl *focused = controls[(NSUInteger)idx];

    if (action == RBMenuGamepadActionLeft || action == RBMenuGamepadActionRight) {
        const NSInteger dir = (action == RBMenuGamepadActionRight) ? 1 : -1;
        if ([focused isKindOfClass:[UISlider class]]) {
            return RBAdjustSlider((UISlider *)focused, dir);
        }
        if ([focused isKindOfClass:[UISegmentedControl class]]) {
            return RBAdjustSegmentedControl((UISegmentedControl *)focused, dir, NO);
        }
        if ([focused isKindOfClass:[UISwitch class]]) {
            UISwitch *sw = (UISwitch *)focused;
            const BOOL targetOn = (dir > 0);
            if (sw.isOn != targetOn) {
                [sw setOn:targetOn animated:YES];
                [sw sendActionsForControlEvents:UIControlEventValueChanged];
                return YES;
            }
            return NO;
        }
        idx = (idx + dir + (NSInteger)controls.count) % (NSInteger)controls.count;
        [self.controlFocusMap setObject:@(idx) forKey:vc];
        [self syncFocusForGenericViewController:vc showRing:self.controllerWasConnected];
        return YES;
    }

    if (action == RBMenuGamepadActionUp || action == RBMenuGamepadActionPagePrevious) {
        idx = (idx - 1 + (NSInteger)controls.count) % (NSInteger)controls.count;
        [self.controlFocusMap setObject:@(idx) forKey:vc];
        [self syncFocusForGenericViewController:vc showRing:self.controllerWasConnected];
        return YES;
    }
    if (action == RBMenuGamepadActionDown || action == RBMenuGamepadActionPageNext) {
        idx = (idx + 1) % (NSInteger)controls.count;
        [self.controlFocusMap setObject:@(idx) forKey:vc];
        [self syncFocusForGenericViewController:vc showRing:self.controllerWasConnected];
        return YES;
    }

    if (action == RBMenuGamepadActionConfirm) {
        if ([focused isKindOfClass:[UISwitch class]]) {
            UISwitch *sw = (UISwitch *)focused;
            [sw setOn:!sw.isOn animated:YES];
            [sw sendActionsForControlEvents:UIControlEventValueChanged];
            return YES;
        }
        if ([focused isKindOfClass:[UISegmentedControl class]]) {
            return RBAdjustSegmentedControl((UISegmentedControl *)focused, 1, YES);
        }
        if ([focused isKindOfClass:[UIButton class]]) {
            [focused sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
    }
    return NO;
}

#pragma mark - Back / Pop / Dismiss

- (BOOL)navigateBackFromViewController:(UIViewController *)vc {
    UIViewController *root = self.menuRoot;
    if (root == nil) return NO;

    // 1. Pop inside a UINavigationController if deeper than root.
    UINavigationController *nav = vc.navigationController;
    if (nav != nil && nav.viewControllers.count > 1) {
        [nav popViewControllerAnimated:YES];
        return YES;
    }

    // 2. Dismiss a modal presented on top of `menuRoot` (e.g. a sub-sheet).
    UIViewController *owner = nav ?: vc;
    if (owner != root && owner.presentingViewController != nil) {
        [owner dismissViewControllerAnimated:YES completion:nil];
        return YES;
    }

    // 3. On root page: invoke the engine's close-and-resume callback, or dismiss directly.
    dispatch_block_t onClose = self.onRequestClose;
    if (onClose != nil) {
        onClose();
        return YES;
    }
    if (root.presentingViewController != nil) {
        [root dismissViewControllerAnimated:YES completion:nil];
        return YES;
    }
    return NO;
}

@end

// =============================================================================
// RBMenuGamepadTrigger Implementation (Read-Only Menu Open Watcher)
// =============================================================================

@interface RBMenuGamepadTrigger ()
@property(nonatomic, copy, nullable) BOOL (^isMenuOpen)(void);
@property(nonatomic, copy) dispatch_block_t onOpenMenu;
@property(nonatomic, strong, nullable) NSTimer *timer;
@property(nonatomic, strong, nullable) id connectObserver;
@property(nonatomic, strong, nullable) id disconnectObserver;
@property(nonatomic, assign) BOOL comboHeld;
@property(nonatomic, assign) BOOL invalidated;
@end

@implementation RBMenuGamepadTrigger

+ (instancetype)watchWithIsMenuOpen:(nullable BOOL (^)(void))isMenuOpen
                         onOpenMenu:(dispatch_block_t)onOpenMenu {
    return [[self alloc] initWithIsMenuOpen:isMenuOpen onOpenMenu:onOpenMenu];
}

- (instancetype)initWithIsMenuOpen:(nullable BOOL (^)(void))isMenuOpen
                        onOpenMenu:(dispatch_block_t)onOpenMenu {
    self = [super init];
    if (!self) return nil;
    _isMenuOpen = [isMenuOpen copy];
    _onOpenMenu = [onOpenMenu copy];
    _comboHeld = RBPollAllControllers().menuTrigger;

    __weak RBMenuGamepadTrigger *weakSelf = self;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    // Standard public GameController notification names (avoids link dependency).
    _connectObserver = [nc addObserverForName:@"GCControllerDidConnectNotification"
                                       object:nil
                                        queue:NSOperationQueue.mainQueue
                                   usingBlock:^(__unused NSNotification *note) {
                                       [weakSelf syncTimer];
                                   }];
    _disconnectObserver = [nc addObserverForName:@"GCControllerDidDisconnectNotification"
                                          object:nil
                                           queue:NSOperationQueue.mainQueue
                                      usingBlock:^(__unused NSNotification *note) {
                                          [weakSelf syncTimer];
                                      }];
    [self syncTimer];
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (void)invalidate {
    if (self.invalidated) return;
    self.invalidated = YES;
    [self.timer invalidate];
    self.timer = nil;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (self.connectObserver != nil) {
        [nc removeObserver:self.connectObserver];
        self.connectObserver = nil;
    }
    if (self.disconnectObserver != nil) {
        [nc removeObserver:self.disconnectObserver];
        self.disconnectObserver = nil;
    }
}

- (void)syncTimer {
    if (self.invalidated) return;
    const BOOL hasPad = RBConnectedControllers().count > 0;
    if (!hasPad) {
        [self.timer invalidate];
        self.timer = nil;
        self.comboHeld = NO;
        return;
    }
    if (self.timer != nil) return;
    __weak RBMenuGamepadTrigger *weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:(1.0 / 30.0)
                                            repeats:YES
                                              block:^(__unused NSTimer *t) {
                                                  [weakSelf tick];
                                              }];
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    self.timer = timer;
}

- (void)tick {
    if (self.invalidated) return;
    RBGamepadInputSnapshot snap = RBPollAllControllers();
    if (!snap.hasController) {
        [self syncTimer];
        return;
    }
    const BOOL pressed = snap.menuTrigger;
    const BOOL edge = pressed && !self.comboHeld;
    self.comboHeld = pressed;
    if (!edge) return;
    if (gRBInputCaptureSuspensionCount > 0) return;
    if (self.isMenuOpen != nil && self.isMenuOpen()) return;
    if (self.onOpenMenu != nil) {
        self.onOpenMenu();
    }
}

@end
