#import "LibretroPerformanceOverlay.h"

#include <math.h>

static const CGFloat kLibretroPerformancePaddingX = 10;
static const CGFloat kLibretroPerformancePaddingY = 7;

static UIColor *LibretroThermalColor(NSProcessInfoThermalState state) {
  switch (state) {
    case NSProcessInfoThermalStateNominal: return [UIColor colorWithRed:0.35 green:0.92 blue:0.50 alpha:1.0];
    case NSProcessInfoThermalStateFair: return [UIColor colorWithRed:1.00 green:0.84 blue:0.28 alpha:1.0];
    case NSProcessInfoThermalStateSerious: return [UIColor colorWithRed:1.00 green:0.56 blue:0.22 alpha:1.0];
    case NSProcessInfoThermalStateCritical: return [UIColor colorWithRed:1.00 green:0.30 blue:0.30 alpha:1.0];
  }
  return UIColor.whiteColor;
}

@implementation LibretroPerformanceOverlay {
  UILabel *_label;
  NSString *_lastText;
  NSInteger _lastThermalRaw;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.userInteractionEnabled = NO;
    self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.7];
    self.layer.cornerRadius = 6;
    self.layer.masksToBounds = YES;
    self.accessibilityElementsHidden = YES;
    _lastThermalRaw = -1;
    _label = [[UILabel alloc] initWithFrame:CGRectZero];
    _label.numberOfLines = 0;
    _label.textColor = UIColor.whiteColor;
    // Digits of one width, so that the numbers do not jitter as they change.
    _label.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
    _label.textAlignment = NSTextAlignmentLeft;
    [self addSubview:_label];
  }
  return self;
}

- (void)showLines:(NSArray<NSString *> *)lines {
  NSString *text = [lines componentsJoinedByString:@"\n"];
  const NSProcessInfoThermalState thermal = NSProcessInfo.processInfo.thermalState;
  const NSInteger thermalRaw = (NSInteger)thermal;
  if (![text isEqualToString:_lastText ?: @""] || thermalRaw != _lastThermalRaw) {
    _lastText = [text copy];
    _lastThermalRaw = thermalRaw;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc]
        initWithString:text
            attributes:@{NSFontAttributeName : _label.font, NSForegroundColorAttributeName : UIColor.whiteColor}];
    NSUInteger offset = 0;
    for (NSString *line in lines) {
      if ([line hasPrefix:@"THM "] && line.length > 4) {
        [attr addAttribute:NSForegroundColorAttributeName
                     value:LibretroThermalColor(thermal)
                     range:NSMakeRange(offset + 4, line.length - 4)];
        break;
      }
      offset += line.length + 1;
    }
    _label.attributedText = attr;
  }
  CGSize fit = [_label sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
  CGRect frame = self.frame;
  frame.size = CGSizeMake(ceil(fit.width) + 2 * kLibretroPerformancePaddingX,
                          ceil(fit.height) + 2 * kLibretroPerformancePaddingY);
  self.frame = frame;
  _label.frame = CGRectMake(kLibretroPerformancePaddingX, kLibretroPerformancePaddingY, ceil(fit.width), ceil(fit.height));
}

@end
