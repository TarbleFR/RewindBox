// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
//
// Host bridge plugin for AzaharMetalCore.framework (Native Apple Metal Nintendo 3DS Engine).
// Loads Frameworks/AzaharMetalCore.framework lazily via dlopen, presents a full-screen iOS
// ViewController with direct bottom-screen touch input, virtual 3DS controls, MFi/GCController
// support, AirPlay secondary display support, live Metal performance HUD, and quick pause menu.

#import "AzaharMetalInternalBridgePlugin.h"
#import "AzaharMetalCoreABI.h"
#import "AzaharMetalJitArena.h"
#import "AzaharMetalJitSession.h"

#import <AVFoundation/AVFoundation.h>
#import <GameController/GameController.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UIKit/UIKit.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <dlfcn.h>

// ============================================================================
// Lazy Framework Loader
// ============================================================================

static void* gCoreHandle = nullptr;
static const NeoAzaharMetalAPI* gCoreAPI = nullptr;
static NSString* gCoreLoadError = nil;

static NSString* AzaharMetalFrameworkPath(void) {
    NSString* frameworks = NSBundle.mainBundle.privateFrameworksPath;
    if (frameworks.length == 0) return nil;
    return [frameworks stringByAppendingPathComponent:
                           @"AzaharMetalCore.framework/AzaharMetalCore"];
}

static BOOL AzaharMetalLoadCore(NSString* _Nullable* outError) {
    if (gCoreAPI) return YES;
    NSString* path = AzaharMetalFrameworkPath();
    if (path.length == 0 || ![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        gCoreLoadError = @"AzaharMetalCore.framework is not bundled in this build.";
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    gCoreHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!gCoreHandle) {
        const char* err = dlerror();
        gCoreLoadError = [NSString stringWithFormat:@"dlopen failed: %s", err ? err : "unknown"];
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    auto get_api = reinterpret_cast<NeoAzaharMetalGetAPIFn>(
        dlsym(gCoreHandle, NEO_AZAHAR_METAL_GET_API_SYMBOL));
    if (!get_api) {
        gCoreLoadError = @"Missing NeoAzaharMetal_GetAPI symbol.";
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    const NeoAzaharMetalAPI* api = get_api(NEO_AZAHAR_METAL_ABI_VERSION);
    if (!api || api->version != NEO_AZAHAR_METAL_ABI_VERSION ||
        api->size < sizeof(NeoAzaharMetalAPI)) {
        gCoreLoadError = @"AzaharMetalCore ABI version mismatch.";
        if (outError) *outError = gCoreLoadError;
        return NO;
    }
    gCoreAPI = api;
    return YES;
}

// ============================================================================
// Virtual 3DS Touch Overlay (D-Pad, Circle Pad, ABXY, L/R/ZL/ZR, Start/Select)
// ============================================================================

@interface RBAzaharMetalOverlayView : UIView
@property(nonatomic, copy) void (^onButtonMaskChanged)(uint32_t mask);
@property(nonatomic, copy) void (^onCirclePadChanged)(float x, float y);
@property(nonatomic, copy) void (^onMenuPressed)(void);
@property(nonatomic, assign) BOOL controlsHidden;
@end

@implementation RBAzaharMetalOverlayView {
    NSMutableArray<UIView*>* _controlViews;
    NSMutableDictionary<NSValue*, NSNumber*>* _buttonMasks;
    UIView* _stickBase;
    UIView* _stickThumb;
    UITouch* _stickTouch;
    uint32_t _touchButtons;
    UIButton* _menuBtn;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.backgroundColor = [UIColor clearColor];
    self.multipleTouchEnabled = YES;
    _controlViews = [NSMutableArray array];
    _buttonMasks = [NSMutableDictionary dictionary];

    // Clear floating RewindBox menu button (always visible & tappable even when a gamepad hides touch controls)
    _menuBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration* symCfg =
            [UIImageSymbolConfiguration configurationWithPointSize:17
                                                            weight:UIImageSymbolWeightSemibold];
        UIImage* icon = [UIImage systemImageNamed:@"line.3.horizontal" withConfiguration:symCfg];
        [_menuBtn setImage:icon forState:UIControlStateNormal];
    } else {
        [_menuBtn setTitle:@"☰" forState:UIControlStateNormal];
        _menuBtn.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    }
    _menuBtn.tintColor = [UIColor whiteColor];
    [_menuBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _menuBtn.accessibilityLabel = @"Menu RewindBox";
    _menuBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
    _menuBtn.layer.cornerRadius = 22;
    _menuBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    _menuBtn.layer.borderWidth = 1.25;
    [_menuBtn addTarget:self action:@selector(menuTap) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_menuBtn];

    // Virtual Circle Pad
    _stickBase = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 110, 110)];
    _stickBase.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    _stickBase.layer.cornerRadius = 55;
    _stickBase.layer.borderWidth = 1.5;
    _stickBase.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
    _stickBase.userInteractionEnabled = NO;
    _stickThumb = [[UIView alloc] initWithFrame:CGRectMake(32, 32, 46, 46)];
    _stickThumb.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.32];
    _stickThumb.layer.cornerRadius = 23;
    [_stickBase addSubview:_stickThumb];
    [self addSubview:_stickBase];
    [_controlViews addObject:_stickBase];

    auto addPad = ^(NSString* title, uint32_t bit, CGFloat radius) {
        UILabel* lbl = [[UILabel alloc] initWithFrame:CGRectZero];
        lbl.text = title;
        lbl.textAlignment = NSTextAlignmentCenter;
        lbl.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.88];
        lbl.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        lbl.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
        lbl.layer.cornerRadius = radius;
        lbl.layer.masksToBounds = YES;
        lbl.layer.borderWidth = 1;
        lbl.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
        lbl.userInteractionEnabled = NO;
        [self addSubview:lbl];
        [self->_controlViews addObject:lbl];
        self->_buttonMasks[[NSValue valueWithNonretainedObject:lbl]] = @(bit);
    };

    addPad(@"A", NEO_N3DS_BTN_A, 24);
    addPad(@"B", NEO_N3DS_BTN_B, 24);
    addPad(@"X", NEO_N3DS_BTN_X, 24);
    addPad(@"Y", NEO_N3DS_BTN_Y, 24);
    addPad(@"▲", NEO_N3DS_BTN_UP, 14);
    addPad(@"▼", NEO_N3DS_BTN_DOWN, 14);
    addPad(@"◀", NEO_N3DS_BTN_LEFT, 14);
    addPad(@"▶", NEO_N3DS_BTN_RIGHT, 14);
    addPad(@"L", NEO_N3DS_BTN_L, 14);
    addPad(@"R", NEO_N3DS_BTN_R, 14);
    addPad(@"ZL", NEO_N3DS_BTN_ZL, 12);
    addPad(@"ZR", NEO_N3DS_BTN_ZR, 12);
    addPad(@"SEL", NEO_N3DS_BTN_SELECT, 11);
    addPad(@"STA", NEO_N3DS_BTN_START, 11);
    return self;
}

- (void)menuTap {
    if (self.onMenuPressed) self.onMenuPressed();
}

- (void)setControlsHidden:(BOOL)controlsHidden {
    _controlsHidden = controlsHidden;
    for (UIView* v in _controlViews) {
        v.hidden = controlsHidden;
    }
}

- (UIView*)viewForBit:(uint32_t)bit {
    for (NSValue* key in _buttonMasks) {
        if (_buttonMasks[key].unsignedIntValue == bit) {
            return (UIView*)key.nonretainedObjectValue;
        }
    }
    return nil;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const UIEdgeInsets safe = self.safeAreaInsets;
    const CGFloat w = self.bounds.size.width;
    const CGFloat h = self.bounds.size.height;
    const BOOL landscape = (w > h);

    _menuBtn.frame = CGRectMake(safe.left + 12, safe.top + 8, 44, 44);

    const CGFloat baseY = h - safe.bottom - (landscape ? 156 : 196);
    const CGFloat leftX = safe.left + 20;
    const CGFloat rightX = w - safe.right - 20;

    _stickBase.frame = CGRectMake(leftX, baseY, 110, 110);
    if (!_stickTouch) {
        _stickThumb.center = CGPointMake(55, 55);
    }

    // D-Pad below/beside stick
    const CGFloat dpCx = landscape ? (leftX + 160) : (leftX + 55);
    const CGFloat dpCy = landscape ? (baseY + 75) : (baseY - 62);
    [self viewForBit:NEO_N3DS_BTN_UP].frame = CGRectMake(dpCx - 16, dpCy - 46, 32, 32);
    [self viewForBit:NEO_N3DS_BTN_DOWN].frame = CGRectMake(dpCx - 16, dpCy + 14, 32, 32);
    [self viewForBit:NEO_N3DS_BTN_LEFT].frame = CGRectMake(dpCx - 46, dpCy - 16, 32, 32);
    [self viewForBit:NEO_N3DS_BTN_RIGHT].frame = CGRectMake(dpCx + 14, dpCy - 16, 32, 32);

    // ABXY diamond on right
    const CGFloat abCx = rightX - 64;
    const CGFloat abCy = baseY + 55;
    [self viewForBit:NEO_N3DS_BTN_A].frame = CGRectMake(abCx + 24, abCy - 24, 48, 48);
    [self viewForBit:NEO_N3DS_BTN_B].frame = CGRectMake(abCx - 24, abCy + 24, 48, 48);
    [self viewForBit:NEO_N3DS_BTN_X].frame = CGRectMake(abCx - 24, abCy - 72, 48, 48);
    [self viewForBit:NEO_N3DS_BTN_Y].frame = CGRectMake(abCx - 72, abCy - 24, 48, 48);

    // Shoulders top (below the 44x44 menu button)
    const CGFloat shY = safe.top + 60;
    [self viewForBit:NEO_N3DS_BTN_L].frame = CGRectMake(leftX, shY, 64, 32);
    [self viewForBit:NEO_N3DS_BTN_ZL].frame = CGRectMake(leftX + 72, shY, 48, 28);
    [self viewForBit:NEO_N3DS_BTN_R].frame = CGRectMake(rightX - 64, shY, 64, 32);
    [self viewForBit:NEO_N3DS_BTN_ZR].frame = CGRectMake(rightX - 120, shY, 48, 28);

    // Select & Start bottom center
    const CGFloat ssY = h - safe.bottom - 34;
    [self viewForBit:NEO_N3DS_BTN_SELECT].frame = CGRectMake(w * 0.5 - 64, ssY, 54, 24);
    [self viewForBit:NEO_N3DS_BTN_START].frame = CGRectMake(w * 0.5 + 10, ssY, 54, 24);
}

// Pass through any touch NOT landing on a control so the underlying 3DS bottom screen receives it!
- (UIView*)hitTest:(CGPoint)point withEvent:(UIEvent*)event {
    if (CGRectContainsPoint(CGRectInset(_menuBtn.frame, -6, -6), point)) {
        return _menuBtn;
    }
    if (self.controlsHidden) return nil;
    if (CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), point)) {
        return self;
    }
    for (NSValue* key in _buttonMasks) {
        UIView* v = (UIView*)key.nonretainedObjectValue;
        if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), point)) {
            return self;
        }
    }
    return nil;
}

- (void)recomputeTouches:(NSSet<UITouch*>*)allTouches {
    uint32_t mask = 0;
    BOOL stickActive = NO;
    for (UITouch* t in allTouches) {
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) {
            if (t == _stickTouch) _stickTouch = nil;
            continue;
        }
        const CGPoint pt = [t locationInView:self];
        if (t == _stickTouch ||
            (!_stickTouch && CGRectContainsPoint(CGRectInset(_stickBase.frame, -14, -14), pt))) {
            _stickTouch = t;
            stickActive = YES;
            const CGPoint c = _stickBase.center;
            CGFloat dx = pt.x - c.x;
            CGFloat dy = pt.y - c.y;
            const CGFloat r = 42.0;
            const CGFloat dist = std::hypot(dx, dy);
            if (dist > r) {
                dx = dx * (r / dist);
                dy = dy * (r / dist);
            }
            _stickThumb.center = CGPointMake(55 + dx, 55 + dy);
            if (self.onCirclePadChanged) {
                self.onCirclePadChanged(static_cast<float>(dx / r), static_cast<float>(-dy / r));
            }
            continue;
        }
        for (NSValue* key in _buttonMasks) {
            UIView* v = (UIView*)key.nonretainedObjectValue;
            if (!v.hidden && CGRectContainsPoint(CGRectInset(v.frame, -8, -8), pt)) {
                mask |= _buttonMasks[key].unsignedIntValue;
            }
        }
    }
    if (!stickActive) {
        _stickThumb.center = CGPointMake(55, 55);
        if (self.onCirclePadChanged) self.onCirclePadChanged(0.0f, 0.0f);
    }
    if (mask != _touchButtons) {
        _touchButtons = mask;
        if (self.onButtonMaskChanged) self.onButtonMaskChanged(mask);
    }
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self recomputeTouches:event.allTouches];
}

@end

// ============================================================================
// Controller-Friendly Native In-Game Pause Menu (Azahar Metal)
// ============================================================================

@interface RBAzaharMetalMenuRow : NSObject
@property(nonatomic, copy) NSString* title;
@property(nonatomic, copy, nullable) NSString* detail;
@property(nonatomic, assign) BOOL destructive;
@property(nonatomic, assign) BOOL checked;
@property(nonatomic, copy) void (^handler)(void);
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler;
@end

@implementation RBAzaharMetalMenuRow
+ (instancetype)rowWithTitle:(NSString*)title
                      detail:(nullable NSString*)detail
                 destructive:(BOOL)destructive
                     handler:(void (^)(void))handler {
    RBAzaharMetalMenuRow* r = [[RBAzaharMetalMenuRow alloc] init];
    r.title = title;
    r.detail = detail;
    r.destructive = destructive;
    r.handler = handler;
    return r;
}
@end

@interface RBAzaharMetalMenuViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary*>* sections;
@property(nonatomic, copy) void (^onResume)(void);
@property(nonatomic, copy) void (^onQuit)(void);
- (void)selectInitialRowIfNeeded;
- (void)moveSelectionBy:(NSInteger)delta;
- (void)activateSelection;
@end

@implementation RBAzaharMetalMenuViewController {
    NSIndexPath* _selectedPath;
}

- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (self.title.length == 0) {
        self.title = @"Azahar Metal";
    }
    if (self.navigationController == nil || self.navigationController.viewControllers.count <= 1) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:@"Quitter"
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(quitTapped)];
        self.navigationItem.leftBarButtonItem.tintColor = UIColor.systemRedColor;
    }
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"Reprendre"
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(resumeTapped)];
    self.tableView.backgroundColor = [UIColor colorWithRed:0.08 green:0.08 blue:0.10 alpha:1.0];
    self.tableView.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.12];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self selectInitialRowIfNeeded];
}

- (void)quitTapped {
    if (self.onQuit) self.onQuit();
}

- (void)resumeTapped {
    if (self.onResume) self.onResume();
}

- (NSArray<NSIndexPath*>*)allIndexPaths {
    NSMutableArray<NSIndexPath*>* list = [NSMutableArray array];
    for (NSInteger s = 0; s < (NSInteger)self.sections.count; ++s) {
        NSArray* rows = self.sections[(NSUInteger)s][@"rows"];
        for (NSInteger r = 0; r < (NSInteger)rows.count; ++r) {
            [list addObject:[NSIndexPath indexPathForRow:r inSection:s]];
        }
    }
    return list;
}

- (void)selectInitialRowIfNeeded {
    NSArray<NSIndexPath*>* all = [self allIndexPaths];
    if (all.count == 0) return;
    if (!_selectedPath || [all indexOfObject:_selectedPath] == NSNotFound) {
        _selectedPath = all[0];
    }
    [self.tableView selectRowAtIndexPath:_selectedPath
                                animated:NO
                          scrollPosition:UITableViewScrollPositionNone];
}

- (void)moveSelectionBy:(NSInteger)delta {
    NSArray<NSIndexPath*>* all = [self allIndexPaths];
    if (all.count == 0) return;
    NSInteger idx = 0;
    if (_selectedPath) {
        NSUInteger found = [all indexOfObject:_selectedPath];
        if (found != NSNotFound) {
            idx = ((NSInteger)found + delta + (NSInteger)all.count) % (NSInteger)all.count;
        }
    }
    _selectedPath = all[(NSUInteger)idx];
    [self.tableView selectRowAtIndexPath:_selectedPath
                                animated:YES
                          scrollPosition:UITableViewScrollPositionMiddle];
}

- (void)activateSelection {
    NSIndexPath* path = _selectedPath ?: self.tableView.indexPathForSelectedRow;
    if (!path) {
        NSArray<NSIndexPath*>* all = [self allIndexPaths];
        if (all.count == 0) return;
        path = all[0];
    }
    [self tableView:self.tableView didSelectRowAtIndexPath:path];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView*)tableView {
    (void)tableView;
    return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    NSArray* rows = self.sections[(NSUInteger)section][@"rows"];
    return (NSInteger)rows.count;
}

- (NSString*)tableView:(UITableView*)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    return self.sections[(NSUInteger)section][@"title"];
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    static NSString* const kCellId = @"AMMenuCell";
    UITableViewCell* cell = [tableView dequeueReusableCellWithIdentifier:kCellId];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:kCellId];
        cell.backgroundColor = [UIColor colorWithRed:0.14 green:0.14 blue:0.17 alpha:1.0];
        UIView* selBg = [[UIView alloc] init];
        selBg.backgroundColor = [UIColor colorWithRed:0.25 green:0.45 blue:0.85 alpha:0.38];
        cell.selectedBackgroundView = selBg;
    }
    NSArray<RBAzaharMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    RBAzaharMetalMenuRow* row = rows[(NSUInteger)indexPath.row];
    cell.textLabel.text = row.title;
    cell.textLabel.textColor = row.destructive ? UIColor.systemRedColor : UIColor.whiteColor;
    cell.textLabel.font = row.destructive
                              ? [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold]
                              : [UIFont systemFontOfSize:16 weight:UIFontWeightRegular];
    cell.detailTextLabel.text = row.detail ?: @"";
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    cell.accessoryType =
        row.checked ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView*)tableView didSelectRowAtIndexPath:(NSIndexPath*)indexPath {
    _selectedPath = indexPath;
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSArray<RBAzaharMetalMenuRow*>* rows = self.sections[(NSUInteger)indexPath.section][@"rows"];
    RBAzaharMetalMenuRow* row = rows[(NSUInteger)indexPath.row];
    if (row.handler) row.handler();
}

@end

// ============================================================================
// Full-Screen Native Metal Session View Controller
// ============================================================================

@interface RBAzaharMetalSessionViewController
    : UIViewController <UIAdaptivePresentationControllerDelegate>
@property(nonatomic, copy) void (^onSessionEnded)(NSString* reason);
@property(nonatomic, assign) uint32_t resolutionScale;
@property(nonatomic, assign) uint32_t layoutMode;
@property(nonatomic, assign) BOOL swapScreens;
@property(nonatomic, assign) BOOL showHud;
- (instancetype)initWithCoreAPI:(const NeoAzaharMetalAPI*)api renderView:(UIView*)renderView;
- (void)activateSessionInput;
- (void)restoreGameControllersAndCleanup;
- (void)notifyCoreEvent:(NSString*)name detail:(NSString*)detail;
@end

@implementation RBAzaharMetalSessionViewController {
    const NeoAzaharMetalAPI* _api;
    UIView* _renderView;
    RBAzaharMetalOverlayView* _overlayView;
    UILabel* _hudLabel;
    NSTimer* _hudTimer;
    std::atomic<uint32_t> _touchButtons;
    std::atomic<uint32_t> _gamepadButtons;
    std::atomic<float> _touchCircleX;
    std::atomic<float> _touchCircleY;
    std::atomic<float> _padCircleX;
    std::atomic<float> _padCircleY;
    std::atomic<bool> _closed;
    BOOL _inputActivated;
    std::atomic<bool> _menuOpen;
    BOOL _appBackgroundPaused;
    BOOL _touchControlsForceShown;
    uint32_t _selectedSaveSlot;
    BOOL _menuChordHeld;
    BOOL _menuNavUpHeld;
    BOOL _menuNavDownHeld;
    BOOL _menuNavConfirmHeld;
    BOOL _menuNavBackHeld;
    UINavigationController* _menuNav;
    RBAzaharMetalMenuViewController* _menuVC;
    NSMapTable<GCController*, id>* _savedExtendedHandlers;
    UIWindow* _externalWindow;
    CAMetalLayer* _externalLayer;
}

- (instancetype)initWithCoreAPI:(const NeoAzaharMetalAPI*)api renderView:(UIView*)renderView {
    self = [super initWithNibName:nil bundle:nil];
    if (!self) return nil;
    _api = api;
    _renderView = renderView;
    _touchButtons.store(0, std::memory_order_relaxed);
    _gamepadButtons.store(0, std::memory_order_relaxed);
    _touchCircleX.store(0.0f, std::memory_order_relaxed);
    _touchCircleY.store(0.0f, std::memory_order_relaxed);
    _padCircleX.store(0.0f, std::memory_order_relaxed);
    _padCircleY.store(0.0f, std::memory_order_relaxed);
    _closed.store(false, std::memory_order_relaxed);
    _menuOpen.store(false, std::memory_order_relaxed);
    _selectedSaveSlot = 1;
    _savedExtendedHandlers = [NSMapTable weakToStrongObjectsMapTable];
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    return self;
}

- (void)dealloc {
    [self restoreGameControllersAndCleanup];
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}
- (BOOL)prefersHomeIndicatorAutoHidden {
    return YES;
}
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.view.multipleTouchEnabled = YES;

    _renderView.frame = self.view.bounds;
    _renderView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:_renderView];

    _overlayView = [[RBAzaharMetalOverlayView alloc] initWithFrame:self.view.bounds];
    _overlayView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    __weak __typeof__(self) weakSelf = self;
    _overlayView.onButtonMaskChanged = ^(uint32_t mask) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        s->_touchButtons.store(mask, std::memory_order_relaxed);
        s->_api->set_buttons(mask | s->_gamepadButtons.load(std::memory_order_relaxed));
    };
    _overlayView.onCirclePadChanged = ^(float x, float y) {
        __strong __typeof__(weakSelf) s = weakSelf;
        if (!s) return;
        s->_touchCircleX.store(x, std::memory_order_relaxed);
        s->_touchCircleY.store(y, std::memory_order_relaxed);
        s->_api->set_circle_pad(
            std::clamp(x + s->_padCircleX.load(std::memory_order_relaxed), -1.0f, 1.0f),
            std::clamp(y + s->_padCircleY.load(std::memory_order_relaxed), -1.0f, 1.0f));
    };
    _overlayView.onMenuPressed = ^{
        [weakSelf presentQuickMenu];
    };
    [self.view addSubview:_overlayView];

    _hudLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _hudLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
    _hudLabel.textColor = [UIColor colorWithRed:0.65 green:1.0 blue:0.75 alpha:1.0];
    _hudLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.58];
    _hudLabel.layer.cornerRadius = 8;
    _hudLabel.layer.masksToBounds = YES;
    _hudLabel.textAlignment = NSTextAlignmentCenter;
    _hudLabel.text = @"Azahar Metal • démarrage...";
    _hudLabel.hidden = !self.showHud;
    [self.view addSubview:_hudLabel];

    // Hide virtual controls immediately when a hardware controller is already present,
    // without touching GCController.valueChangedHandler until Core_Boot succeeds.
    _overlayView.controlsHidden = ([GCController controllers].count > 0);
}

- (void)activateSessionInput {
    if (_closed.load(std::memory_order_acquire) || _inputActivated) return;
    _inputActivated = YES;
    [self bindGameControllers];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onControllerChanged:)
                                                 name:GCControllerDidConnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(onControllerChanged:)
                                                 name:GCControllerDidDisconnectNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onMemoryWarning:)
               name:UIApplicationDidReceiveMemoryWarningNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppWillResignActive:)
               name:UIApplicationWillResignActiveNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppDidBecomeActive:)
               name:UIApplicationDidBecomeActiveNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppDidEnterBackground:)
               name:UIApplicationDidEnterBackgroundNotification
             object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(onAppWillTerminate:)
               name:UIApplicationWillTerminateNotification
             object:nil];

    _hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                 target:self
                                               selector:@selector(refreshHud)
                                               userInfo:nil
                                                repeats:YES];
}

- (void)restoreGameControllersAndCleanup {
    [_hudTimer invalidate];
    _hudTimer = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _inputActivated = NO;
    if (_savedExtendedHandlers) {
        NSArray<GCController*>* controllers = [_savedExtendedHandlers.keyEnumerator allObjects];
        for (GCController* ctrl in controllers) {
            id saved = [_savedExtendedHandlers objectForKey:ctrl];
            GCExtendedGamepad* pad = ctrl.extendedGamepad;
            if (pad) {
                if (saved && saved != [NSNull null]) {
                    pad.valueChangedHandler = (GCExtendedGamepadValueChangedHandler)saved;
                } else {
                    pad.valueChangedHandler = nil;
                }
            }
        }
        [_savedExtendedHandlers removeAllObjects];
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    const UIEdgeInsets safe = self.view.safeAreaInsets;
    const CGFloat w = self.view.bounds.size.width;
    _hudLabel.frame = CGRectMake(w - safe.right - 260, safe.top + 8, 248, 24);
    const CGFloat scale = self.view.window.screen.nativeScale ?: [UIScreen mainScreen].nativeScale;
    const uint32_t pw = static_cast<uint32_t>(std::max(1.0, self.view.bounds.size.width * scale));
    const uint32_t ph = static_cast<uint32_t>(std::max(1.0, self.view.bounds.size.height * scale));
    _api->resize(pw, ph, ph >= pw ? 1 : 0);
}

// Direct 3DS bottom-screen touch mapping (for touches not consumed by overlay buttons)
- (void)forwardTouch:(UITouch*)touch pressed:(BOOL)pressed {
    if (!pressed) {
        _api->set_touch_view_point(0, 0, 1, 1, 0);
        return;
    }
    const CGPoint pt = [touch locationInView:_renderView];
    _api->set_touch_view_point(static_cast<float>(pt.x), static_cast<float>(pt.y),
                               static_cast<float>(_renderView.bounds.size.width),
                               static_cast<float>(_renderView.bounds.size.height), 1);
}

- (void)touchesBegan:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if (UITouch* t = touches.anyObject) [self forwardTouch:t pressed:YES];
}
- (void)touchesMoved:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    if (UITouch* t = touches.anyObject) [self forwardTouch:t pressed:YES];
}
- (void)touchesEnded:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self forwardTouch:touches.anyObject pressed:NO];
}
- (void)touchesCancelled:(NSSet<UITouch*>*)touches withEvent:(UIEvent*)event {
    [self forwardTouch:touches.anyObject pressed:NO];
}

- (void)onControllerChanged:(NSNotification*)note {
    (void)note;
    [self bindGameControllers];
}

- (void)bindGameControllers {
    NSArray<GCController*>* controllers = [GCController controllers];
    _overlayView.controlsHidden = (controllers.count > 0) && !_touchControlsForceShown;
    __weak __typeof__(self) weakSelf = self;
    for (GCController* ctrl in controllers) {
        GCExtendedGamepad* pad = ctrl.extendedGamepad;
        if (!pad) continue;
        if (![_savedExtendedHandlers objectForKey:ctrl]) {
            GCExtendedGamepadValueChangedHandler prev = pad.valueChangedHandler;
            [_savedExtendedHandlers setObject:(prev ? (id)[prev copy] : [NSNull null])
                                       forKey:ctrl];
        }
        pad.valueChangedHandler = ^(GCExtendedGamepad* gp, GCControllerElement* el) {
            (void)el;
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s || s->_closed.load(std::memory_order_acquire)) return;

            // Standard RewindBox menu triggers: Home, Select+Start, or L3+R3
            const BOOL homePressed = gp.buttonHome.isPressed;
            const BOOL selectStart = (gp.buttonOptions.isPressed && gp.buttonMenu.isPressed);
            const BOOL l3r3 =
                (gp.leftThumbstickButton.isPressed && gp.rightThumbstickButton.isPressed);
            const BOOL menuChord = homePressed || selectStart || l3r3;
            const BOOL menuEdge = menuChord && !s->_menuChordHeld;
            s->_menuChordHeld = menuChord;

            if (menuEdge) {
                s->_gamepadButtons.store(0, std::memory_order_relaxed);
                s->_padCircleX.store(0.0f, std::memory_order_relaxed);
                s->_padCircleY.store(0.0f, std::memory_order_relaxed);
                s->_api->set_buttons(s->_touchButtons.load(std::memory_order_relaxed));
                s->_api->set_circle_pad(s->_touchCircleX.load(std::memory_order_relaxed),
                                        s->_touchCircleY.load(std::memory_order_relaxed));
                s->_api->set_c_stick(0.0f, 0.0f);
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (s->_closed.load(std::memory_order_acquire)) return;
                    if (s->_menuOpen.load(std::memory_order_acquire)) {
                        [s closeQuickMenuAndResume];
                    } else {
                        [s presentQuickMenu];
                    }
                });
                return;
            }

            if (s->_menuOpen.load(std::memory_order_acquire)) {
                const BOOL up = gp.dpad.up.isPressed || gp.leftThumbstick.yAxis.value > 0.65f;
                const BOOL down = gp.dpad.down.isPressed || gp.leftThumbstick.yAxis.value < -0.65f;
                const BOOL confirm = gp.buttonA.isPressed;
                const BOOL back = gp.buttonB.isPressed;
                const BOOL upEdge = up && !s->_menuNavUpHeld;
                const BOOL downEdge = down && !s->_menuNavDownHeld;
                const BOOL confirmEdge = confirm && !s->_menuNavConfirmHeld;
                const BOOL backEdge = back && !s->_menuNavBackHeld;
                s->_menuNavUpHeld = up;
                s->_menuNavDownHeld = down;
                s->_menuNavConfirmHeld = confirm;
                s->_menuNavBackHeld = back;
                if (upEdge || downEdge || confirmEdge || backEdge) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (!s->_menuOpen.load(std::memory_order_acquire) || !s->_menuNav) return;
                        RBAzaharMetalMenuViewController* activeMenu =
                            [s->_menuNav.topViewController
                                isKindOfClass:RBAzaharMetalMenuViewController.class]
                                ? (RBAzaharMetalMenuViewController*)s->_menuNav.topViewController
                                : s->_menuVC;
                        if (backEdge) {
                            if (s->_menuNav.viewControllers.count > 1) {
                                [s->_menuNav popViewControllerAnimated:YES];
                            } else {
                                [s closeQuickMenuAndResume];
                            }
                        } else if (confirmEdge) {
                            [activeMenu activateSelection];
                        } else if (upEdge) {
                            [activeMenu moveSelectionBy:-1];
                        } else if (downEdge) {
                            [activeMenu moveSelectionBy:1];
                        }
                    });
                }
                return;
            }

            uint32_t m = 0;
            // Nintendo layout: East=A, South=B, North=X, West=Y
            if (gp.buttonB.isPressed) m |= NEO_N3DS_BTN_A;
            if (gp.buttonA.isPressed) m |= NEO_N3DS_BTN_B;
            if (gp.buttonY.isPressed) m |= NEO_N3DS_BTN_X;
            if (gp.buttonX.isPressed) m |= NEO_N3DS_BTN_Y;
            if (gp.dpad.up.isPressed) m |= NEO_N3DS_BTN_UP;
            if (gp.dpad.down.isPressed) m |= NEO_N3DS_BTN_DOWN;
            if (gp.dpad.left.isPressed) m |= NEO_N3DS_BTN_LEFT;
            if (gp.dpad.right.isPressed) m |= NEO_N3DS_BTN_RIGHT;
            if (gp.leftShoulder.isPressed) m |= NEO_N3DS_BTN_L;
            if (gp.rightShoulder.isPressed) m |= NEO_N3DS_BTN_R;
            if (gp.leftTrigger.value > 0.35f) m |= NEO_N3DS_BTN_ZL;
            if (gp.rightTrigger.value > 0.35f) m |= NEO_N3DS_BTN_ZR;
            if (gp.buttonMenu.isPressed) m |= NEO_N3DS_BTN_START;
            if (gp.buttonOptions.isPressed) m |= NEO_N3DS_BTN_SELECT;
            s->_gamepadButtons.store(m, std::memory_order_relaxed);
            s->_api->set_buttons(s->_touchButtons.load(std::memory_order_relaxed) | m);

            const float px = gp.leftThumbstick.xAxis.value;
            const float py = gp.leftThumbstick.yAxis.value;
            s->_padCircleX.store(px, std::memory_order_relaxed);
            s->_padCircleY.store(py, std::memory_order_relaxed);
            s->_api->set_circle_pad(
                std::clamp(s->_touchCircleX.load(std::memory_order_relaxed) + px, -1.0f, 1.0f),
                std::clamp(s->_touchCircleY.load(std::memory_order_relaxed) + py, -1.0f, 1.0f));
            s->_api->set_c_stick(gp.rightThumbstick.xAxis.value, gp.rightThumbstick.yAxis.value);
        };
    }
}

- (void)onMemoryWarning:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api || !_api->handle_memory_warning) return;
    _api->handle_memory_warning();
}

- (void)onAppWillResignActive:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (!_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = YES;
        // Core_SetPaused(1) also flushes MTLBinaryArchive to disk so force-quit never loses PSOs.
        _api->set_paused(1);
    }
}

- (void)onAppDidBecomeActive:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (_appBackgroundPaused && !_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = NO;
        _api->set_paused(0);
    }
}

- (void)onAppDidEnterBackground:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (!_menuOpen.load(std::memory_order_acquire)) {
        _appBackgroundPaused = YES;
    }
    // Acquire a short UIBackgroundTask while Core_SetPaused(1) drains in-flight Metal command
    // buffers and persists MTLBinaryArchive so iOS never suspends the process mid-GPU-drain.
    UIApplication* app = [UIApplication sharedApplication];
    __block UIBackgroundTaskIdentifier bgTask = UIBackgroundTaskInvalid;
    bgTask = [app beginBackgroundTaskWithName:@"AzaharMetal.GPUDrain"
                            expirationHandler:^{
                                if (bgTask != UIBackgroundTaskInvalid) {
                                    [app endBackgroundTask:bgTask];
                                    bgTask = UIBackgroundTaskInvalid;
                                }
                            }];
    _api->set_paused(1);
    if (bgTask != UIBackgroundTaskInvalid) {
        [app endBackgroundTask:bgTask];
        bgTask = UIBackgroundTaskInvalid;
    }
}

- (void)onAppWillTerminate:(NSNotification*)note {
    (void)note;
    if (_closed.load(std::memory_order_acquire) || !_api) return;
    if (_api->set_paused) {
        _api->set_paused(1);
    }
    if (_api->request_stop) {
        _api->request_stop();
    }
}

- (void)refreshHud {
    if (_closed.load(std::memory_order_acquire) || _hudLabel.hidden || !_api || !_api->get_stats)
        return;
    NeoAzaharMetalStats st{};
    st.size = sizeof(NeoAzaharMetalStats);
    if (_api->get_stats(&st)) {
        const char* mode = (st.flags & NEO_N3DS_STAT_DYNARMIC_ACTIVE)
                               ? "JIT"
                               : ((st.flags & NEO_N3DS_STAT_FASTINTERP_ACTIVE) ? "FI" : "INT");
        _hudLabel.text = [NSString stringWithFormat:@"%.1f FPS (%u%%) %ux GPU:%.1fms %s",
                                                    st.native_fps,
                                                    static_cast<unsigned>(st.emu_speed_pct),
                                                    st.resolution_scale, st.gpu_ms, mode];
    }
}

- (void)notifyCoreEvent:(NSString*)name detail:(NSString*)detail {
    if ([name isEqualToString:@"stopped"] || [name isEqualToString:@"error"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self closeSessionWithReason:detail.length > 0 ? detail : name];
        });
    }
}

- (NSString*)layoutModeLabel:(uint32_t)mode {
    switch (mode) {
    case NEO_N3DS_LAYOUT_LARGE_TOP: return @"Grand écran haut";
    case NEO_N3DS_LAYOUT_SIDE_BY_SIDE: return @"Côte à côte";
    case NEO_N3DS_LAYOUT_SINGLE_TOP: return @"Écran haut seul";
    case NEO_N3DS_LAYOUT_SINGLE_BOTTOM: return @"Écran bas seul";
    case NEO_N3DS_LAYOUT_DEFAULT:
    default: return @"Auto";
    }
}

- (NSArray<NSDictionary*>*)buildMenuSections {
    __weak __typeof__(self) weakSelf = self;
    NSString* slotLabel = [NSString stringWithFormat:@"Slot %u", _selectedSaveSlot];

    RBAzaharMetalMenuRow* resumeRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Reprendre la partie"
                                   detail:nil
                              destructive:NO
                                  handler:^{
                                      [weakSelf closeQuickMenuAndResume];
                                  }];
    RBAzaharMetalMenuRow* resetRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Redémarrer le jeu"
                                   detail:nil
                              destructive:NO
                                  handler:^{
                                      __strong __typeof__(weakSelf) s = weakSelf;
                                      if (!s || s->_closed) return;
                                      char err[128] = {0};
                                      s->_api->reset(err, sizeof(err));
                                      [s closeQuickMenuAndResume];
                                  }];
    RBAzaharMetalMenuRow* quitRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Quitter vers RewindBox"
                                   detail:nil
                              destructive:YES
                                  handler:^{
                                      [weakSelf closeSessionWithReason:@"userExit"];
                                  }];

    RBAzaharMetalMenuRow* slotRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Emplacement actif"
                                   detail:slotLabel
                              destructive:NO
                                  handler:^{
                                      [weakSelf pushSaveSlotPicker];
                                  }];
    RBAzaharMetalMenuRow* saveRow = [RBAzaharMetalMenuRow
        rowWithTitle:[NSString stringWithFormat:@"Sauvegarder (%@)", slotLabel]
              detail:nil
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || s->_closed) return;
                 char err[128] = {0};
                 s->_api->save_state_slot(s->_selectedSaveSlot, err, sizeof(err));
                 [s closeQuickMenuAndResume];
             }];
    RBAzaharMetalMenuRow* loadRow = [RBAzaharMetalMenuRow
        rowWithTitle:[NSString stringWithFormat:@"Charger (%@)", slotLabel]
              detail:nil
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || s->_closed) return;
                 char err[128] = {0};
                 s->_api->load_state_slot(s->_selectedSaveSlot, err, sizeof(err));
                 [s closeQuickMenuAndResume];
             }];

    RBAzaharMetalMenuRow* resRow = [RBAzaharMetalMenuRow
        rowWithTitle:@"Résolution interne"
              detail:[NSString stringWithFormat:@"%u× natif", self.resolutionScale]
         destructive:NO
             handler:^{
                 [weakSelf pushResolutionPicker];
             }];
    RBAzaharMetalMenuRow* layoutRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Disposition des écrans"
                                   detail:[self layoutModeLabel:self.layoutMode]
                              destructive:NO
                                  handler:^{
                                      [weakSelf pushLayoutPicker];
                                  }];
    RBAzaharMetalMenuRow* swapRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"Inverser haut / bas"
                                   detail:self.swapScreens ? @"Activé" : @"Désactivé"
                              destructive:NO
                                  handler:^{
                                      __strong __typeof__(weakSelf) s = weakSelf;
                                      if (!s || s->_closed) return;
                                      s.swapScreens = !s.swapScreens;
                                      s->_api->set_layout_mode(s.layoutMode,
                                                               s.swapScreens ? 1 : 0);
                                      [s reloadMenuData];
                                  }];
    RBAzaharMetalMenuRow* hudRow =
        [RBAzaharMetalMenuRow rowWithTitle:@"HUD performances Metal"
                                   detail:self.showHud ? @"Activé" : @"Masqué"
                              destructive:NO
                                  handler:^{
                                      __strong __typeof__(weakSelf) s = weakSelf;
                                      if (!s || s->_closed) return;
                                      s.showHud = !s.showHud;
                                      s->_hudLabel.hidden = !s.showHud;
                                      [s reloadMenuData];
                                  }];
    RBAzaharMetalMenuRow* touchRow = [RBAzaharMetalMenuRow
        rowWithTitle:@"Contrôles tactiles"
              detail:_overlayView.controlsHidden ? @"Masqués" : @"Affichés"
         destructive:NO
             handler:^{
                 __strong __typeof__(weakSelf) s = weakSelf;
                 if (!s || s->_closed) return;
                 const BOOL showNow = s->_overlayView.controlsHidden;
                 s->_touchControlsForceShown = showNow;
                 s->_overlayView.controlsHidden = !showNow;
                 [s reloadMenuData];
             }];

    return @[
        @{@"title" : @"Session", @"rows" : @[ resumeRow, resetRow, quitRow ]},
        @{@"title" : @"États de sauvegarde", @"rows" : @[ slotRow, saveRow, loadRow ]},
        @{
            @"title" : @"Affichage 3DS",
            @"rows" : @[ resRow, layoutRow, swapRow, hudRow, touchRow ]
        },
    ];
}

- (void)reloadMenuData {
    if (!_menuVC) return;
    _menuVC.sections = [self buildMenuSections];
    [_menuVC.tableView reloadData];
    [_menuVC selectInitialRowIfNeeded];
}

- (void)presentQuickMenu {
    if (_closed.load(std::memory_order_acquire) || _menuOpen.load(std::memory_order_acquire))
        return;
    _menuOpen.store(true, std::memory_order_release);
    _appBackgroundPaused = NO;
    _menuNavUpHeld = NO;
    _menuNavDownHeld = NO;
    _menuNavConfirmHeld = NO;
    _menuNavBackHeld = NO;
    // Clear live input when pausing via touch or gamepad so no held button sticks during menu
    _touchButtons.store(0, std::memory_order_relaxed);
    _gamepadButtons.store(0, std::memory_order_relaxed);
    _touchCircleX.store(0.0f, std::memory_order_relaxed);
    _touchCircleY.store(0.0f, std::memory_order_relaxed);
    _padCircleX.store(0.0f, std::memory_order_relaxed);
    _padCircleY.store(0.0f, std::memory_order_relaxed);
    _api->set_buttons(0);
    _api->set_circle_pad(0.0f, 0.0f);
    _api->set_c_stick(0.0f, 0.0f);
    _api->set_paused(1);

    RBAzaharMetalMenuViewController* vc = [[RBAzaharMetalMenuViewController alloc] init];
    vc.title = [NSString stringWithFormat:@"Azahar Metal • %u×", self.resolutionScale];
    vc.sections = [self buildMenuSections];
    __weak __typeof__(self) weakSelf = self;
    vc.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    vc.onQuit = ^{
        [weakSelf closeSessionWithReason:@"userExit"];
    };
    _menuVC = vc;

    UINavigationController* nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.presentationController.delegate = self;
    _menuNav = nav;

    [self presentViewController:nav animated:YES completion:nil];
}

- (void)closeQuickMenuAndResume {
    if (!_menuOpen.exchange(false, std::memory_order_acq_rel)) return;
    UINavigationController* nav = _menuNav;
    _menuNav = nil;
    _menuVC = nil;
    __weak __typeof__(self) weakSelf = self;
    void (^resumeBlock)(void) = ^{
        __strong __typeof__(weakSelf) s = weakSelf;
        if (s && !s->_closed.load(std::memory_order_acquire)) {
            s->_api->set_paused(0);
        }
    };
    if (nav && nav.presentingViewController) {
        [nav dismissViewControllerAnimated:YES completion:resumeBlock];
    } else {
        resumeBlock();
    }
}

- (void)presentationControllerDidDismiss:(UIPresentationController*)presentationController {
    (void)presentationController;
    _menuOpen.store(false, std::memory_order_release);
    _menuNav = nil;
    _menuVC = nil;
    if (!_closed.load(std::memory_order_acquire)) {
        _api->set_paused(0);
    }
}

- (void)pushSaveSlotPicker {
    if (!_menuNav) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Emplacement de sauvegarde";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    for (uint32_t slot = 1; slot <= 5; ++slot) {
        RBAzaharMetalMenuRow* r = [RBAzaharMetalMenuRow
            rowWithTitle:[NSString stringWithFormat:@"Emplacement %u", slot]
                  detail:nil
             destructive:NO
                 handler:^{
                     __strong __typeof__(weakSelf) s = weakSelf;
                     if (!s) return;
                     s->_selectedSaveSlot = slot;
                     [s reloadMenuData];
                     [s->_menuNav popViewControllerAnimated:YES];
                 }];
        r.checked = (_selectedSaveSlot == slot);
        [rows addObject:r];
    }
    sub.sections = @[ @{@"title" : @"Emplacements", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (void)pushResolutionPicker {
    if (!_menuNav) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Résolution interne Metal";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    for (NSNumber* scale in @[ @1, @2, @3, @4, @5, @6, @8, @10 ]) {
        const uint32_t sc = scale.unsignedIntValue;
        RBAzaharMetalMenuRow* r =
            [RBAzaharMetalMenuRow rowWithTitle:[NSString stringWithFormat:@"%u× natif", sc]
                                       detail:nil
                                  destructive:NO
                                      handler:^{
                                          __strong __typeof__(weakSelf) s = weakSelf;
                                          if (!s || s->_closed) return;
                                          s.resolutionScale = sc;
                                          s->_api->set_resolution_scale(sc);
                                          if (s->_menuVC) {
                                              s->_menuVC.title = [NSString
                                                  stringWithFormat:@"Azahar Metal • %u×", sc];
                                          }
                                          [s reloadMenuData];
                                          [s->_menuNav popViewControllerAnimated:YES];
                                      }];
        r.checked = (self.resolutionScale == sc);
        [rows addObject:r];
    }
    sub.sections = @[ @{@"title" : @"Échelle interne", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (void)pushLayoutPicker {
    if (!_menuNav) return;
    RBAzaharMetalMenuViewController* sub = [[RBAzaharMetalMenuViewController alloc] init];
    sub.title = @"Disposition des écrans";
    NSMutableArray<RBAzaharMetalMenuRow*>* rows = [NSMutableArray array];
    __weak __typeof__(self) weakSelf = self;
    const uint32_t modes[] = {
        NEO_N3DS_LAYOUT_DEFAULT,
        NEO_N3DS_LAYOUT_LARGE_TOP,
        NEO_N3DS_LAYOUT_SIDE_BY_SIDE,
        NEO_N3DS_LAYOUT_SINGLE_TOP,
        NEO_N3DS_LAYOUT_SINGLE_BOTTOM,
    };
    for (uint32_t mode : modes) {
        RBAzaharMetalMenuRow* r =
            [RBAzaharMetalMenuRow rowWithTitle:[self layoutModeLabel:mode]
                                       detail:nil
                                  destructive:NO
                                      handler:^{
                                          __strong __typeof__(weakSelf) s = weakSelf;
                                          if (!s || s->_closed) return;
                                          s.layoutMode = mode;
                                          s->_api->set_layout_mode(mode, s.swapScreens ? 1 : 0);
                                          [s reloadMenuData];
                                          [s->_menuNav popViewControllerAnimated:YES];
                                      }];
        r.checked = (self.layoutMode == mode);
        [rows addObject:r];
    }
    sub.sections = @[ @{@"title" : @"Disposition", @"rows" : rows} ];
    sub.onResume = ^{
        [weakSelf closeQuickMenuAndResume];
    };
    [_menuNav pushViewController:sub animated:YES];
}

- (void)closeSessionWithReason:(NSString*)reason {
    if (_closed.exchange(true, std::memory_order_acq_rel)) return;
    _menuOpen.store(false, std::memory_order_release);
    _menuNav = nil;
    _menuVC = nil;
    [self restoreGameControllersAndCleanup];

    _api->request_stop();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        char err[256] = {0};
        self->_api->shutdown(5000, err, sizeof(err));
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_api->release_render_view();
            azahar_metal_jit_arena_release();
            void (^finishDismiss)(void) = ^{
                if (self.onSessionEnded) self.onSessionEnded(reason);
            };
            // Dismiss via presentingViewController so both _menuNav (if open) and self dismiss cleanly!
            UIViewController* presenter = self.presentingViewController;
            if (presenter) {
                [presenter dismissViewControllerAnimated:YES completion:finishDismiss];
            } else {
                [self dismissViewControllerAnimated:YES completion:finishDismiss];
            }
        });
    });
}

@end

// ============================================================================
// Flutter Plugin Implementation
// ============================================================================

@implementation AzaharMetalInternalBridgePlugin {
    FlutterEventSink _eventSink;
    RBAzaharMetalSessionViewController* _activeVC;
    uint64_t _transaction;
}

static void CoreEventTrampoline(void* context, uint64_t tx, const char* name, const char* detail) {
    (void)tx;
    if (!context || !name) return;
    AzaharMetalInternalBridgePlugin* plugin = (__bridge AzaharMetalInternalBridgePlugin*)context;
    NSString* nsName = [NSString stringWithUTF8String:name] ?: @"";
    NSString* nsDetail = detail ? ([NSString stringWithUTF8String:detail] ?: @"") : @"";
    [plugin handleCoreEvent:nsName detail:nsDetail];
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
    AzaharMetalInternalBridgePlugin* instance = [[AzaharMetalInternalBridgePlugin alloc] init];
    FlutterMethodChannel* methodChannel =
        [FlutterMethodChannel methodChannelWithName:@"neostation/azahar_metal_internal"
                                    binaryMessenger:[registrar messenger]];
    [registrar addMethodCallDelegate:instance channel:methodChannel];

    FlutterEventChannel* eventChannel =
        [FlutterEventChannel eventChannelWithName:@"neostation/azahar_metal_internal/events"
                                  binaryMessenger:[registrar messenger]];
    [eventChannel setStreamHandler:instance];
}

- (FlutterError* _Nullable)onListenWithArguments:(id _Nullable)arguments
                                       eventSink:(FlutterEventSink)events {
    (void)arguments;
    _eventSink = events;
    return nil;
}

- (FlutterError* _Nullable)onCancelWithArguments:(id _Nullable)arguments {
    (void)arguments;
    _eventSink = nil;
    return nil;
}

- (void)emitEvent:(NSDictionary<NSString*, id>*)payload {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_eventSink) self->_eventSink(payload);
    });
}

- (void)handleCoreEvent:(NSString*)name detail:(NSString*)detail {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_eventSink) self->_eventSink(@{@"event" : name, @"detail" : detail});
        if (self->_activeVC) {
            [self->_activeVC notifyCoreEvent:name detail:detail];
        }
    });
}

- (UIViewController*)topPresentingViewController {
    UIWindow* keyWindow = nil;
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene* ws = (UIWindowScene*)scene;
        for (UIWindow* w in ws.windows) {
            if (w.isKeyWindow) {
                keyWindow = w;
                break;
            }
        }
        if (keyWindow) break;
    }
    UIViewController* top = keyWindow.rootViewController;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    return top;
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
    NSString* method = call.method;

    if ([method isEqualToString:@"isAvailable"]) {
        NSString* path = AzaharMetalFrameworkPath();
        BOOL exists =
            (path.length > 0 && [NSFileManager.defaultManager isReadableFileAtPath:path]);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        result(@{
            @"available" : @(exists && dev != nil),
            @"frameworkPresent" : @(exists),
            @"metalDevice" : dev ? dev.name : @"",
            @"jitHelperPresent" : @(AzaharMetalJitFindHelperBundleIdentifier() != nil),
            @"abiVersion" : @(NEO_AZAHAR_METAL_ABI_VERSION),
        });
        return;
    }

    if ([method isEqualToString:@"isSessionActive"]) {
        result(@(_activeVC != nil));
        return;
    }

    if ([method isEqualToString:@"prepareJit"]) {
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments
                                                                               : @{};
        NSString* pairing = args[@"pairingFilePath"] ?: @"";
        uint64_t bytes = [args[@"bytes"] unsignedLongLongValue];
        if (bytes == 0) bytes = AZAHAR_METAL_JIT_DEFAULT_CAPACITY;
        [[AzaharMetalJitCoordinator shared] prepareWithPairingFile:pairing
                                                             bytes:bytes
                                                        completion:^(NSDictionary* facts) {
                                                            result(facts);
                                                        }];
        return;
    }

    if ([method isEqualToString:@"releaseJit"]) {
        if (!_activeVC && ![AzaharMetalJitCoordinator shared].busy) {
            azahar_metal_jit_arena_release();
        }
        result(@{@"success" : @YES});
        return;
    }

    if ([method isEqualToString:@"launch"]) {
        if (_activeVC) {
            result(@{
                @"success" : @NO,
                @"code" : @"ALREADY_RUNNING",
                @"message" : @"An Azahar Metal session is already active."
            });
            return;
        }
        NSString* loadErr = nil;
        if (!AzaharMetalLoadCore(&loadErr)) {
            result(@{
                @"success" : @NO,
                @"code" : @"CORE_UNAVAILABLE",
                @"message" : loadErr ?: @"Failed to load AzaharMetalCore.framework"
            });
            return;
        }
        NSDictionary* args = [call.arguments isKindOfClass:NSDictionary.class] ? call.arguments
                                                                               : @{};
        NSString* romPath = args[@"romPath"] ?: @"";
        NSString* userDir = args[@"userDir"] ?: @"";
        NSString* cacheDir = args[@"cacheDir"] ?: @"";
        NSString* statesDir = args[@"statesDir"] ?: @"";
        NSString* logPath = args[@"logPath"] ?: @"";
        if (romPath.length == 0 ||
            ![NSFileManager.defaultManager isReadableFileAtPath:romPath]) {
            result(@{
                @"success" : @NO,
                @"code" : @"ROM_MISSING",
                @"message" : @"ROM file does not exist or is unreadable."
            });
            return;
        }

        // Install prepared W^X JIT arena into AzaharMetalCore when ready and user enabled JIT.
        const BOOL wantCpuJit = (args[@"useCpuJit"] == nil || [args[@"useCpuJit"] boolValue]);
        const BOOL wantShaderJit =
            (args[@"useShaderJit"] == nil || [args[@"useShaderJit"] boolValue]);
        const BOOL wantFastInterp =
            (args[@"useFastInterp"] == nil || [args[@"useFastInterp"] boolValue]);
        BOOL jitInstalled = NO;
        if ((wantCpuJit || wantShaderJit) && azahar_metal_jit_arena_ready()) {
            if (gCoreAPI->install_jit(azahar_metal_jit_arena_interface()) == 0) {
                azahar_metal_jit_arena_note_installed();
                jitInstalled = YES;
            }
        } else {
            // Ensure no stale external JIT allocator remains attached from a previous session.
            gCoreAPI->install_jit(nullptr);
        }

        char errBuf[512] = {0};
        void* rvPtr = gCoreAPI->create_render_view(errBuf, sizeof(errBuf));
        if (!rvPtr) {
            gCoreAPI->install_jit(nullptr);
            result(@{
                @"success" : @NO,
                @"code" : @"RENDER_VIEW_FAILED",
                @"message" : [NSString stringWithUTF8String:errBuf] ?: @"create_render_view failed"
            });
            return;
        }
        UIView* renderView = (__bridge UIView*)rvPtr;

        // Configure audio session for low-latency playback
        AVAudioSession* audio = [AVAudioSession sharedInstance];
        [audio setCategory:AVAudioSessionCategoryPlayback
               withOptions:AVAudioSessionCategoryOptionMixWithOthers
                     error:nil];
        [audio setPreferredIOBufferDuration:0.005 error:nil];
        [audio setActive:YES error:nil];

        _transaction++;
        NeoAzaharMetalConfig cfg{};
        cfg.size = sizeof(NeoAzaharMetalConfig);
        cfg.transaction = _transaction;
        cfg.user_dir = userDir.fileSystemRepresentation;
        cfg.cache_dir = cacheDir.fileSystemRepresentation;
        cfg.states_dir = statesDir.fileSystemRepresentation;
        cfg.log_path = logPath.fileSystemRepresentation;
        cfg.resolution_scale =
            static_cast<uint32_t>(std::clamp<int>([args[@"resolutionScale"] intValue] ?: 10, 1, 10));
        cfg.layout_mode = static_cast<uint32_t>([args[@"layoutMode"] intValue]);
        cfg.swap_screens = [args[@"swapScreens"] boolValue] ? 1 : 0;
        // Preserve user's exact console model (Old 3DS = 2 cores default matching citra_libretro).
        cfg.is_new_3ds = (args[@"isNew3ds"] != nil && [args[@"isNew3ds"] boolValue]) ? 1 : 0;
        cfg.use_cpu_jit = (jitInstalled && wantCpuJit) ? 1 : 0;
        cfg.use_shader_jit = (jitInstalled && wantShaderJit) ? 1 : 0;
        cfg.use_fastinterp = wantFastInterp ? 1 : 0;
        cfg.async_shaders =
            (args[@"asyncShaders"] == nil || [args[@"asyncShaders"] boolValue]) ? 1 : 0;
        cfg.memoryless_depth =
            (args[@"memorylessDepth"] == nil || [args[@"memorylessDepth"] boolValue]) ? 1 : 0;
        cfg.bicubic_present = [args[@"bicubicPresent"] boolValue] ? 1 : 0;
        cfg.frame_limit_pct =
            static_cast<uint32_t>(args[@"frameLimitPct"] ? [args[@"frameLimitPct"] intValue] : 100);
        cfg.language = args[@"language"] ? [args[@"language"] intValue] : -1;
        cfg.event = &CoreEventTrampoline;
        cfg.context = (__bridge void*)self;
        cfg.region_value = args[@"regionValue"] ? [args[@"regionValue"] intValue] : -1;
        cfg.cpu_clock_pct = static_cast<uint32_t>(
            args[@"cpuClockPct"] ? std::clamp<int>([args[@"cpuClockPct"] intValue], 5, 400) : 100);
        cfg.shaders_accurate_mul =
            (args[@"shadersAccurateMul"] == nil || [args[@"shadersAccurateMul"] boolValue]) ? 1 : 0;
        cfg.custom_textures =
            (args[@"customTextures"] == nil || [args[@"customTextures"] boolValue]) ? 1 : 0;

        RBAzaharMetalSessionViewController* vc =
            [[RBAzaharMetalSessionViewController alloc] initWithCoreAPI:gCoreAPI
                                                             renderView:renderView];
        vc.resolutionScale = cfg.resolution_scale;
        vc.layoutMode = cfg.layout_mode;
        vc.swapScreens = (cfg.swap_screens != 0);
        vc.showHud = [args[@"showHud"] boolValue];
        __weak __typeof__(self) weakSelf = self;
        vc.onSessionEnded = ^(NSString* reason) {
            __strong __typeof__(weakSelf) s = weakSelf;
            if (!s) return;
            s->_activeVC = nil;
            [s emitEvent:@{@"event" : @"ended", @"reason" : reason ?: @"closed"}];
        };

        UIViewController* presenter = [self topPresentingViewController];
        if (!presenter) {
            gCoreAPI->release_render_view();
            result(@{
                @"success" : @NO,
                @"code" : @"NO_PRESENTER",
                @"message" : @"No active root view controller."
            });
            return;
        }
        _activeVC = vc;

        [presenter presentViewController:vc
                                animated:YES
                              completion:^{
                                  // Ensure layoutSubviews has synchronized CAMetalLayer drawableSize
                                  // on the main thread before kicking off Core_Boot asynchronously.
                                  [vc.view layoutIfNeeded];
                                  NSString* romCopy = [romPath copy];
                                  NSString* userCopy = [userDir copy];
                                  NSString* cacheCopy = [cacheDir copy];
                                  NSString* statesCopy = [statesDir copy];
                                  NSString* logCopy = [logPath copy];
                                  NeoAzaharMetalConfig bootCfgCopy = cfg;

                                  dispatch_async(
                                      dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                                          NeoAzaharMetalConfig bootCfg = bootCfgCopy;
                                          bootCfg.user_dir = userCopy.fileSystemRepresentation;
                                          bootCfg.cache_dir = cacheCopy.fileSystemRepresentation;
                                          bootCfg.states_dir = statesCopy.fileSystemRepresentation;
                                          bootCfg.log_path = logCopy.fileSystemRepresentation;
                                          char bootErr[512] = {0};
                                          const int rc =
                                              gCoreAPI->boot(romCopy.fileSystemRepresentation,
                                                             &bootCfg, bootErr, sizeof(bootErr));
                                          NSString* errMsg =
                                              (rc != 0)
                                                  ? ([NSString stringWithUTF8String:bootErr]
                                                         ?: @"AzaharMetalCore boot failed")
                                                  : nil;
                                          // Query effective CPU/JIT state verified by the Core after Load()
                                          // instead of trusting host jitInstalled!
                                          NeoAzaharMetalStats bootStats{};
                                          bootStats.size = sizeof(NeoAzaharMetalStats);
                                          const BOOL haveStats =
                                              (rc == 0 && gCoreAPI->get_stats &&
                                               gCoreAPI->get_stats(&bootStats) != 0);
                                          const BOOL realJitActive =
                                              haveStats &&
                                              ((bootStats.flags & NEO_N3DS_STAT_DYNARMIC_ACTIVE) != 0);
                                          const BOOL realFastInterp =
                                              haveStats &&
                                              ((bootStats.flags & NEO_N3DS_STAT_FASTINTERP_ACTIVE) != 0);
                                          const BOOL realShaderJit =
                                              haveStats &&
                                              ((bootStats.flags & NEO_N3DS_STAT_SHADER_JIT_ACTIVE) != 0);
                                          NSString* cpuModeStr =
                                              realJitActive ? @"dynarmic"
                                                            : (realFastInterp ? @"fastinterp"
                                                                              : @"interpreter");
                                          if (rc != 0) {
                                              char shutErr[128] = {0};
                                              gCoreAPI->shutdown(2000, shutErr, sizeof(shutErr));
                                          }
                                          NSString* verStr =
                                              [NSString stringWithUTF8String:gCoreAPI->engine_version]
                                                  ?: @"Azahar-Metal";
                                          dispatch_async(dispatch_get_main_queue(), ^{
                                              if (rc != 0) {
                                                  [vc restoreGameControllersAndCleanup];
                                                  [vc dismissViewControllerAnimated:YES
                                                                         completion:^{
                                                                             gCoreAPI->release_render_view();
                                                                             azahar_metal_jit_arena_release();
                                                                             self->_activeVC = nil;
                                                                             result(@{
                                                                                 @"success" : @NO,
                                                                                 @"code" : @"BOOT_FAILED",
                                                                                 @"message" : errMsg
                                                                             });
                                                                         }];
                                                  return;
                                              }
                                              [vc activateSessionInput];
                                              result(@{
                                                  @"success" : @YES,
                                                  @"jitActive" : @(realJitActive),
                                                  @"shaderJitActive" : @(realShaderJit),
                                                  @"cpuMode" : cpuModeStr,
                                                  @"jitCpuBlocks" : @(bootStats.jit_cpu_blocks),
                                                  @"resolutionScale" : @(bootCfg.resolution_scale),
                                                  @"coreVersion" : verStr
                                              });
                                          });
                                      });
                              }];
        return;
    }

    if ([method isEqualToString:@"stop"]) {
        if (_activeVC) {
            [_activeVC closeSessionWithReason:@"hostStop"];
        }
        result(@{@"success" : @YES});
        return;
    }

    result(FlutterMethodNotImplemented);
}

@end
