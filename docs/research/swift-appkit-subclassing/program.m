// SPDX-License-Identifier: BSD-2-Clause
#import "TK.h"
@interface MyView : TKControl { @public long a; NSString *s; long b; } @end
@implementation MyView
- (instancetype)initWithWidth:(double)w {
    if ((self = [super initWithWidth:w])) { a = 1; s = [@"own" mutableCopy]; b = 2; }
    return self;
}
- (NSString *)draw { return [@"mine+" stringByAppendingString:[super draw]]; }
- (BOOL)isFlipped { return YES; }
+ (NSString *)kind { return @"mine"; }
@end
int main(void) {
    @autoreleasepool {
        MyView *v = [[MyView alloc] initWithWidth:42];
        printf("%s | %ld %s %ld | %s %ld | %s | %s\n", [v draw].UTF8String, v->a, v->s.UTF8String, v->b,
               [v state].UTF8String, (long)[v count], [[TKWindow new] display:v].UTF8String,
               [v describe].UTF8String);
    }
}
