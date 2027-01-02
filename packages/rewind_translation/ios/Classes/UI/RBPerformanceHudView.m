#import "../Public/RewindTranslation.h"

#include <mach/mach.h>
#include <math.h>
#include <os/lock.h>
#include <string.h>

static const NSUInteger RBPerfHudFpsCapacity = 60u;
static const NSUInteger RBPerfHudFrameTimeCapacity = 120u;

@implementation RBPerformanceHudSnapshot

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _fps = -1.0;
    _presentedFps = -1.0;
    _targetFps = -1.0;
    _displayRefreshHz = -1.0;
    _speedPercent = -1.0;
    _gpuMs = -1.0;
    _gpuEffectiveMaxClockMs = -1.0;
    _p99Ms = -1.0;
    _frameMs = -1.0;
    _cpuPercent = -1.0;
    _gpuPercent = -1.0;
    _ramMb = -1.0;
    _thermalState = -1;
    return self;
}

@end

@implementation RBPerformanceHudView {
    UILabel *_primaryLabel;
    UILabel *_timingLabel;
    UILabel *_systemLabel;
    double _fpsSamples[RBPerfHudFpsCapacity];
    double _presentedFpsSamples[RBPerfHudFpsCapacity];
    NSUInteger _sampleHead;
    NSUInteger _sampleCount;
    double _lastFps;
    double _lastPresentedFps;
    double _lastSpeedPercent;
    double _lastTargetFps;
    double _frameTimeSamples[RBPerfHudFrameTimeCapacity];
    NSUInteger _frameTimeHead;
    NSUInteger _frameTimeCount;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    [self commonInit];
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (!self) return nil;
    [self commonInit];
    return self;
}

- (void)commonInit {
    self.opaque = NO;
    self.backgroundColor = [UIColor colorWithWhite:0.035 alpha:0.84];
    self.layer.cornerRadius = 10.0;
    self.layer.borderWidth = 0.75;
    self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16].CGColor;
    self.clipsToBounds = YES;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitStaticText;
    self.accessibilityIdentifier = @"rewindbox.performance.hud";

    _primaryLabel = [self makeLabelWithSize:11.5 weight:UIFontWeightBold];
    _timingLabel = [self makeLabelWithSize:10.0 weight:UIFontWeightMedium];
    _timingLabel.minimumScaleFactor = 0.62;
    _timingLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
    _systemLabel = [self makeLabelWithSize:10.0 weight:UIFontWeightMedium];

    _primaryAccessibilityIdentifier = @"rewindbox.performance.primary";
    _timingAccessibilityIdentifier = @"rewindbox.performance.timing";
    _systemAccessibilityIdentifier = @"rewindbox.performance.system";
    _primaryLabel.accessibilityIdentifier = _primaryAccessibilityIdentifier;
    _timingLabel.accessibilityIdentifier = _timingAccessibilityIdentifier;
    _systemLabel.accessibilityIdentifier = _systemAccessibilityIdentifier;

    [self reset];
}

- (void)setPrimaryAccessibilityIdentifier:(NSString *)primaryAccessibilityIdentifier {
    _primaryAccessibilityIdentifier = [primaryAccessibilityIdentifier copy] ?: @"rewindbox.performance.primary";
    _primaryLabel.accessibilityIdentifier = _primaryAccessibilityIdentifier;
}

- (void)setTimingAccessibilityIdentifier:(NSString *)timingAccessibilityIdentifier {
    _timingAccessibilityIdentifier = [timingAccessibilityIdentifier copy] ?: @"rewindbox.performance.timing";
    _timingLabel.accessibilityIdentifier = _timingAccessibilityIdentifier;
}

- (void)setSystemAccessibilityIdentifier:(NSString *)systemAccessibilityIdentifier {
    _systemAccessibilityIdentifier = [systemAccessibilityIdentifier copy] ?: @"rewindbox.performance.system";
    _systemLabel.accessibilityIdentifier = _systemAccessibilityIdentifier;
}

- (UILabel *)makeLabelWithSize:(CGFloat)size weight:(UIFontWeight)weight {
    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectZero];
    lbl.font = [UIFont monospacedDigitSystemFontOfSize:size weight:weight];
    lbl.textColor = [UIColor whiteColor];
    lbl.adjustsFontSizeToFitWidth = YES;
    lbl.minimumScaleFactor = 0.68;
    lbl.isAccessibilityElement = NO;
    [self addSubview:lbl];
    return lbl;
}

- (CGSize)intrinsicContentSize {
    return CGSizeMake(258.0, 102.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    const CGFloat padX = 8.0;
    const CGFloat availW = MAX(1.0, self.bounds.size.width - padX * 2.0);
    _primaryLabel.frame = CGRectMake(padX, 5.0, availW, 15.0);
    _timingLabel.frame = CGRectMake(padX, 21.0, availW, 13.0);
    _systemLabel.frame = CGRectMake(padX, 35.0, availW, 13.0);
    [self setNeedsDisplay];
}

static NSString *RBPerfHudResolveLocale(NSString * _Nullable explicitLocale,
                                        NSString * _Nullable fallbackLocale) {
    if (explicitLocale.length > 0) return explicitLocale;
    if (fallbackLocale.length > 0) return fallbackLocale;
    NSString *preferred = NSLocale.preferredLanguages.firstObject;
    return preferred.length > 0 ? preferred : @"en";
}

static NSString *RBPerfHudCanonicalLocale(NSString * _Nullable localeId) {
    NSString *lower = [[localeId ?: @"en" stringByReplacingOccurrencesOfString:@"-" withString:@"_"] lowercaseString];
    if ([lower hasPrefix:@"zh_hant"] || [lower hasPrefix:@"zh_tw"] ||
        [lower hasPrefix:@"zh_hk"] || [lower hasPrefix:@"zh_mo"]) {
        return @"zh_Hant";
    }
    if ([lower hasPrefix:@"zh"]) return @"zh";
    NSString *lang = [lower componentsSeparatedByString:@"_"].firstObject ?: @"en";
    static NSSet<NSString *> *supported;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        supported = [NSSet setWithArray:@[ @"en", @"fr", @"de", @"es", @"it", @"pt",
                                           @"ru", @"id", @"ja", @"ko", @"zh", @"zh_Hant" ]];
    });
    return [supported containsObject:lang] ? lang : @"en";
}

static NSString *RBPerfHudStartingText(NSString * _Nullable localeId) {
    NSString *code = RBPerfHudCanonicalLocale(localeId);
    static NSDictionary<NSString *, NSString *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en" : @"starting…",
            @"fr" : @"démarrage…",
            @"de" : @"Startet…",
            @"es" : @"iniciando…",
            @"it" : @"avvio…",
            @"pt" : @"iniciando…",
            @"ru" : @"запуск…",
            @"id" : @"memulai…",
            @"ja" : @"起動中…",
            @"ko" : @"시작 중…",
            @"zh" : @"启动中…",
            @"zh_Hant" : @"啟動中…",
        };
    });
    return table[code] ?: @"starting…";
}

- (void)setEngineName:(NSString *)engineName {
    _engineName = [engineName copy];
    if (_sampleCount == 0 && _lastFps <= 0.0) {
        [self updateStartupPlaceholders];
    }
}

- (void)setLocaleIdentifier:(NSString *)localeIdentifier {
    _localeIdentifier = [localeIdentifier copy];
    if (_sampleCount == 0 && _lastFps <= 0.0) {
        [self updateStartupPlaceholders];
    }
}

- (void)updateStartupPlaceholders {
    NSString *title = _engineName.length > 0 ? _engineName : @"RewindBox";
    NSString *localeId = RBPerfHudResolveLocale(self.localeIdentifier, nil);
    _primaryLabel.text = [NSString stringWithFormat:@"%@ · %@", title, RBPerfHudStartingText(localeId)];
    _primaryLabel.textColor = [UIColor colorWithWhite:0.90 alpha:1.0];
    _timingLabel.text = @"GPU — ms · p99 — ms";
    _systemLabel.attributedText =
        [[NSAttributedString alloc] initWithString:@"RAM — · Therm: —"
                                        attributes:@{
                                            NSForegroundColorAttributeName :
                                                [UIColor colorWithWhite:0.78 alpha:1.0]
                                        }];
    self.accessibilityValue = [NSString stringWithFormat:@"%@. %@. %@",
                                                         _primaryLabel.text,
                                                         _timingLabel.text,
                                                         _systemLabel.attributedText.string];
}

- (void)reset {
    _sampleHead = 0;
    _sampleCount = 0;
    _lastFps = 0.0;
    _lastPresentedFps = -1.0;
    _lastSpeedPercent = -1.0;
    _lastTargetFps = -1.0;
    memset(_fpsSamples, 0, sizeof(_fpsSamples));
    memset(_presentedFpsSamples, 0, sizeof(_presentedFpsSamples));
    _frameTimeHead = 0;
    _frameTimeCount = 0;
    [self updateStartupPlaceholders];
    [self setNeedsDisplay];
}

- (void)recordFrameTimeMs:(double)frameTimeMs {
    if (!isfinite(frameTimeMs) || frameTimeMs <= 0.0 || frameTimeMs > 5000.0) {
        return;
    }
    _frameTimeSamples[_frameTimeHead] = frameTimeMs;
    _frameTimeHead = (_frameTimeHead + 1u) % RBPerfHudFrameTimeCapacity;
    if (_frameTimeCount < RBPerfHudFrameTimeCapacity) {
        _frameTimeCount++;
    }
}

- (double)computedP99Ms {
    if (_frameTimeCount < 2u) {
        return -1.0;
    }
    double sorted[RBPerfHudFrameTimeCapacity];
    const NSUInteger n = _frameTimeCount;
    const NSUInteger start = (_frameTimeHead + RBPerfHudFrameTimeCapacity - n) % RBPerfHudFrameTimeCapacity;
    for (NSUInteger i = 0; i < n; ++i) {
        sorted[i] = _frameTimeSamples[(start + i) % RBPerfHudFrameTimeCapacity];
    }
    for (NSUInteger i = 1; i < n; ++i) {
        const double key = sorted[i];
        NSInteger j = (NSInteger)i - 1;
        while (j >= 0 && sorted[j] > key) {
            sorted[j + 1] = sorted[j];
            j--;
        }
        sorted[j + 1] = key;
    }
    NSUInteger idx = (NSUInteger)ceil(0.99 * (double)n);
    if (idx > 0) idx--;
    if (idx >= n) idx = n - 1u;
    return sorted[idx];
}

static UIColor *RBPerfHudColorForMetrics(double fps, double speedPercent, double targetFps) {
    if (isfinite(speedPercent) && speedPercent > 0.0) {
        return [RBPerformanceHudView fpsColorForValue:fps speedPercent:speedPercent];
    }
    if (isfinite(targetFps) && targetFps > 0.0) {
        return [RBPerformanceHudView fpsColorForValue:fps speedPercent:(fps / targetFps) * 100.0];
    }
    return [RBPerformanceHudView fpsColorForValue:fps];
}

- (void)updateWithSnapshot:(RBPerformanceHudSnapshot *)snapshot {
    if (!snapshot) return;
    if (snapshot.engineName.length > 0 && ![snapshot.engineName isEqualToString:_engineName]) {
        _engineName = [snapshot.engineName copy];
    }

    const BOOL validFps = isfinite(snapshot.fps) && snapshot.fps >= 0.0;
    const double fps = validFps ? snapshot.fps : 0.0;
    const BOOL hasSpeed = isfinite(snapshot.speedPercent) && snapshot.speedPercent >= 0.0;
    const unsigned speedPct = hasSpeed ? (unsigned)(snapshot.speedPercent + 0.5) : 0u;
    const BOOL hasFrameGen = isfinite(snapshot.presentedFps) && snapshot.presentedFps > 0.0 &&
                             validFps && snapshot.presentedFps > fps + 1.0;

    NSMutableArray<NSString *> *primaryParts = [NSMutableArray arrayWithCapacity:5];
    if (!validFps) {
        [primaryParts addObject:@"— FPS"];
    } else if (hasFrameGen) {
        [primaryParts addObject:[NSString stringWithFormat:@"%.1f→%.0f FPS", fps, snapshot.presentedFps]];
    } else {
        [primaryParts addObject:[NSString stringWithFormat:@"%.1f FPS", fps]];
    }
    if (hasSpeed) {
        [primaryParts addObject:[NSString stringWithFormat:@"%u%%", speedPct]];
    }
    if (snapshot.resolutionText.length > 0) {
        [primaryParts addObject:snapshot.resolutionText];
    }
    if (snapshot.cpuModeText.length > 0) {
        [primaryParts addObject:snapshot.cpuModeText];
    }
    if (snapshot.graphicsApiText.length > 0) {
        [primaryParts addObject:snapshot.graphicsApiText];
    }

    const double effectiveSpeed = (hasSpeed && snapshot.speedPercent > 0.0) ? snapshot.speedPercent : -1.0;
    const double effectiveTarget = (isfinite(snapshot.targetFps) && snapshot.targetFps > 0.0)
                                       ? snapshot.targetFps
                                       : _lastTargetFps;
    _primaryLabel.text = [primaryParts componentsJoinedByString:@" · "];
    _primaryLabel.textColor = (validFps && fps > 0.0)
                                  ? RBPerfHudColorForMetrics(fps, effectiveSpeed, effectiveTarget)
                                  : [UIColor colorWithWhite:0.90 alpha:1.0];

    const BOOL hasDisplayHz = isfinite(snapshot.displayRefreshHz) && snapshot.displayRefreshHz > 1.0;
    if (snapshot.timingText.length > 0) {
        if (hasDisplayHz && ![snapshot.timingText containsString:@"Hz"]) {
            _timingLabel.text = [NSString stringWithFormat:@"%@ · %.0f Hz", snapshot.timingText, snapshot.displayRefreshHz];
        } else {
            _timingLabel.text = snapshot.timingText;
        }
    } else {
        const BOOL hasGpuMs = isfinite(snapshot.gpuMs) && snapshot.gpuMs >= 0.0;
        const BOOL hasFrameMs = isfinite(snapshot.frameMs) && snapshot.frameMs >= 0.0;
        const BOOL hasCpuPct = isfinite(snapshot.cpuPercent) && snapshot.cpuPercent >= 0.0;
        const BOOL hasGpuPct = isfinite(snapshot.gpuPercent) && snapshot.gpuPercent >= 0.0;
        const double effP99 = (isfinite(snapshot.p99Ms) && snapshot.p99Ms >= 0.0)
                                  ? snapshot.p99Ms
                                  : [self computedP99Ms];
        const BOOL hasP99 = isfinite(effP99) && effP99 >= 0.0;

        NSMutableArray<NSString *> *timingParts = [NSMutableArray arrayWithCapacity:4];
        if (hasGpuMs) {
            const BOOL hasDvfsEffective =
                snapshot.gpuMs > 0.0 &&
                isfinite(snapshot.gpuEffectiveMaxClockMs) &&
                snapshot.gpuEffectiveMaxClockMs > 0.0 &&
                snapshot.gpuMs >= snapshot.gpuEffectiveMaxClockMs * 1.15;
            if (hasDvfsEffective) {
                [timingParts addObject:[NSString stringWithFormat:@"GPU %.1f ms (~%.1f @max)",
                                                                  snapshot.gpuMs,
                                                                  snapshot.gpuEffectiveMaxClockMs]];
            } else {
                [timingParts addObject:[NSString stringWithFormat:@"GPU %.1f ms", snapshot.gpuMs]];
            }
            if (hasP99) {
                [timingParts addObject:[NSString stringWithFormat:@"p99 %.1f ms", effP99]];
            } else if (hasCpuPct) {
                [timingParts addObject:[NSString stringWithFormat:@"CPU %.0f%%", snapshot.cpuPercent]];
            } else {
                [timingParts addObject:@"p99 — ms"];
            }
        } else if (hasGpuPct || hasCpuPct) {
            if (hasCpuPct) {
                [timingParts addObject:[NSString stringWithFormat:@"CPU %.0f%%", snapshot.cpuPercent]];
            }
            if (hasGpuPct) {
                [timingParts addObject:[NSString stringWithFormat:@"GPU %.0f%%", snapshot.gpuPercent]];
            } else if (hasFrameMs) {
                [timingParts addObject:[NSString stringWithFormat:@"Frame %.1f ms", snapshot.frameMs]];
            }
            if (hasP99) {
                [timingParts addObject:[NSString stringWithFormat:@"p99 %.1f ms", effP99]];
            } else if (!hasGpuPct) {
                [timingParts addObject:@"GPU — ms"];
            }
        } else if (hasFrameMs || hasP99) {
            if (hasFrameMs) {
                [timingParts addObject:[NSString stringWithFormat:@"Frame %.1f ms", snapshot.frameMs]];
            } else {
                [timingParts addObject:@"GPU — ms"];
            }
            [timingParts addObject:hasP99
                                       ? [NSString stringWithFormat:@"p99 %.1f ms", effP99]
                                       : @"p99 — ms"];
        } else {
            [timingParts addObject:@"GPU — ms"];
            [timingParts addObject:@"p99 — ms"];
        }
        if (hasDisplayHz) {
            [timingParts addObject:[NSString stringWithFormat:@"%.0f Hz", snapshot.displayRefreshHz]];
        }
        _timingLabel.text = [timingParts componentsJoinedByString:@" · "];
    }

    NSString *localeId = RBPerfHudResolveLocale(snapshot.localeIdentifier, self.localeIdentifier);
    const BOOL isFrench = [RBPerfHudCanonicalLocale(localeId) isEqualToString:@"fr"];
    const double ramMb = (isfinite(snapshot.ramMb) && snapshot.ramMb > 0.0)
                             ? snapshot.ramMb
                             : [RBPerformanceHudView processFootprintMB];
    NSString *ramText = nil;
    if (ramMb >= 1024.0) {
        ramText = [NSString stringWithFormat:@"RAM %.2f %@", ramMb / 1024.0, isFrench ? @"Go" : @"GB"];
    } else if (ramMb > 0.0) {
        ramText = [NSString stringWithFormat:@"RAM %.0f %@", ramMb, isFrench ? @"Mo" : @"MB"];
    } else {
        ramText = @"RAM —";
    }

    const NSInteger rawThermal = (snapshot.thermalState >= 0)
                                     ? snapshot.thermalState
                                     : (NSInteger)NSProcessInfo.processInfo.thermalState;
    const NSInteger thermalIdx = MAX((NSInteger)0, MIN((NSInteger)3, rawThermal));
    NSString *thermalName = [RBPerformanceHudView thermalDisplayNameForState:thermalIdx localeIdentifier:localeId];
    NSString *thermalText = [NSString stringWithFormat:@"Therm: %@", thermalName];
    UIColor *thermalColor = [RBPerformanceHudView thermalColorForState:thermalIdx];
    UIColor *neutralColor = [UIColor colorWithWhite:0.86 alpha:1.0];

    NSMutableAttributedString *sysAttr = [[NSMutableAttributedString alloc]
        initWithString:ramText
            attributes:@{NSForegroundColorAttributeName : neutralColor}];
    if (snapshot.secondarySystemText.length > 0) {
        [sysAttr appendAttributedString:[[NSAttributedString alloc]
                                            initWithString:@" · "
                                                attributes:@{NSForegroundColorAttributeName : neutralColor}]];
        UIColor *secColor = snapshot.highlightSecondarySystem
                                ? [UIColor colorWithRed:0.35 green:0.94 blue:0.54 alpha:1.0]
                                : neutralColor;
        [sysAttr appendAttributedString:[[NSAttributedString alloc]
                                            initWithString:snapshot.secondarySystemText
                                                attributes:@{NSForegroundColorAttributeName : secColor}]];
    }
    [sysAttr appendAttributedString:[[NSAttributedString alloc]
                                        initWithString:@" · "
                                            attributes:@{NSForegroundColorAttributeName : neutralColor}]];
    [sysAttr appendAttributedString:[[NSAttributedString alloc]
                                        initWithString:thermalText
                                            attributes:@{NSForegroundColorAttributeName : thermalColor}]];
    _systemLabel.attributedText = sysAttr;

    self.accessibilityValue = [NSString stringWithFormat:@"%@. %@. %@",
                                                         _primaryLabel.text ?: @"",
                                                         _timingLabel.text ?: @"",
                                                         sysAttr.string ?: @""];

    if (isfinite(snapshot.targetFps) && snapshot.targetFps > 0.0) {
        _lastTargetFps = snapshot.targetFps;
    }
    if (validFps && fps > 0.0) {
        _fpsSamples[_sampleHead] = fps;
        _presentedFpsSamples[_sampleHead] = hasFrameGen ? snapshot.presentedFps : 0.0;
        _sampleHead = (_sampleHead + 1u) % RBPerfHudFpsCapacity;
        if (_sampleCount < RBPerfHudFpsCapacity) {
            _sampleCount++;
        }
        _lastFps = fps;
        _lastPresentedFps = hasFrameGen ? snapshot.presentedFps : -1.0;
        _lastSpeedPercent = effectiveSpeed;
    }
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    [super drawRect:rect];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    const CGRect graph = CGRectMake(26.0,
                                    52.0,
                                    MAX(0.0, self.bounds.size.width - 34.0),
                                    MAX(0.0, self.bounds.size.height - 58.0));
    if (graph.size.width <= 4.0 || graph.size.height <= 4.0) return;

    const double inferredTarget =
        (isfinite(_lastTargetFps) && _lastTargetFps > 0.0)
            ? _lastTargetFps
            : ((_lastFps > 0.0 && isfinite(_lastSpeedPercent) && _lastSpeedPercent >= 20.0)
                   ? (_lastFps / (_lastSpeedPercent / 100.0))
                   : 60.0);
    const BOOL isPal50 = (inferredTarget >= 45.0 && inferredTarget <= 54.0);
    const NSUInteger cap = RBPerfHudFpsCapacity;
    const NSUInteger start = (_sampleHead + cap - _sampleCount) % cap;
    double maxNative = 0.0;
    double maxPresented = 0.0;
    BOOL hasAnyPresented = NO;
    for (NSUInteger i = 0; i < _sampleCount; ++i) {
        const NSUInteger slot = (start + i) % cap;
        const double val = _fpsSamples[slot];
        if (val > maxNative) maxNative = val;
        const double pres = _presentedFpsSamples[slot];
        if (pres > 0.0) {
            hasAnyPresented = YES;
            if (pres > maxPresented) maxPresented = pres;
        }
    }
    const double dataPeak = fmax(maxNative, maxPresented);
    const BOOL isHighRate = (dataPeak > (isPal50 ? 55.0 : 65.0)) ||
                            (isfinite(_lastPresentedFps) && _lastPresentedFps > (isPal50 ? 55.0 : 65.0));
    double peakFps = isHighRate
                         ? (isPal50 ? 105.0 : 125.0)
                         : (isPal50 ? 55.0 : 65.0);
    if (dataPeak > peakFps) peakFps = dataPeak;
    const double maxFps = ceil(peakFps / 5.0) * 5.0;

    NSMutableParagraphStyle *axisStyle = [[NSMutableParagraphStyle alloc] init];
    axisStyle.alignment = NSTextAlignmentRight;
    NSDictionary *axisAttrs = @{
        NSFontAttributeName : [UIFont monospacedDigitSystemFontOfSize:8.5 weight:UIFontWeightRegular],
        NSForegroundColorAttributeName : [UIColor colorWithWhite:0.65 alpha:1.0],
        NSParagraphStyleAttributeName : axisStyle,
    };

    const CGFloat dashLengths[2] = {2.5, 2.5};
    double refs[2];
    if (isHighRate) {
        refs[0] = isPal50 ? 100.0 : 120.0;
        refs[1] = isPal50 ? 50.0 : 60.0;
    } else {
        refs[0] = isPal50 ? 50.0 : 60.0;
        refs[1] = isPal50 ? 25.0 : 30.0;
    }
    for (NSUInteger rIdx = 0; rIdx < 2; ++rIdx) {
        const double refFps = refs[rIdx];
        double ratio = refFps / maxFps;
        if (ratio < 0.0) ratio = 0.0;
        if (ratio > 1.0) ratio = 1.0;
        const CGFloat y = CGRectGetMaxY(graph) - graph.size.height * (CGFloat)ratio;
        CGContextSaveGState(ctx);
        CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithWhite:1.0 alpha:0.20].CGColor);
        CGContextSetLineWidth(ctx, 0.5);
        CGContextSetLineDash(ctx, 0.0, dashLengths, 2);
        CGContextMoveToPoint(ctx, CGRectGetMinX(graph), y);
        CGContextAddLineToPoint(ctx, CGRectGetMaxX(graph), y);
        CGContextStrokePath(ctx);
        CGContextRestoreGState(ctx);
        [[NSString stringWithFormat:@"%.0f", refFps] drawInRect:CGRectMake(2.0, y - 5.5, 21.0, 11.0)
                                                 withAttributes:axisAttrs];
    }

    UIColor *presentedColor = [UIColor colorWithRed:0.32 green:0.86 blue:1.00 alpha:0.92];

    if (_sampleCount < 2u) {
        if (_sampleCount == 1u) {
            if (hasAnyPresented && _presentedFpsSamples[start] > 0.0) {
                double pRatio = _presentedFpsSamples[start] / maxFps;
                if (pRatio < 0.0) pRatio = 0.0;
                if (pRatio > 1.0) pRatio = 1.0;
                const CGFloat py = CGRectGetMaxY(graph) - graph.size.height * (CGFloat)pRatio;
                [presentedColor setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(CGRectGetMaxX(graph) - 3.0, py - 2.0, 4.0, 4.0)] fill];
            }
            double ratio = _lastFps / maxFps;
            if (ratio < 0.0) ratio = 0.0;
            if (ratio > 1.0) ratio = 1.0;
            const CGFloat y = CGRectGetMaxY(graph) - graph.size.height * (CGFloat)ratio;
            [RBPerfHudColorForMetrics(_lastFps, _lastSpeedPercent, _lastTargetFps) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(CGRectGetMaxX(graph) - 3.0, y - 2.0, 4.0, 4.0)] fill];
        }
        return;
    }

    // Draw presented/interpolated FPS curve (cyan) behind the native FPS curve
    // across contiguous active segments when Frame Interpolation is active.
    if (hasAnyPresented) {
        UIBezierPath *presLine = nil;
        UIBezierPath *presFill = nil;
        CGFloat segLastX = 0.0;
        NSUInteger segCount = 0;
        for (NSUInteger i = 0; i <= _sampleCount; ++i) {
            const double val = (i < _sampleCount) ? _presentedFpsSamples[(start + i) % cap] : 0.0;
            if (val > 0.0) {
                const CGFloat t = (CGFloat)i / (CGFloat)(_sampleCount - 1u);
                const CGFloat x = CGRectGetMinX(graph) + graph.size.width * t;
                double ratio = val / maxFps;
                if (ratio < 0.0) ratio = 0.0;
                if (ratio > 1.0) ratio = 1.0;
                const CGFloat y = CGRectGetMaxY(graph) - graph.size.height * (CGFloat)ratio;
                if (segCount == 0u) {
                    presLine = [UIBezierPath bezierPath];
                    presFill = [UIBezierPath bezierPath];
                    [presLine moveToPoint:CGPointMake(x, y)];
                    [presFill moveToPoint:CGPointMake(x, CGRectGetMaxY(graph))];
                    [presFill addLineToPoint:CGPointMake(x, y)];
                } else {
                    [presLine addLineToPoint:CGPointMake(x, y)];
                    [presFill addLineToPoint:CGPointMake(x, y)];
                }
                segLastX = x;
                segCount++;
            } else if (segCount > 0u) {
                if (segCount >= 2u) {
                    [presFill addLineToPoint:CGPointMake(segLastX, CGRectGetMaxY(graph))];
                    [presFill closePath];
                    [[presentedColor colorWithAlphaComponent:0.10] setFill];
                    [presFill fill];
                    [presentedColor setStroke];
                    presLine.lineWidth = 1.35;
                    presLine.lineJoinStyle = kCGLineJoinRound;
                    [presLine stroke];
                } else {
                    const CGPoint pt = presLine.currentPoint;
                    [presentedColor setFill];
                    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(pt.x - 1.5, pt.y - 1.5, 3.0, 3.0)] fill];
                }
                presLine = nil;
                presFill = nil;
                segCount = 0u;
            }
        }
    }

    UIBezierPath *line = [UIBezierPath bezierPath];
    UIBezierPath *fill = [UIBezierPath bezierPath];
    for (NSUInteger i = 0; i < _sampleCount; ++i) {
        const double val = _fpsSamples[(start + i) % cap];
        const CGFloat t = (CGFloat)i / (CGFloat)(_sampleCount - 1u);
        const CGFloat x = CGRectGetMinX(graph) + graph.size.width * t;
        double ratio = val / maxFps;
        if (ratio < 0.0) ratio = 0.0;
        if (ratio > 1.0) ratio = 1.0;
        const CGFloat y = CGRectGetMaxY(graph) - graph.size.height * (CGFloat)ratio;
        if (i == 0u) {
            [line moveToPoint:CGPointMake(x, y)];
            [fill moveToPoint:CGPointMake(x, CGRectGetMaxY(graph))];
            [fill addLineToPoint:CGPointMake(x, y)];
        } else {
            [line addLineToPoint:CGPointMake(x, y)];
            [fill addLineToPoint:CGPointMake(x, y)];
        }
    }
    [fill addLineToPoint:CGPointMake(CGRectGetMaxX(graph), CGRectGetMaxY(graph))];
    [fill closePath];

    UIColor *curveColor = RBPerfHudColorForMetrics(_lastFps, _lastSpeedPercent, _lastTargetFps);
    [[curveColor colorWithAlphaComponent:0.18] setFill];
    [fill fill];
    [curveColor setStroke];
    line.lineWidth = 1.5;
    line.lineJoinStyle = kCGLineJoinRound;
    [line stroke];
}

+ (double)processFootprintMB {
    task_vm_info_data_t vmInfo;
    memset(&vmInfo, 0, sizeof(vmInfo));
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
        return (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
    }
    return 0.0;
}

+ (double)processCpuSeconds {
    task_thread_times_info_data_t threadInfo;
    memset(&threadInfo, 0, sizeof(threadInfo));
    mach_msg_type_number_t count = TASK_THREAD_TIMES_INFO_COUNT;
    double total = 0.0;
    if (task_info(mach_task_self(), TASK_THREAD_TIMES_INFO, (task_info_t)&threadInfo, &count) == KERN_SUCCESS) {
        total += (double)threadInfo.user_time.seconds + (double)threadInfo.user_time.microseconds / 1e6;
        total += (double)threadInfo.system_time.seconds + (double)threadInfo.system_time.microseconds / 1e6;
    }
    mach_task_basic_info_data_t basicInfo;
    memset(&basicInfo, 0, sizeof(basicInfo));
    count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&basicInfo, &count) == KERN_SUCCESS) {
        total += (double)basicInfo.user_time.seconds + (double)basicInfo.user_time.microseconds / 1e6;
        total += (double)basicInfo.system_time.seconds + (double)basicInfo.system_time.microseconds / 1e6;
    }
    return total;
}

+ (NSString *)thermalDisplayNameForState:(NSInteger)state localeIdentifier:(nullable NSString *)localeIdentifier {
    NSString *code = RBPerfHudCanonicalLocale(RBPerfHudResolveLocale(localeIdentifier, nil));
    static NSDictionary<NSString *, NSArray<NSString *> *> *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            @"en" : @[ @"Nominal", @"Fair", @"Hot", @"Critical" ],
            @"fr" : @[ @"Nominal", @"Modéré", @"Élevé", @"Critique" ],
            @"de" : @[ @"Normal", @"Warm", @"Heiß", @"Kritisch" ],
            @"es" : @[ @"Normal", @"Templado", @"Caliente", @"Crítico" ],
            @"it" : @[ @"Normale", @"Tiepido", @"Caldo", @"Critico" ],
            @"pt" : @[ @"Normal", @"Morno", @"Quente", @"Crítico" ],
            @"ru" : @[ @"Норма", @"Тёплый", @"Горячий", @"Критич." ],
            @"id" : @[ @"Normal", @"Hangat", @"Panas", @"Kritis" ],
            @"ja" : @[ @"通常", @"やや高い", @"高温", @"危険" ],
            @"ko" : @[ @"정상", @"약간 높음", @"높음", @"위험" ],
            @"zh" : @[ @"正常", @"温热", @"过热", @"严重" ],
            @"zh_Hant" : @[ @"正常", @"溫熱", @"過熱", @"嚴重" ],
        };
    });
    NSArray<NSString *> *names = table[code] ?: table[@"en"];
    return names[MAX(0, MIN(3, (int)state))];
}

+ (UIColor *)thermalColorForState:(NSInteger)state {
    switch (MAX(0, MIN(3, (int)state))) {
        case 0: return [UIColor colorWithRed:0.35 green:0.92 blue:0.50 alpha:1.0];
        case 1: return [UIColor colorWithRed:1.00 green:0.84 blue:0.28 alpha:1.0];
        case 2: return [UIColor colorWithRed:1.00 green:0.56 blue:0.22 alpha:1.0];
        default: return [UIColor colorWithRed:1.00 green:0.30 blue:0.30 alpha:1.0];
    }
}

+ (UIColor *)fpsColorForValue:(double)fps {
    if (fps >= 57.0) {
        return [UIColor colorWithRed:0.35 green:0.94 blue:0.54 alpha:1.0];
    }
    if (fps >= 45.0) {
        return [UIColor colorWithRed:1.00 green:0.78 blue:0.26 alpha:1.0];
    }
    return [UIColor colorWithRed:1.00 green:0.34 blue:0.34 alpha:1.0];
}

+ (UIColor *)fpsColorForValue:(double)fps speedPercent:(double)speedPercent {
    if (isfinite(speedPercent) && speedPercent > 0.0) {
        // Match the rounded integer percentage shown in the primary label so
        // "95%" is always green and "75%" is always yellow.
        const double roundedSpeed = floor(speedPercent + 0.5);
        if (roundedSpeed >= 95.0) {
            return [UIColor colorWithRed:0.35 green:0.94 blue:0.54 alpha:1.0];
        }
        if (roundedSpeed >= 75.0) {
            return [UIColor colorWithRed:1.00 green:0.78 blue:0.26 alpha:1.0];
        }
        return [UIColor colorWithRed:1.00 green:0.34 blue:0.34 alpha:1.0];
    }
    return [self fpsColorForValue:fps];
}

@end

static const double RBDvfsMinValidRefMs = 0.03;
static const double RBDvfsMaxValidRefMs = 50.0;
static const double RBDvfsMinScale = 1.0;
static const double RBDvfsMaxScale = 10.0;
static const double RBDvfsEmaAlpha = 0.35;
static const NSUInteger RBDvfsWarmupSamples = 3u;

static double RBDvfsMedian3(double a, double b, double c) {
    if (a > b) {
        const double t = a;
        a = b;
        b = t;
    }
    if (b > c) {
        b = c;
        if (a > b) {
            b = a;
        }
    }
    return b;
}

@implementation RBGpuDvfsEstimator {
    os_unfair_lock _lock;
    BOOL _hasConfigKey;
    uint64_t _configKey;
    double _recent3[3];
    NSUInteger _recentHead;
    NSUInteger _sampleCount;
    double _referenceFloorMs;
    double _currentReferenceMs;
}

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    _lock = OS_UNFAIR_LOCK_INIT;
    return self;
}

- (void)resetLocked {
    _hasConfigKey = NO;
    _configKey = 0u;
    _recent3[0] = 0.0;
    _recent3[1] = 0.0;
    _recent3[2] = 0.0;
    _recentHead = 0u;
    _sampleCount = 0u;
    _referenceFloorMs = 0.0;
    _currentReferenceMs = 0.0;
}

- (void)reset {
    os_unfair_lock_lock(&_lock);
    [self resetLocked];
    os_unfair_lock_unlock(&_lock);
}

- (void)recordReferencePassMs:(double)refPassMs configKey:(uint64_t)configKey {
    if (!isfinite(refPassMs) || refPassMs < RBDvfsMinValidRefMs || refPassMs > RBDvfsMaxValidRefMs) {
        return;
    }
    os_unfair_lock_lock(&_lock);
    if (_hasConfigKey && _configKey != configKey) {
        [self resetLocked];
    }
    _hasConfigKey = YES;
    _configKey = configKey;
    _recent3[_recentHead] = refPassMs;
    _recentHead = (_recentHead + 1u) % 3u;
    _sampleCount++;
    if (_sampleCount >= RBDvfsWarmupSamples) {
        const double med3 = RBDvfsMedian3(_recent3[0], _recent3[1], _recent3[2]);
        if (_referenceFloorMs <= 0.0 || med3 < _referenceFloorMs) {
            _referenceFloorMs = med3;
        }
        if (_currentReferenceMs <= 0.0) {
            _currentReferenceMs = med3;
        } else {
            _currentReferenceMs = _currentReferenceMs * (1.0 - RBDvfsEmaAlpha) + med3 * RBDvfsEmaAlpha;
        }
    }
    os_unfair_lock_unlock(&_lock);
}

- (double)dvfsScaleLocked {
    if (_sampleCount < RBDvfsWarmupSamples || _referenceFloorMs <= 0.0 || _currentReferenceMs <= 0.0) {
        return RBDvfsMinScale;
    }
    const double ratio = _currentReferenceMs / _referenceFloorMs;
    if (!isfinite(ratio) || ratio < RBDvfsMinScale) {
        return RBDvfsMinScale;
    }
    if (ratio > RBDvfsMaxScale) {
        return RBDvfsMaxScale;
    }
    return ratio;
}

- (double)referenceFloorMs {
    os_unfair_lock_lock(&_lock);
    const double val = _referenceFloorMs;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (double)currentReferenceMs {
    os_unfair_lock_lock(&_lock);
    const double val = _currentReferenceMs;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (double)dvfsScale {
    os_unfair_lock_lock(&_lock);
    const double val = [self dvfsScaleLocked];
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (NSUInteger)sampleCount {
    os_unfair_lock_lock(&_lock);
    const NSUInteger val = _sampleCount;
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (BOOL)isCalibrated {
    os_unfair_lock_lock(&_lock);
    const BOOL val = (_sampleCount >= RBDvfsWarmupSamples && _referenceFloorMs > 0.0 && _currentReferenceMs > 0.0);
    os_unfair_lock_unlock(&_lock);
    return val;
}

- (double)effectiveGpuMsForRawGpuMs:(double)rawGpuMs {
    if (!isfinite(rawGpuMs) || rawGpuMs <= 0.0) {
        return -1.0;
    }
    os_unfair_lock_lock(&_lock);
    const BOOL ready = (_sampleCount >= RBDvfsWarmupSamples && _referenceFloorMs > 0.0 && _currentReferenceMs > 0.0);
    const double scale = ready ? [self dvfsScaleLocked] : 0.0;
    os_unfair_lock_unlock(&_lock);
    if (!ready || !(scale >= RBDvfsMinScale)) {
        return -1.0;
    }
    const double effective = rawGpuMs / scale;
    return (isfinite(effective) && effective > 0.0) ? effective : -1.0;
}

- (double)effectiveGpuMsForRawGpuMs:(double)rawGpuMs referenceMs:(double)currentReferenceMs {
    if (!isfinite(rawGpuMs) || rawGpuMs <= 0.0) {
        return -1.0;
    }
    if (!isfinite(currentReferenceMs) ||
        currentReferenceMs < RBDvfsMinValidRefMs ||
        currentReferenceMs > RBDvfsMaxValidRefMs) {
        return [self effectiveGpuMsForRawGpuMs:rawGpuMs];
    }
    os_unfair_lock_lock(&_lock);
    const BOOL ready = (_sampleCount >= RBDvfsWarmupSamples && _referenceFloorMs > 0.0);
    const double floorMs = ready ? _referenceFloorMs : 0.0;
    os_unfair_lock_unlock(&_lock);
    if (!ready || !(floorMs > 0.0)) {
        return -1.0;
    }
    double scale = currentReferenceMs / floorMs;
    if (!isfinite(scale) || scale < RBDvfsMinScale) {
        scale = RBDvfsMinScale;
    } else if (scale > RBDvfsMaxScale) {
        scale = RBDvfsMaxScale;
    }
    const double effective = rawGpuMs / scale;
    return (isfinite(effective) && effective > 0.0) ? effective : -1.0;
}

@end
