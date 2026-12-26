// SPDX-License-Identifier: BSD-2-Clause
// What a program sees. No Foundation: a root class of our own stands for NSObject.
#include <stdbool.h>
#ifndef __has_feature
#define __has_feature(x) 0
#endif
__attribute__((objc_root_class)) @interface NSObject { Class isa; }
+ (instancetype)alloc;
+ (instancetype)new;
- (instancetype)init;
- (instancetype)retain;
- (oneway void)release;
- (instancetype)autorelease;
- (void)dealloc;
@end
@interface TKView : NSObject
@property double width;
@property (readonly) bool isFlipped;
@property (class, readonly) const char *kind;
- (instancetype)initWithWidth:(double)w;
- (const char *)draw;
- (const char *)state;
- (const char *)describe;
@end
@interface TKControl : TKView
- (long)count;
@end
@interface TKWindow : NSObject
- (const char *)display:(TKView *)v;
@end
