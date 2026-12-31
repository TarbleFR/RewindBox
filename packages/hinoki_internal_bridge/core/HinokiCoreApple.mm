// SPDX-License-Identifier: GPL-2.0-or-later
// Apple Objective-C++ helpers isolated from Vita3K headers so <MacTypes.h>
// (Ptr) never clashes with Vita3K's Ptr<T>.
#import "HinokiCoreApple.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

namespace neo_hinoki_apple {

std::string default_resources_root() {
    @autoreleasepool {
        NSBundle *bundle = [NSBundle bundleWithIdentifier:@"com.neogamelab.neostation.HinokiCore"];
        if (!bundle) {
            NSString *fw = [NSBundle.mainBundle.privateFrameworksPath
                stringByAppendingPathComponent:@"HinokiCore.framework"];
            bundle = [NSBundle bundleWithPath:fw];
        }
        if (bundle && bundle.resourcePath.length > 0)
            return bundle.resourcePath.UTF8String;
        if (bundle && bundle.bundlePath.length > 0)
            return bundle.bundlePath.UTF8String;
    }
    return {};
}

std::string diagnostics_log_root() {
    @autoreleasepool {
        NSString *docs = NSSearchPathForDirectoriesInDomains(
            NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (!docs.length)
            return {};
        NSString *dir = [docs stringByAppendingPathComponent:@"Diagnostics/PSVita"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        return dir.UTF8String ? std::string(dir.UTF8String) : std::string{};
    }
}

std::string os_version_string() {
    @autoreleasepool {
        return NSProcessInfo.processInfo.operatingSystemVersionString.UTF8String ?: "iOS";
    }
}

bool volume_capacity(const std::string &path, uint64_t &total, uint64_t &available) {
    total = 0;
    available = 0;
    @autoreleasepool {
        if (path.empty())
            return false;
        NSString *nsPath = [NSString stringWithUTF8String:path.c_str()];
        if (!nsPath.length)
            return false;
        NSFileManager *fm = NSFileManager.defaultManager;
        while (![fm fileExistsAtPath:nsPath]) {
            NSString *parent = [nsPath stringByDeletingLastPathComponent];
            if (!parent.length || [parent isEqualToString:nsPath])
                return false;
            nsPath = parent;
        }
        NSURL *url = [NSURL fileURLWithPath:nsPath isDirectory:YES];
        if (!url)
            return false;
        NSError *err = nil;
        NSArray<NSURLResourceKey> *keys = @[
            NSURLVolumeTotalCapacityKey,
            NSURLVolumeAvailableCapacityForImportantUsageKey,
            NSURLVolumeAvailableCapacityKey,
        ];
        NSDictionary<NSURLResourceKey, id> *vals = [url resourceValuesForKeys:keys error:&err];
        if (!vals || err)
            return false;
        NSNumber *totalNum = vals[NSURLVolumeTotalCapacityKey];
        NSNumber *importantNum = vals[NSURLVolumeAvailableCapacityForImportantUsageKey];
        NSNumber *availNum = vals[NSURLVolumeAvailableCapacityKey];
        if (!totalNum || totalNum.unsignedLongLongValue == 0)
            return false;
        uint64_t tot = totalNum.unsignedLongLongValue;
        uint64_t avail = 0;
        if (importantNum && importantNum.longLongValue > 0) {
            avail = importantNum.unsignedLongLongValue;
        } else if (availNum && availNum.unsignedLongLongValue > 0) {
            avail = availNum.unsignedLongLongValue;
        }
        if (avail > tot)
            avail = tot;
        total = tot;
        available = avail;
        return true;
    }
}

void set_screen_always_on(bool on) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = on ? YES : NO;
    });
}

void run_on_main_sync(void (*fn)(void *), void *ctx) {
    if (!fn)
        return;
    if ([NSThread isMainThread]) {
        fn(ctx);
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            fn(ctx);
        });
    }
}

void log_line(const char *msg) {
    NSLog(@"%s", msg ? msg : "");
}

} // namespace neo_hinoki_apple

namespace {

// Match Vita3K's SceImeType / SceImeOption values without pulling Vita3K headers
// into Objective-C++ (avoids <MacTypes.h> Ptr clash).
constexpr uint32_t kImeTypeBasicLatin = 1;
constexpr uint32_t kImeTypeNumber = 2;
constexpr uint32_t kImeTypeExtendedNumber = 3;
constexpr uint32_t kImeTypeUrl = 4;
constexpr uint32_t kImeTypeMail = 5;

constexpr uint32_t kImeOptionMultiline = 0x01;
constexpr uint32_t kImeOptionNoAutoCap = 0x02;
constexpr uint32_t kImeOptionNoAssistance = 0x04;

NSString *HinokiSanitizeAndClamp(NSString *raw, NSUInteger maxLen, BOOL allowNewlines) {
    NSString *text = raw ?: @"";
    if (!allowNewlines &&
        ([text containsString:@"\n"] || [text containsString:@"\r"])) {
        text = [[text stringByReplacingOccurrencesOfString:@"\r" withString:@""]
                stringByReplacingOccurrencesOfString:@"\n" withString:@""];
    }
    if (maxLen > 0 && text.length > maxLen) {
        NSUInteger cut = maxLen;
        if (cut > 0) {
            unichar last = [text characterAtIndex:cut - 1];
            if (last >= 0xD800 && last <= 0xDBFF)
                --cut;
        }
        text = [text substringToIndex:cut];
    }
    return text;
}

NSString *HinokiLocalizedCancelTitle(void) {
    NSString *lang = [NSLocale preferredLanguages].firstObject.lowercaseString ?: @"en";
    if ([lang hasPrefix:@"fr"]) return @"Annuler";
    if ([lang hasPrefix:@"es"]) return @"Cancelar";
    if ([lang hasPrefix:@"de"]) return @"Abbrechen";
    if ([lang hasPrefix:@"it"]) return @"Annulla";
    if ([lang hasPrefix:@"pt"]) return @"Cancelar";
    if ([lang hasPrefix:@"ja"]) return @"キャンセル";
    if ([lang hasPrefix:@"ko"]) return @"취소";
    if ([lang hasPrefix:@"zh"]) return @"取消";
    if ([lang hasPrefix:@"ru"]) return @"Отмена";
    if ([lang hasPrefix:@"nl"]) return @"Annuleren";
    if ([lang hasPrefix:@"pl"]) return @"Anuluj";
    if ([lang hasPrefix:@"tr"]) return @"İptal";
    return @"Cancel";
}

UIViewController *HinokiActiveTopViewController(void) {
    UIWindow *keyWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class])
            continue;
        if (scene.activationState != UISceneActivationStateForegroundActive)
            continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow && !w.isHidden) {
                keyWindow = w;
                break;
            }
        }
        if (keyWindow)
            break;
    }
    UIViewController *vc = keyWindow.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

} // namespace

@interface RBHinokiImeTextFieldDelegate : NSObject <UITextFieldDelegate>
@property(nonatomic, assign) uint64_t token;
@property(nonatomic, assign) NSUInteger maxLength;
@property(nonatomic, assign) BOOL allowNewlines;
@property(nonatomic, assign) BOOL finished;
@property(nonatomic, assign) neo_hinoki_apple::ImeInputCallbacks callbacks;
@property(nonatomic, weak) UIAlertController *alert;
@property(nonatomic, weak) UITextField *textField;
- (void)textDidChange:(UITextField *)tf;
- (void)finishFromActionSubmit;
- (void)finishFromActionCancel;
- (void)commitAndDismiss;
@end

static __weak UIAlertController *gActiveImeAlert = nil;
static RBHinokiImeTextFieldDelegate *gActiveImeDelegate = nil;
static uint64_t gActiveImeToken = 0;

@implementation RBHinokiImeTextFieldDelegate

- (void)clearActiveIfCurrent {
    if (gActiveImeToken == self.token) {
        gActiveImeAlert = nil;
        gActiveImeDelegate = nil;
        gActiveImeToken = 0;
    }
}

- (void)textDidChange:(UITextField *)tf {
    if (self.finished || !tf)
        return;
    if (tf.markedTextRange != nil)
        return;
    NSString *clamped = HinokiSanitizeAndClamp(tf.text, self.maxLength, self.allowNewlines);
    if (![clamped isEqualToString:(tf.text ?: @"")]) {
        tf.text = clamped;
    }
    if (self.callbacks.on_change) {
        self.callbacks.on_change(self.token, clamped.UTF8String ?: "");
    }
}

- (BOOL)textField:(UITextField *)tf
    shouldChangeCharactersInRange:(NSRange)range
                replacementString:(NSString *)string {
    if (self.finished)
        return NO;
    if (!self.allowNewlines &&
        ([string isEqualToString:@"\n"] || [string isEqualToString:@"\r"])) {
        [self commitAndDismiss];
        return NO;
    }
    if (tf.markedTextRange != nil || string.length == 0 || self.maxLength == 0)
        return YES;
    NSString *current = tf.text ?: @"";
    if (range.location + range.length > current.length)
        return NO;
    NSUInteger nextLen = current.length - range.length + string.length;
    if (nextLen <= self.maxLength)
        return YES;
    NSUInteger allowed = self.maxLength - (current.length - range.length);
    if (allowed == 0)
        return NO;
    NSString *trimmed = HinokiSanitizeAndClamp(string, allowed, self.allowNewlines);
    if (trimmed.length == 0)
        return NO;
    NSString *updated = [current stringByReplacingCharactersInRange:range withString:trimmed];
    tf.text = updated;
    if (self.callbacks.on_change) {
        self.callbacks.on_change(self.token, updated.UTF8String ?: "");
    }
    return NO;
}

- (BOOL)textFieldShouldReturn:(UITextField *)tf {
    (void)tf;
    [self commitAndDismiss];
    return NO;
}

- (void)finishFromActionSubmit {
    if (self.finished)
        return;
    self.finished = YES;
    NSString *finalText = HinokiSanitizeAndClamp(self.textField.text, self.maxLength, self.allowNewlines);
    [self clearActiveIfCurrent];
    if (self.callbacks.on_submit) {
        self.callbacks.on_submit(self.token, finalText.UTF8String ?: "");
    }
}

- (void)finishFromActionCancel {
    if (self.finished)
        return;
    self.finished = YES;
    [self clearActiveIfCurrent];
    if (self.callbacks.on_cancel) {
        self.callbacks.on_cancel(self.token);
    }
}

- (void)commitAndDismiss {
    if (self.finished)
        return;
    self.finished = YES;
    UIAlertController *alert = self.alert;
    [alert.view endEditing:YES];
    NSString *finalText = HinokiSanitizeAndClamp(self.textField.text, self.maxLength, self.allowNewlines);
    [self clearActiveIfCurrent];
    if (alert && alert.presentingViewController) {
        [alert dismissViewControllerAnimated:YES completion:nil];
    }
    if (self.callbacks.on_submit) {
        self.callbacks.on_submit(self.token, finalText.UTF8String ?: "");
    }
}

@end

namespace neo_hinoki_apple {

void present_ime_input(const ImeInputRequest &request, const ImeInputCallbacks &callbacks) {
    const ImeInputRequest req = request;
    const ImeInputCallbacks cbs = callbacks;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (gActiveImeAlert != nil) {
                if (cbs.on_presented)
                    cbs.on_presented(req.token, false);
                return;
            }
            UIViewController *topVC = HinokiActiveTopViewController();
            if (!topVC ||
                topVC.isBeingPresented ||
                topVC.isBeingDismissed ||
                [topVC isKindOfClass:UIAlertController.class] ||
                [topVC isKindOfClass:UINavigationController.class]) {
                if (cbs.on_presented)
                    cbs.on_presented(req.token, false);
                return;
            }

            NSString *title = req.title.empty()
                ? @"PS Vita"
                : [NSString stringWithUTF8String:req.title.c_str()];
            if (!title.length)
                title = @"PS Vita";

            UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                           message:nil
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            alert.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

            RBHinokiImeTextFieldDelegate *delegate = [[RBHinokiImeTextFieldDelegate alloc] init];
            delegate.token = req.token;
            delegate.maxLength = req.max_length;
            delegate.allowNewlines = (req.ime_option & kImeOptionMultiline) != 0;
            delegate.callbacks = cbs;
            delegate.alert = alert;

            NSString *initial = req.initial_text.empty()
                ? @""
                : ([NSString stringWithUTF8String:req.initial_text.c_str()] ?: @"");

            [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                delegate.textField = tf;
                tf.text = HinokiSanitizeAndClamp(initial, req.max_length, delegate.allowNewlines);
                tf.clearButtonMode = UITextFieldViewModeWhileEditing;
                tf.delegate = delegate;
                [tf addTarget:delegate
                       action:@selector(textDidChange:)
             forControlEvents:UIControlEventEditingChanged];

                switch (req.ime_type) {
                case kImeTypeBasicLatin:
                    tf.keyboardType = UIKeyboardTypeASCIICapable;
                    break;
                case kImeTypeNumber:
                    tf.keyboardType = UIKeyboardTypeNumberPad;
                    break;
                case kImeTypeExtendedNumber:
                    tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
                    break;
                case kImeTypeUrl:
                    tf.keyboardType = UIKeyboardTypeURL;
                    break;
                case kImeTypeMail:
                    tf.keyboardType = UIKeyboardTypeEmailAddress;
                    break;
                default:
                    tf.keyboardType = UIKeyboardTypeDefault;
                    break;
                }

                if (req.confirm_label == "Send") {
                    tf.returnKeyType = UIReturnKeySend;
                } else if (req.confirm_label == "Search") {
                    tf.returnKeyType = UIReturnKeySearch;
                } else if (req.confirm_label == "Go") {
                    tf.returnKeyType = UIReturnKeyGo;
                } else {
                    tf.returnKeyType = UIReturnKeyDone;
                }

                if (req.ime_option & kImeOptionNoAutoCap) {
                    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
                }
                if (req.ime_option & kImeOptionNoAssistance) {
                    tf.autocorrectionType = UITextAutocorrectionTypeNo;
                    tf.spellCheckingType = UITextSpellCheckingTypeNo;
                }
            }];

            if (req.cancelable) {
                UIAlertAction *cancelAction = [UIAlertAction
                    actionWithTitle:HinokiLocalizedCancelTitle()
                              style:UIAlertActionStyleCancel
                            handler:^(UIAlertAction *action) {
                                (void)action;
                                [delegate finishFromActionCancel];
                            }];
                [alert addAction:cancelAction];
            }

            UIAlertAction *okAction = [UIAlertAction
                actionWithTitle:@"OK"
                          style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *action) {
                            (void)action;
                            [delegate finishFromActionSubmit];
                        }];
            [alert addAction:okAction];
            alert.preferredAction = okAction;

            gActiveImeAlert = alert;
            gActiveImeDelegate = delegate;
            gActiveImeToken = req.token;

            [topVC presentViewController:alert
                                animated:YES
                              completion:^{
                                  if (gActiveImeToken == req.token && !delegate.finished) {
                                      [delegate.textField becomeFirstResponder];
                                  }
                              }];
            if (cbs.on_presented)
                cbs.on_presented(req.token, true);
        }
    });
}

void dismiss_ime_input(uint64_t token) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            if (token != 0 && gActiveImeToken != token)
                return;
            UIAlertController *alert = gActiveImeAlert;
            RBHinokiImeTextFieldDelegate *delegate = gActiveImeDelegate;
            if (delegate)
                delegate.finished = YES;
            gActiveImeAlert = nil;
            gActiveImeDelegate = nil;
            gActiveImeToken = 0;
            if (alert) {
                [alert.view endEditing:YES];
                if (alert.presentingViewController) {
                    [alert dismissViewControllerAnimated:YES completion:nil];
                }
            }
        }
    });
}

} // namespace neo_hinoki_apple
