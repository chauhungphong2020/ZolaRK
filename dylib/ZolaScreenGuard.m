// ZolaScreenGuard — let screenshots / screen recordings of Zalo show real content.
//
// Apps hide content from captures in two usual ways, both handled here (only
// while the switch is on):
//   1. They watch -[UIScreen isCaptured] and blank the UI  -> report NO.
//   2. They put content inside a secure (secureTextEntry) UITextField canvas,
//      which iOS renders black in screenshots -> keep secureTextEntry off for
//      such non-interactive "canvas" text fields. Real password fields (which
//      the user can type into) are left alone.
//
// This only affects your own screen capture. It does not hide the fact that a
// screenshot was taken from anyone.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "ZolaScreenGuard.h"

static NSString * const ZSGEnabledKey = @"ZolaScreenGuardEnabled";

BOOL ZSGIsEnabled(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:ZSGEnabledKey]; }
void ZSGSetEnabled(BOOL on) {
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:ZSGEnabledKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

static BOOL ZSGSwizzle(Class c, SEL sel, IMP imp, SEL alias) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return NO;
    if (!class_addMethod(c, alias, method_getImplementation(m), method_getTypeEncoding(m))) return NO;
    method_setImplementation(class_getInstanceMethod(c, sel), imp);
    return YES;
}

static SEL ZSGAliasCaptured(void) {
    static SEL s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = sel_registerName("zsg_orig_isCaptured"); });
    return s;
}
static SEL ZSGAliasSecure(void) {
    static SEL s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = sel_registerName("zsg_orig_setSecureTextEntry:"); });
    return s;
}

static BOOL ZSGHookIsCaptured(UIScreen *self, SEL _cmd) {
    BOOL (*orig)(id, SEL) = (BOOL (*)(id, SEL))[self methodForSelector:ZSGAliasCaptured()];
    if (ZSGIsEnabled()) return NO;
    return orig ? orig(self, ZSGAliasCaptured()) : NO;
}

static void ZSGHookSetSecure(UITextField *self, SEL _cmd, BOOL secure) {
    void (*orig)(id, SEL, BOOL) = (void (*)(id, SEL, BOOL))[self methodForSelector:ZSGAliasSecure()];
    if (secure && ZSGIsEnabled() && !self.isUserInteractionEnabled && self.text.length == 0) {
        secure = NO;   // capture-protection canvas, not a password input
    }
    if (orig) orig(self, ZSGAliasSecure(), secure);
}

void ZSGInstall(void) {
    BOOL a = ZSGSwizzle(UIScreen.class, @selector(isCaptured), (IMP)ZSGHookIsCaptured, ZSGAliasCaptured());
    BOOL b = ZSGSwizzle(UITextField.class, @selector(setSecureTextEntry:), (IMP)ZSGHookSetSecure, ZSGAliasSecure());
    NSLog(@"[ZolaRK][ScreenGuard] installed (isCaptured=%d secureField=%d enabled=%d)", a, b, ZSGIsEnabled());
}
