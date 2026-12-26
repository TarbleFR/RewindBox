// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.
#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

NSString* DesmumeMetalCanonicalLocale(NSString* _Nullable localeTag);
NSString* DesmumeMetalLocalized(NSString* _Nullable localeTag, NSString* fr, NSString* en);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
