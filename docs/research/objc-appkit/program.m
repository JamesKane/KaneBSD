// SPDX-License-Identifier: BSD-2-Clause
#include <stdio.h>
#import "TK.h"
@interface MyView : TKControl { @public long a; const char *s; long b; } @end
@implementation MyView
- (instancetype)initWithWidth:(double)w { if ((self = [super initWithWidth:w])) { a = 1; s = "own"; b = 2; } return self; }
- (const char *)draw { static char t[99]; snprintf(t, 99, "mine+%s", [super draw]); return t; }
- (bool)isFlipped { return true; }
+ (const char *)kind { return "mine"; }
@end
@interface TKView (Added) - (const char *)twice; @end
@implementation TKView (Added) - (const char *)twice { return [self draw]; } @end
int main(void) {
    MyView *v = [[MyView alloc] initWithWidth:42];
    printf("%s | %ld %s %ld | %s %ld | %s | %s | %s\n", [v draw], v->a, v->s, v->b, [v state], [v count],
           [[TKWindow new] display:v], [v describe], [v twice]);
}
