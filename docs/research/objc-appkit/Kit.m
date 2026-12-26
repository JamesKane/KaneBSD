// SPDX-License-Identifier: BSD-2-Clause
// The framework. Written as one would without a rule in mind: plain methods, fields of any
// size, an internal hook that it overrides itself, a class method reached through the object.
// NEWER is a later release: other fields, in other places, and one more override.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#import "TK.h"
id class_createInstance(Class, size_t);
id object_dispose(id);
Class object_getClass(id);
id objc_retain(id); void objc_release(id); id objc_autorelease(id);
static const char *text(const char *a, const char *b) { char *s = malloc(strlen(a) + strlen(b) + 1); strcpy(s, a); return strcat(s, b); }

@implementation NSObject
+ (instancetype)alloc { return class_createInstance(self, 0); }
+ (instancetype)new { return [[self alloc] init]; }
- (instancetype)init { return self; }
- (instancetype)retain { return objc_retain(self); }
- (oneway void)release { objc_release(self); }
- (instancetype)autorelease { return objc_autorelease(self); }
- (void)dealloc { object_dispose(self); }
// Tells the runtime that these two are its own: it then calls neither.
- (void)_ARCCompliantRetainRelease {}
@end

struct Place { char path[40]; long more[
#ifdef NEWER
    37
#else
    2
#endif
]; };

@interface TKView ()
- (const char *)hook;
@end
@implementation TKView {
#ifdef NEWER
    long added[11];
#endif
    int engine[3];
    struct Place place;
    double _width;
}
@synthesize width = _width;
- (instancetype)initWithWidth:(double)w {
    if ((self = [super init])) {
        _width = w; engine[0] = 1; engine[1] = 2; engine[2] = 3; strcpy(place.path, "/kit");
#ifdef NEWER
        memset(added, 0x55, sizeof added); memset(place.more, 0x55, sizeof place.more);
#endif
    }
    return self;
}
- (const char *)draw { return "base"; }
- (bool)isFlipped { return false; }
+ (const char *)kind { return "base"; }
- (const char *)hook { return "base"; }
- (const char *)describe { return text(text([self hook], " "), [object_getClass(self) kind]); }
- (const char *)state { char *s = malloc(99); snprintf(s, 99, "[%d, %d, %d] %s %.1f", engine[0], engine[1], engine[2], place.path, _width); return s; }
@end
@implementation TKControl {
#ifdef NEWER
    long extra[5];
#endif
    int clicks;
}
- (instancetype)initWithWidth:(double)w { if ((self = [super initWithWidth:w])) clicks = 7; return self; }
- (const char *)draw { return text("control+", [super draw]); }
- (const char *)hook { return "control"; }
- (long)count { return clicks; }
@end
@implementation TKWindow
- (const char *)display:(TKView *)v { return text([v draw], v.isFlipped ? " flipped=true" : " flipped=false"); }
@end
