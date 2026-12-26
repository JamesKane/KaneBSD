// SPDX-License-Identifier: BSD-2-Clause
// What a program sees: an ordinary Objective-C header, as Apple ships. It does not say that Swift is behind it.
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface TKView : NSObject
@property double width;
@property (readonly) BOOL isFlipped;
- (instancetype)initWithWidth:(double)w NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;
- (NSString *)draw;
- (NSString *)state;
- (NSString *)describe;
@property (class, readonly) NSString *kind;
@end
@interface TKControl : TKView
- (NSInteger)count;
@end
@interface TKWindow : NSObject
- (NSString *)display:(TKView *)v;
@end
NS_ASSUME_NONNULL_END
