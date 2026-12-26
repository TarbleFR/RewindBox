// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

NSString* BeetleMetalCanonicalLocale(NSString* _Nullable localeTag);
NSString* BeetleMetalLocalized(NSString* _Nullable localeTag, NSString* fr, NSString* en);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
