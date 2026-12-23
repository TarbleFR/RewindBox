#import "MeloNXOrientation.h"

#import <objc/runtime.h>

typedef UIInterfaceOrientationMask (*MeloNXOrientationIMP)(id, SEL, UIApplication *, UIWindow *);

/// Mask requested by the MeloNX game on screen (0: the app's own). Main thread only.
static UIInterfaceOrientationMask gGameMask = 0;
static NSMutableSet<NSString *> *gInstalledClasses;
static NSMutableSet<NSValue *> *gInstalledImplementations;
static id gRetainedDelegate;
static BOOL gInstalled = NO;

static SEL MeloNXOrientationSelector(void) {
  return @selector(application:supportedInterfaceOrientationsForWindow:);
}

static UIInterfaceOrientationMask MeloNXMaskFromNames(id names) {
  if (![names isKindOfClass:[NSArray class]]) return 0;
  UIInterfaceOrientationMask mask = 0;
  for (id name in (NSArray *)names) {
    if (![name isKindOfClass:[NSString class]]) continue;
    if ([name isEqualToString:@"UIInterfaceOrientationPortrait"]) {
      mask |= UIInterfaceOrientationMaskPortrait;
    } else if ([name isEqualToString:@"UIInterfaceOrientationPortraitUpsideDown"]) {
      mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
    } else if ([name isEqualToString:@"UIInterfaceOrientationLandscapeLeft"]) {
      mask |= UIInterfaceOrientationMaskLandscapeLeft;
    } else if ([name isEqualToString:@"UIInterfaceOrientationLandscapeRight"]) {
      mask |= UIInterfaceOrientationMaskLandscapeRight;
    }
  }
  return mask;
}

static UIInterfaceOrientationMask MeloNXInfoPlistMask(void) {
  static UIInterfaceOrientationMask mask = 0;
  static BOOL resolved = NO;
  if (resolved) return mask;
  NSDictionary<NSString *, id> *info = NSBundle.mainBundle.infoDictionary;
  BOOL iPad = UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
  UIInterfaceOrientationMask value = 0;
  if (iPad) value = MeloNXMaskFromNames(info[@"UISupportedInterfaceOrientations~ipad"]);
  if (value == 0) value = MeloNXMaskFromNames(info[@"UISupportedInterfaceOrientations"]);
  if (value == 0) value = iPad ? UIInterfaceOrientationMaskAll : UIInterfaceOrientationMaskAllButUpsideDown;
  mask = value;
  resolved = YES;
  return mask;
}

static void MeloNXRememberImplementation(IMP implementation) {
  if (implementation == NULL) return;
  if (gInstalledImplementations == nil) gInstalledImplementations = [NSMutableSet set];
  [gInstalledImplementations addObject:[NSValue valueWithPointer:(const void *)implementation]];
}

static BOOL MeloNXIsOurImplementation(IMP implementation) {
  if (implementation == NULL || gInstalledImplementations == nil) return NO;
  return [gInstalledImplementations containsObject:[NSValue valueWithPointer:(const void *)implementation]];
}

static BOOL MeloNXInstallOnClass(Class cls) {
  if (cls == Nil) return NO;
  NSString *name = NSStringFromClass(cls);
  if (gInstalledClasses == nil) gInstalledClasses = [NSMutableSet set];
  if ([gInstalledClasses containsObject:name]) return YES;
  SEL selector = MeloNXOrientationSelector();
  const char *types = "Q@:@@";
  Method own = NULL;
  unsigned int count = 0;
  Method *methods = class_copyMethodList(cls, &count);
  for (unsigned int index = 0; index < count; index++) {
    if (method_getName(methods[index]) == selector) {
      own = methods[index];
      break;
    }
  }
  free(methods);

  IMP replacement = NULL;
  if (own != NULL) {
    MeloNXOrientationIMP original = (MeloNXOrientationIMP)method_getImplementation(own);
    if (MeloNXIsOurImplementation((IMP)original)) {
      [gInstalledClasses addObject:name];
      return YES;
    }
    replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(id receiver, UIApplication *application,
                                                                          UIWindow *window) {
      UIInterfaceOrientationMask game = gGameMask;
      if (game != 0) return game;
      return original(receiver, selector, application, window);
    });
    method_setImplementation(own, replacement);
  } else {
    Method inherited = class_getInstanceMethod(cls, selector);
    MeloNXOrientationIMP superImplementation =
        inherited != NULL ? (MeloNXOrientationIMP)method_getImplementation(inherited) : NULL;
    if (superImplementation != NULL && MeloNXIsOurImplementation((IMP)superImplementation)) {
      [gInstalledClasses addObject:name];
      return YES;
    }
    if (inherited != NULL && method_getTypeEncoding(inherited) != NULL) types = method_getTypeEncoding(inherited);
    replacement = imp_implementationWithBlock(^UIInterfaceOrientationMask(id receiver, UIApplication *application,
                                                                          UIWindow *window) {
      UIInterfaceOrientationMask game = gGameMask;
      if (game != 0) return game;
      if (superImplementation != NULL) return superImplementation(receiver, selector, application, window);
      return MeloNXInfoPlistMask();
    });
    if (!class_addMethod(cls, selector, replacement, types)) {
      imp_removeBlock(replacement);
      return NO;
    }
  }
  MeloNXRememberImplementation(replacement);
  [gInstalledClasses addObject:name];
  return YES;
}

@interface MeloNXOrientationLoader : NSObject
@end

@implementation MeloNXOrientationLoader

+ (void)load {
  Class flutterDelegate = NSClassFromString(@"FlutterAppDelegate");
  if (flutterDelegate != Nil && MeloNXInstallOnClass(flutterDelegate)) gInstalled = YES;
}

@end

void MeloNXOrientationInstall(void) {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      MeloNXOrientationInstall();
    });
    return;
  }
  UIApplication *application = UIApplication.sharedApplication;
  id<UIApplicationDelegate> delegate = application.delegate;
  if (delegate == nil) return;
  Class cls = [(NSObject *)delegate class];
  SEL selector = MeloNXOrientationSelector();
  IMP current = class_getMethodImplementation(cls, selector);
  BOOL answers = [(NSObject *)delegate respondsToSelector:selector];
  if (answers && MeloNXIsOurImplementation(current)) {
    gInstalled = YES;
    return;
  }
  if (!MeloNXInstallOnClass(cls)) return;
  gInstalled = YES;
  gRetainedDelegate = delegate;
  application.delegate = nil;
  application.delegate = gRetainedDelegate;
}

static void MeloNXRefreshSupportedOrientations(void) {
  if (@available(iOS 16.0, *)) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
      if (![scene isKindOfClass:[UIWindowScene class]]) continue;
      for (UIWindow *window in ((UIWindowScene *)scene).windows) {
        UIViewController *root = window.rootViewController;
        if (root == nil) continue;
        [root setNeedsUpdateOfSupportedInterfaceOrientations];
        UIViewController *presented = root.presentedViewController;
        while (presented != nil) {
          [presented setNeedsUpdateOfSupportedInterfaceOrientations];
          presented = presented.presentedViewController;
        }
      }
    }
  }
}

void MeloNXOrientationSetGameMask(UIInterfaceOrientationMask mask) {
  if (!NSThread.isMainThread) {
    dispatch_async(dispatch_get_main_queue(), ^{
      MeloNXOrientationSetGameMask(mask);
    });
    return;
  }
  if (gGameMask == mask) return;
  gGameMask = mask;
  MeloNXRefreshSupportedOrientations();
}

UIInterfaceOrientationMask MeloNXOrientationGameMask(void) {
  return gGameMask;
}

BOOL MeloNXOrientationIsInstalled(void) {
  return gInstalled;
}
