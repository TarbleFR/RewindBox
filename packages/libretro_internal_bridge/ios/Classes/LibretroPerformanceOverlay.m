#import "LibretroPerformanceOverlay.h"

@implementation LibretroPerformanceOverlay

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    self.engineName = @"Libretro";
    self.accessibilityIdentifier = @"libretro.performance.overlay";
  }
  return self;
}

- (void)showLines:(NSArray<NSString *> *)lines {
  RBPerformanceHudSnapshot *snap = [[RBPerformanceHudSnapshot alloc] init];
  snap.engineName = self.engineName.length > 0 ? self.engineName : @"Libretro";
  snap.localeIdentifier = self.localeIdentifier;
  for (NSString *line in lines) {
    if ([line hasPrefix:@"FPS "]) {
      double fps = -1.0;
      double pct = -1.0;
      int n = sscanf(line.UTF8String, "FPS %lf %lf %%", &fps, &pct);
      if (n >= 1) snap.fps = fps;
      if (n >= 2) snap.speedPercent = pct;
    } else if ([line hasPrefix:@"EMU "]) {
      double emu = -1.0;
      if (sscanf(line.UTF8String, "EMU %lf ms", &emu) == 1) snap.frameMs = emu;
    } else if ([line hasPrefix:@"GPU "]) {
      double gpu = -1.0;
      if (sscanf(line.UTF8String, "GPU %lf ms", &gpu) == 1) snap.gpuMs = gpu;
    } else if ([line hasPrefix:@"JIT "] && line.length > 4) {
      NSString *raw = [[line substringFromIndex:4] lowercaseString];
      if ([raw containsString:@"dynarec"] || [raw containsString:@"jit"] || [raw isEqualToString:@"granted"]) {
        snap.cpuModeText = @"JIT";
      } else if ([raw containsString:@"cir"] || [raw containsString:@"cached"]) {
        snap.cpuModeText = @"CIR";
      } else {
        snap.cpuModeText = @"INT";
      }
    }
  }
  [self updateWithSnapshot:snap];
}

@end
