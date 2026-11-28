// OKBTweak.m - OLED keyboard with colored key labels.
//
// Part 1 (same behaviour as the original OledKeyboard 0.0.3): paint the containers
// behind the keys black in dark mode - UIKeyboard, the prediction bar, the dock, the
// emoji-search / AutoFill input views and the blur (UIKBVisualEffectView).
//
// Part 2 (new): the key caps themselves. UIKit draws every key from a UIKBRenderTraits
// object that UIKBRenderFactory -traitsForKey:onKeyplane: hands out. Colors inside the
// traits are *names* ("UIKBColorWhite", ...) that UIKit turns into CGColors with the
// exported C function UIKBGetNamedColor(). So:
//   - key backgrounds  -> the built-in name "UIKBColorBlack"
//   - key characters   -> our own name "OKBC_RRGGBBAA", which our UIKBGetNamedColor
//                         hook turns into the color picked in Settings.
//
// Safety nets, because a keyboard with invisible letters is unusable:
//   - no UIKBGetNamedColor hook  -> labels use the built-in "UIKBColorWhite".
//   - self-test: if traits carrying our color name were rendered but UIKit never asked
//     our hook to resolve one, UIKit must be resolving colors some other way; switch to
//     white labels and redraw.
//   - passcode keyboards (lock screen) are never touched.
//   - UIKit's keyboard image cache is bypassed while the theme is on, so our renders
//     never get stored under Apple's cache keys (turning the tweak off or removing it
//     gives the stock keyboard back immediately).

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <notify.h>
#import <os/lock.h>
#import <stdatomic.h>
#include "../Shared/OKBShared.h"

#if !OKB_SIMULATOR
#include <substrate.h>
#endif

#pragma mark - private API declarations (protocols, so nothing links against private classes)

@protocol OKBGradientClass <NSObject>
+ (id)gradientWithFlatColor:(NSString *)colorName;
@end

@protocol OKBTextStyle <NSObject, NSCopying>
- (NSString *)textColor;
- (void)setTextColor:(NSString *)colorName;
@end

@protocol OKBRenderTraits <NSObject>
- (id)backgroundGradient;
- (void)setBackgroundGradient:(id)gradient;
- (id)layeredBackgroundGradient;
- (void)setLayeredBackgroundGradient:(id)gradient;
- (id)symbolStyle;
- (void)setSymbolStyle:(id)style;
- (id)fallbackSymbolStyle;
- (void)setFallbackSymbolStyle:(id)style;
- (NSArray *)secondarySymbolStyles;
- (void)setSecondarySymbolStyles:(NSArray *)styles;
- (id)variantTraits;
- (id)highlightedVariantTraits;
- (NSString *)hashString;
- (void)setHashString:(NSString *)hash;
- (void)removeAllRenderEffects;
@end

@protocol OKBRenderConfig <NSObject>
- (BOOL)lightKeyboard;
@end

@protocol OKBRenderFactory <NSObject>
- (id)renderConfig;
@end

// prediction bar (TextInputUI): TUIPredictionViewCell and its labels
@protocol OKBPredictionCell <NSObject>
- (UILabel *)normalLabel;
- (id)morphingLabel;
- (id)renderConfig;
- (UIView *)backgroundView;
- (UIColor *)highlightColor;
- (void)setHighlightColor:(UIColor *)color;
- (UIColor *)backgroundViewHighlightColor;
- (void)setBackgroundViewHighlightColor:(UIColor *)color;
@end

@protocol OKBColoredLabel <NSObject>
- (UIColor *)textColor;
- (void)setTextColor:(UIColor *)color;
@end

// UIKBRenderer: draws one key (or a whole keyplane) into a bitmap context
@protocol OKBRenderer <NSObject>
- (CGContextRef)context;
- (double)scale;
- (BOOL)colorDetectMode;
- (void)addPathForTraits:(id)traits displayRect:(CGRect *)displayRect;
@end

// UIKBKeyplaneView / UIKBKeyView (UIKBCacheableView) and UIKeyboardCache
@protocol OKBCacheableView <NSObject>
- (id)cacheKey;
- (id)cacheKeysForRenderFlags:(id)flags;
- (id)renderConfig;
- (id)factory;
- (BOOL)isPasscodeStyle;
@end

@protocol OKBKeyboardCacheBits <NSObject>
+ (id)sharedInstance;
- (void)purge;
@end

@protocol OKBKeyboardBits <NSObject>
+ (id)activeKeyboard;
+ (id)activeInstance;
+ (void)purgeImageCache;
- (id)_layout;
- (void)didTriggerDestructiveRenderConfigChange;
- (BOOL)_mapkit_isDarkModeEnabled;
- (UIViewController *)_viewControllerForAncestor;
- (void)setBackgroundEffects:(NSArray *)effects;
@end

#pragma mark - state

static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static OKBSettings gSettings;                 // guarded by gLock
static NSString *gLabelColorName;             // "OKBC_RRGGBBAA", guarded by gLock
static UIColor *gLabelUIColor;                // guarded by gLock

static os_unfair_lock gColorLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary *gColorCache;      // color name -> CGColorRef, guarded by gColorLock

static atomic_bool gNameHookInstalled;        // our UIKBGetNamedColor hook is live
static atomic_bool gFallbackWhite;            // self-test failed: use built-in white labels
static atomic_bool gSelfTestScheduled;
static atomic_uint gIssuedCustomNames;        // traits we handed out with an OKBC_ name
static atomic_uint gResolvedCustomNames;      // OKBC_ names UIKit asked us to resolve

static atomic_bool gCachePassthrough;         // let UIKit see its real cache switch (while purging)

static int gStateToken = NOTIFY_TOKEN_INVALID;
static BOOL gIsSpringBoard;

static OKBSettings OKBCurrent(void) {
    os_unfair_lock_lock(&gLock);
    OKBSettings s = gSettings;
    os_unfair_lock_unlock(&gLock);
    return s;
}

static BOOL OKBThemeActive(OKBSettings s) {
    return s.enabled && (s.blackKeys || s.colorLabels);
}

static UIColor *OKBLabelUIColor(void) {
    os_unfair_lock_lock(&gLock);
    UIColor *c = gLabelUIColor;
    os_unfair_lock_unlock(&gLock);
    return c;
}

// The name we put into key traits for the characters.
static NSString *OKBLabelColorName(void) {
    if (!atomic_load(&gNameHookInstalled) || atomic_load(&gFallbackWhite)) return @"UIKBColorWhite";
    os_unfair_lock_lock(&gLock);
    NSString *n = gLabelColorName;
    os_unfair_lock_unlock(&gLock);
    return n ?: @"UIKBColorWhite";
}

static NSString *OKBNameForRGBA(uint32_t rgba) {
    return [NSString stringWithFormat:@"OKBC_%08X", rgba];
}

static UIColor *OKBUIColorForRGBA(uint32_t rgba) {
    return [UIColor colorWithRed:((rgba >> 24) & 0xFF) / 255.0
                           green:((rgba >> 16) & 0xFF) / 255.0
                            blue:((rgba >> 8) & 0xFF) / 255.0
                           alpha:(rgba & 0xFF) / 255.0];
}

#pragma mark - color names -> CGColor (our UIKBGetNamedColor hook)

// Returns a CGColor that lives forever (cached), like UIKit's own named colors.
static CGColorRef OKBColorForCustomName(CFStringRef name) {
    NSString *key = (__bridge NSString *)name;
    os_unfair_lock_lock(&gColorLock);
    CGColorRef cached = (__bridge CGColorRef)gColorCache[key];
    os_unfair_lock_unlock(&gColorLock);
    if (cached) return cached;

    if (key.length != 13) return NULL;   // "OKBC_" + 8 hex digits
    uint32_t rgba = 0;
    if (!OKBParseHexColor([[key substringFromIndex:5] UTF8String], &rgba)) return NULL;

    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGFloat comps[4] = { ((rgba >> 24) & 0xFF) / 255.0, ((rgba >> 16) & 0xFF) / 255.0,
                         ((rgba >> 8) & 0xFF) / 255.0, (rgba & 0xFF) / 255.0 };
    CGColorRef made = CGColorCreate(space, comps);
    CGColorSpaceRelease(space);
    if (!made) return NULL;

    os_unfair_lock_lock(&gColorLock);
    CGColorRef existing = (__bridge CGColorRef)gColorCache[key];
    if (!existing) {
        gColorCache[[key copy]] = (__bridge id)made;   // dictionary keeps it alive
        existing = made;
    }
    os_unfair_lock_unlock(&gColorLock);
    CGColorRelease(made);                               // balanced: dict (or older entry) owns it
    return existing;
}

static BOOL OKBIsCustomName(CFStringRef name) {
    return name && CFGetTypeID(name) == CFStringGetTypeID() &&
           CFStringHasPrefix(name, CFSTR("OKBC_"));
}

static CGColorRef (*orig_UIKBGetNamedColor)(CFStringRef name);

__attribute__((unused)) static CGColorRef okb_UIKBGetNamedColor(CFStringRef name) {
    if (OKBIsCustomName(name)) {
        CGColorRef c = OKBColorForCustomName(name);
        if (c) {
            atomic_fetch_add(&gResolvedCustomNames, 1);
            return c;
        }
    }
    return orig_UIKBGetNamedColor ? orig_UIKBGetNamedColor(name) : NULL;
}

#if OKB_SIMULATOR
// The simulator test harness (lldb) calls this from a breakpoint on UIKBGetNamedColor,
// standing in for the MSHookFunction hook that only exists on a jailbroken device.
__attribute__((visibility("default"), used))
CGColorRef OKBSimResolveNamedColor(CFStringRef name) {
    if (!OKBIsCustomName(name)) return NULL;
    CGColorRef c = OKBColorForCustomName(name);
    if (c) atomic_fetch_add(&gResolvedCustomNames, 1);
    return c;
}
__attribute__((visibility("default"), used))
unsigned OKBSimCounters(unsigned which) {
    return which == 0 ? atomic_load(&gIssuedCustomNames) : atomic_load(&gResolvedCustomNames);
}
#endif

#pragma mark - settings loading / publishing

static NSString *OKBJailbreakRoot(void) {
    static NSString *root;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        if (dladdr((const void *)&OKBJailbreakRoot, &info) && info.dli_fname) {
            NSString *p = @(info.dli_fname);
            NSRange r = [p rangeOfString:@"/Library/MobileSubstrate/"];
            if (r.location != NSNotFound && r.location > 0) root = [p substringToIndex:r.location];
        }
    });
    return root;
}

static NSDictionary *OKBReadPrefsDictionary(void) {
    CFStringRef domain = CFSTR(OKB_DOMAIN);
    NSDictionary *d = nil;
    CFPreferencesAppSynchronize(domain);
    CFArrayRef keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (keys) {
        CFDictionaryRef cd = CFPreferencesCopyMultiple(keys, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
        if (cd) d = CFBridgingRelease(cd);
        CFRelease(keys);
    }
    if (d.count) return d;

    NSString *file = @"/var/mobile/Library/Preferences/" OKB_DOMAIN ".plist";
    NSMutableArray *paths = [NSMutableArray array];
    NSString *jb = OKBJailbreakRoot();
    if (jb) [paths addObject:[jb stringByAppendingString:file]];
    [paths addObject:file];
    for (NSString *p in paths) {
        NSDictionary *fd = [NSDictionary dictionaryWithContentsOfFile:p];
        if (fd.count) return fd;
    }
    return nil;
}

static BOOL OKBBool(NSDictionary *d, const char *key, BOOL fallback) {
    id v = d[@(key)];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : fallback;
}

static BOOL OKBSettingsFromPrefs(OKBSettings *out) {
    NSDictionary *d = OKBReadPrefsDictionary();
    if (!d.count) return NO;
    OKBSettings s = OKBDefaultSettings();
    s.enabled     = OKBBool(d, OKB_KEY_ENABLED, s.enabled);
    s.blackKeys   = OKBBool(d, OKB_KEY_BLACK_KEYS, s.blackKeys);
    s.colorLabels = OKBBool(d, OKB_KEY_COLOR_LABELS, s.colorLabels);
    s.tintDock    = OKBBool(d, OKB_KEY_TINT_DOCK, s.tintDock);
    s.colorPredictions = OKBBool(d, OKB_KEY_COLOR_PREDICTIONS, s.colorPredictions);
    s.glowLetters = OKBBool(d, OKB_KEY_GLOW_LETTERS, s.glowLetters);
    s.glowEdges   = OKBBool(d, OKB_KEY_GLOW_EDGES, s.glowEdges);
    id hex = d[@OKB_KEY_LABEL_COLOR];
    uint32_t rgba;
    if ([hex isKindOfClass:[NSString class]] && OKBParseHexColor([hex UTF8String], &rgba)) s.labelRGBA = rgba | 0xFFu;
    *out = s;
    return YES;
}

static BOOL OKBSettingsFromState(OKBSettings *out) {
    if (gStateToken == NOTIFY_TOKEN_INVALID) return NO;
    uint64_t v = 0;
    if (notify_get_state(gStateToken, &v) != NOTIFY_STATUS_OK) return NO;
    return OKBUnpackSettings(v, out);
}

static void OKBPublishState(OKBSettings s) {
    if (gStateToken == NOTIFY_TOKEN_INVALID) return;
    notify_set_state(gStateToken, OKBPackSettings(s));
}

// Returns YES when the settings changed.
static BOOL OKBReloadSettings(void) {
    OKBSettings s = OKBDefaultSettings();
    if (gIsSpringBoard) {
        // SpringBoard is unsandboxed: read the real prefs and mirror them for the apps.
        if (!OKBSettingsFromPrefs(&s) && !OKBSettingsFromState(&s)) s = OKBDefaultSettings();
        OKBPublishState(s);
    } else {
        // Apps: notify state first (works inside the sandbox), prefs as a fallback.
        if (!OKBSettingsFromState(&s) && !OKBSettingsFromPrefs(&s)) s = OKBDefaultSettings();
    }
    NSString *name = OKBNameForRGBA(s.labelRGBA);
    UIColor *ui = OKBUIColorForRGBA(s.labelRGBA);
    os_unfair_lock_lock(&gLock);
    BOOL changed = !OKBSettingsEqual(s, gSettings) || gLabelColorName == nil;
    gSettings = s;
    gLabelColorName = name;
    gLabelUIColor = ui;
    os_unfair_lock_unlock(&gLock);
    return changed;
}

#pragma mark - redraw

static void OKBRefreshPredictionCells(UIView *root);   // prediction bar section below

// UIKit keeps rendered keyboard images in a cache that outlives the app (TrollStore
// apps in particular get served images rendered before the tweak was installed).
// Main thread only.
static void OKBPurgeKeyboardCache(void) {
    atomic_store(&gCachePassthrough, true);
    @try {
        Class cacheClass = objc_getClass("UIKeyboardCache");
        if ([(id)cacheClass respondsToSelector:@selector(sharedInstance)]) {
            id cache = [(Class<OKBKeyboardCacheBits>)cacheClass sharedInstance];
            if ([cache respondsToSelector:@selector(purge)]) [(id<OKBKeyboardCacheBits>)cache purge];
        }
        Class impl = objc_getClass("UIKeyboardImpl");
        if ([(id)impl respondsToSelector:@selector(purgeImageCache)])
            [(Class<OKBKeyboardBits>)impl purgeImageCache];
    } @catch (__unused id e) {
    }
    atomic_store(&gCachePassthrough, false);
}

static void OKBRefreshKeyboard(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            OKBPurgeKeyboardCache();
            Class impl = objc_getClass("UIKeyboardImpl");
            id inst = [(id)impl respondsToSelector:@selector(activeInstance)]
                    ? [(Class<OKBKeyboardBits>)impl activeInstance] : nil;
            id layout = [inst respondsToSelector:@selector(_layout)] ? [inst _layout] : nil;
            if ([layout respondsToSelector:@selector(didTriggerDestructiveRenderConfigChange)])
                [layout didTriggerDestructiveRenderConfigChange];
            Class kbClass = objc_getClass("UIKeyboard");
            UIView *kb = [(id)kbClass respondsToSelector:@selector(activeKeyboard)]
                       ? [(Class<OKBKeyboardBits>)kbClass activeKeyboard] : nil;
            if ([kb isKindOfClass:[UIView class]]) {
                [kb setNeedsLayout];
                [kb.layer setNeedsDisplay];
                OKBRefreshPredictionCells(kb.window ?: kb);
            }
        } @catch (__unused id e) {
        }
    });
}

static void OKBSettingsMayHaveChanged(void) {
    if (OKBReloadSettings()) OKBRefreshKeyboard();
}

#pragma mark - self-test (is UIKit really asking our hook for colors?)

static void OKBScheduleSelfTest(void) {
    if (!atomic_load(&gNameHookInstalled) || atomic_load(&gFallbackWhite)) return;
    if (atomic_load(&gIssuedCustomNames) == 0) return;
    if (atomic_exchange(&gSelfTestScheduled, true)) return;
#if OKB_SIMULATOR
    if (getenv("OKB_SIM_NO_SELFTEST")) return;
#endif
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (atomic_load(&gIssuedCustomNames) > 0 && atomic_load(&gResolvedCustomNames) == 0) {
            NSLog(@"[OledKeyboard] UIKit never resolved our label color; falling back to white labels");
            atomic_store(&gFallbackWhite, true);
            OKBRefreshKeyboard();
        }
    });
}

#pragma mark - key traits

static Class OKBGradientClass(void) {
    static Class c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ c = objc_getClass("UIKBGradient"); });
    return c;
}

static id OKBFlatGradient(NSString *colorName) {
    Class c = OKBGradientClass();
    if (!c || ![(id)c respondsToSelector:@selector(gradientWithFlatColor:)]) return nil;
    return [(Class<OKBGradientClass>)c gradientWithFlatColor:colorName];
}

static BOOL OKBIsPasscodeFactory(id factory) {
    static Class classes[6];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *names[] = { "UIKBRenderFactoryiPhonePasscode", "UIKBRenderFactoryiPadPasscode",
                                "UIKBRenderFactoryiPadFudgePasscode", "UIKBRenderFactoryiPadLandscapePasscode",
                                "UIKBRenderFactoryiPadFudgeLandscapePasscode", NULL };
        for (int i = 0; names[i]; i++) classes[i] = objc_getClass(names[i]);
    });
    for (int i = 0; i < 6; i++) if (classes[i] && [factory isKindOfClass:classes[i]]) return YES;
    return NO;
}

static BOOL OKBFactoryIsDark(id factory) {
    if (![factory respondsToSelector:@selector(renderConfig)]) return NO;
    id rc = [(id<OKBRenderFactory>)factory renderConfig];
    if (![rc respondsToSelector:@selector(lightKeyboard)]) return NO;
    return ![(id<OKBRenderConfig>)rc lightKeyboard];
}

static BOOL OKBShouldTheme(id factory, OKBSettings s) {
    return OKBThemeActive(s) && !OKBIsPasscodeFactory(factory) && OKBFactoryIsDark(factory);
}

// Text styles can be shared between traits, so always recolor a private copy.
static id OKBRecoloredStyle(id style, NSString *colorName) {
    if (!style || ![style respondsToSelector:@selector(setTextColor:)]) return style;
    id copy = [style conformsToProtocol:@protocol(NSCopying)] ? [style copy] : style;
    [(id<OKBTextStyle>)copy setTextColor:colorName];
    return copy;
}

static void OKBRecolorText(id<OKBRenderTraits> t, NSString *colorName) {
    if ([t respondsToSelector:@selector(symbolStyle)] && [t symbolStyle])
        [t setSymbolStyle:OKBRecoloredStyle([t symbolStyle], colorName)];
    if ([t respondsToSelector:@selector(fallbackSymbolStyle)] && [t fallbackSymbolStyle])
        [t setFallbackSymbolStyle:OKBRecoloredStyle([t fallbackSymbolStyle], colorName)];
    if ([t respondsToSelector:@selector(secondarySymbolStyles)]) {
        NSArray *styles = [t secondarySymbolStyles];
        if (styles.count) {
            NSMutableArray *copies = [NSMutableArray arrayWithCapacity:styles.count];
            for (id st in styles) [copies addObject:OKBRecoloredStyle(st, colorName) ?: st];
            [t setSecondarySymbolStyles:copies];
        }
    }
}

static void OKBBlackBackground(id<OKBRenderTraits> t) {
    if ([t respondsToSelector:@selector(backgroundGradient)] && [t backgroundGradient]) {
        id g = OKBFlatGradient(@"UIKBColorBlack");
        if (g) [t setBackgroundGradient:g];
    }
    if ([t respondsToSelector:@selector(layeredBackgroundGradient)] && [t layeredBackgroundGradient]) {
        id g = OKBFlatGradient(@"UIKBColorBlack");
        if (g) [t setLayeredBackgroundGradient:g];
    }
}

static void OKBThemeTraits(id<OKBRenderTraits> t, OKBSettings s, NSString *label, int depth) {
    if (!t || depth > 2) return;
    if (s.blackKeys) {
        OKBBlackBackground(t);
        if ([t respondsToSelector:@selector(removeAllRenderEffects)]) [t removeAllRenderEffects];
    }
    if (label) OKBRecolorText(t, label);

    id variants = [t respondsToSelector:@selector(variantTraits)] ? [t variantTraits] : nil;
    OKBThemeTraits(variants, s, label, depth + 1);

    // The selected entry of a long-press menu (accents etc.): filled with the label
    // color, black text. Skipped if UIKit reuses one object for both.
    id highlighted = [t respondsToSelector:@selector(highlightedVariantTraits)] ? [t highlightedVariantTraits] : nil;
    if (highlighted && highlighted != variants && label) {
        id fill = OKBFlatGradient(label);
        if (fill && [highlighted backgroundGradient]) [highlighted setBackgroundGradient:fill];
        if (fill && [highlighted respondsToSelector:@selector(layeredBackgroundGradient)] && [highlighted layeredBackgroundGradient])
            [highlighted setLayeredBackgroundGradient:OKBFlatGradient(label)];
        OKBRecolorText(highlighted, @"UIKBColorBlack");
    }
}

// Appended to trait hashes and keyboard cache keys, so themed renders never share a
// cache entry with stock ones (or with an older color).
static NSString *OKBThemeSuffix(OKBSettings s) {
    NSString *label = s.colorLabels ? OKBLabelColorName() : @"";
    return [NSString stringWithFormat:@"_okb%d%d%d%d%@", s.blackKeys, s.colorLabels, s.glowLetters, s.glowEdges, label];
}

static void OKBProcessKeyTraits(id factory, id traits) {
    if (!traits) return;
    OKBSettings s = OKBCurrent();
    if (!OKBShouldTheme(factory, s)) return;

    NSString *label = s.colorLabels ? OKBLabelColorName() : nil;
    OKBThemeTraits(traits, s, label, 0);
    if ([label hasPrefix:@"OKBC_"]) atomic_fetch_add(&gIssuedCustomNames, 1);

    // keep our renders apart from stock ones anywhere UIKit compares trait hashes
    if ([traits respondsToSelector:@selector(hashString)]) {
        NSString *hs = [traits hashString];
        NSString *suffix = OKBThemeSuffix(s);
        if (hs.length && ![hs hasSuffix:suffix]) [traits setHashString:[hs stringByAppendingString:suffix]];
    }
}

#pragma mark - keyboard image cache keys

static BOOL OKBViewWantsTheme(id view, OKBSettings s) {
    if (!OKBThemeActive(s)) return NO;
    if ([view respondsToSelector:@selector(isPasscodeStyle)] && [(id<OKBCacheableView>)view isPasscodeStyle]) return NO;
    id factory = [view respondsToSelector:@selector(factory)] ? [(id<OKBCacheableView>)view factory] : nil;
    if (factory && OKBIsPasscodeFactory(factory)) return NO;
    id rc = [view respondsToSelector:@selector(renderConfig)] ? [(id<OKBCacheableView>)view renderConfig] : nil;
    if (![rc respondsToSelector:@selector(lightKeyboard)]) return NO;
    return ![(id<OKBRenderConfig>)rc lightKeyboard];
}

static id OKBSuffixedKey(id key, NSString *suffix) {
    if (![key isKindOfClass:[NSString class]] || [key hasSuffix:suffix]) return key;
    return [key stringByAppendingString:suffix];
}

// cacheKey returns a string; cacheKeysForRenderFlags: returns a dictionary of
// render flag -> key string (e.g. 1 = key shapes, 4 = characters). The key-shape
// entry is built from the *default* keyplane's token, not from -cacheKey, so every
// value has to be suffixed here or stock gray key shapes get reused.
static id OKBSuffixedKeys(id view, id keys) {
    if (!keys) return keys;
    OKBSettings s = OKBCurrent();
    if (!OKBViewWantsTheme(view, s)) return keys;
    NSString *suffix = OKBThemeSuffix(s);
    if ([keys isKindOfClass:[NSString class]]) return OKBSuffixedKey(keys, suffix);
    if ([keys isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)keys count]];
        [(NSDictionary *)keys enumerateKeysAndObjectsUsingBlock:^(id flag, id key, __unused BOOL *stop) {
            d[flag] = OKBSuffixedKey(key, suffix);
        }];
        return d;
    }
    if ([keys isKindOfClass:[NSArray class]]) {
        NSMutableArray *a = [NSMutableArray arrayWithCapacity:[(NSArray *)keys count]];
        for (id k in (NSArray *)keys) [a addObject:OKBSuffixedKey(k, suffix)];
        return a;
    }
    return keys;
}

static id (*orig_kpCacheKey)(id, SEL);
static id okb_kpCacheKey(id self, SEL _cmd) {
    id key = orig_kpCacheKey(self, _cmd);
    @try { key = OKBSuffixedKeys(self, key); } @catch (__unused id e) {}
    return key;
}

static id (*orig_kpCacheKeys)(id, SEL, id);
static id okb_kpCacheKeys(id self, SEL _cmd, id flags) {
    id keys = orig_kpCacheKeys(self, _cmd, flags);
    @try { keys = OKBSuffixedKeys(self, keys); } @catch (__unused id e) {}
    return keys;
}

static id (*orig_kvCacheKey)(id, SEL);
static id okb_kvCacheKey(id self, SEL _cmd) {
    id key = orig_kvCacheKey(self, _cmd);
    @try { key = OKBSuffixedKeys(self, key); } @catch (__unused id e) {}
    return key;
}

static id (*orig_kvCacheKeys)(id, SEL, id);
static id okb_kvCacheKeys(id self, SEL _cmd, id flags) {
    id keys = orig_kvCacheKeys(self, _cmd, flags);
    @try { keys = OKBSuffixedKeys(self, keys); } @catch (__unused id e) {}
    return keys;
}

static id (*orig_bgCacheKey)(id, SEL);
static id okb_bgCacheKey(id self, SEL _cmd) {
    id key = orig_bgCacheKey(self, _cmd);
    @try { key = OKBSuffixedKeys(self, key); } @catch (__unused id e) {}
    return key;
}

static id (*orig_bgCacheKeys)(id, SEL, id);
static id okb_bgCacheKeys(id self, SEL _cmd, id flags) {
    id keys = orig_bgCacheKeys(self, _cmd, flags);
    @try { keys = OKBSuffixedKeys(self, keys); } @catch (__unused id e) {}
    return keys;
}

#pragma mark - hooks: key rendering

static id (*orig_traitsForKey)(id, SEL, id, id);
static id okb_traitsForKey(id self, SEL _cmd, id key, id keyplane) {
    id traits = orig_traitsForKey(self, _cmd, key, keyplane);
    @try { OKBProcessKeyTraits(self, traits); } @catch (__unused id e) {}
    return traits;
}

static id (*orig_backgroundTraits)(id, SEL, id);
static id okb_backgroundTraits(id self, SEL _cmd, id keyplane) {
    id traits = orig_backgroundTraits(self, _cmd, keyplane);
    @try {
        OKBSettings s = OKBCurrent();
        if (traits && s.blackKeys && OKBShouldTheme(self, s)) OKBBlackBackground(traits);
    } @catch (__unused id e) {}
    return traits;
}

static BOOL (*orig_cacheEnabled)(id, SEL);
static BOOL okb_cacheEnabled(id self, SEL _cmd) {
    if (!atomic_load(&gCachePassthrough) && OKBThemeActive(OKBCurrent())) return NO;
    return orig_cacheEnabled ? orig_cacheEnabled(self, _cmd) : NO;
}

static void (*orig_keyplaneDisplayLayer)(id, SEL, id);
static void okb_keyplaneDisplayLayer(id self, SEL _cmd, id layer) {
    orig_keyplaneDisplayLayer(self, _cmd, layer);
    OKBScheduleSelfTest();
}

static void (*orig_keyViewDisplayLayer)(id, SEL, id);
static void okb_keyViewDisplayLayer(id self, SEL _cmd, id layer) {
    orig_keyViewDisplayLayer(self, _cmd, layer);
    OKBScheduleSelfTest();
}

#pragma mark - glow (drawn into the key images by UIKBRenderer)

// Only keys we themed: their trait hash carries our "_okb" suffix (survives copies).
static BOOL OKBTraitsAreThemed(id traits) {
    if (!traits || ![traits respondsToSelector:@selector(hashString)]) return NO;
    NSString *hs = [(id<OKBRenderTraits>)traits hashString];
    return [hs isKindOfClass:[NSString class]] && [hs rangeOfString:@"_okb"].location != NSNotFound;
}

static CGContextRef OKBRendererContext(id renderer, double *scale) {
    if (![renderer respondsToSelector:@selector(context)]) return NULL;
    if ([renderer respondsToSelector:@selector(colorDetectMode)] && [(id<OKBRenderer>)renderer colorDetectMode]) return NULL;
    double sc = [renderer respondsToSelector:@selector(scale)] ? [(id<OKBRenderer>)renderer scale] : 0;
    *scale = sc > 0 ? sc : 3.0;
    return [(id<OKBRenderer>)renderer context];
}

// Letters, symbols and glyph images: draw them with a soft shadow in the label color.
// Shadow blur is in device pixels (not affected by the CTM), hence * scale.
static void (*orig_renderKeyContents)(id, SEL, id, id);
static void okb_renderKeyContents(id self, SEL _cmd, id contents, id traits) {
    OKBSettings s = OKBCurrent();
    UIColor *c = (s.enabled && s.glowLetters && OKBTraitsAreThemed(traits)) ? OKBLabelUIColor() : nil;
    double scale = 3.0;
    CGContextRef ctx = c ? OKBRendererContext(self, &scale) : NULL;
    if (!ctx) {
        orig_renderKeyContents(self, _cmd, contents, traits);
        return;
    }
    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeZero, 4.0 * scale, [c colorWithAlphaComponent:0.95].CGColor);
    orig_renderKeyContents(self, _cmd, contents, traits);
    CGContextRestoreGState(ctx);
}

// Key shapes: after UIKit fills the (black) key, stroke its outline with a faint,
// glowing line in the label color.
static void OKBDrawGlowRim(id renderer, id traits) {
    OKBSettings s = OKBCurrent();
    if (!(s.enabled && s.glowEdges && OKBTraitsAreThemed(traits))) return;
    if (![renderer respondsToSelector:@selector(addPathForTraits:displayRect:)]) return;
    UIColor *c = OKBLabelUIColor();
    double scale = 3.0;
    CGContextRef ctx = c ? OKBRendererContext(renderer, &scale) : NULL;
    if (!ctx) return;
    CGContextSaveGState(ctx);
    CGContextBeginPath(ctx);
    CGRect display = CGRectZero;
    [(id<OKBRenderer>)renderer addPathForTraits:traits displayRect:&display];
    if (!CGContextIsPathEmpty(ctx)) {
        CGContextSetLineWidth(ctx, 1.0);
        CGContextSetStrokeColorWithColor(ctx, [c colorWithAlphaComponent:0.45].CGColor);
        CGContextSetShadowWithColor(ctx, CGSizeZero, 3.0 * scale, [c colorWithAlphaComponent:0.9].CGColor);
        CGContextStrokePath(ctx);
    }
    CGContextRestoreGState(ctx);
}

static __thread int gBackgroundDepth;   // the two variants may call each other: draw once

static void (*orig_renderBackground)(id, SEL, id);
static void okb_renderBackground(id self, SEL _cmd, id traits) {
    gBackgroundDepth++;
    orig_renderBackground(self, _cmd, traits);
    gBackgroundDepth--;
    if (gBackgroundDepth == 0) {
        @try { OKBDrawGlowRim(self, traits); } @catch (__unused id e) {}
    }
}

static void (*orig_renderBackgroundCaching)(id, SEL, id, BOOL);
static void okb_renderBackgroundCaching(id self, SEL _cmd, id traits, BOOL allowCaching) {
    gBackgroundDepth++;
    orig_renderBackgroundCaching(self, _cmd, traits, allowCaching);
    gBackgroundDepth--;
    if (gBackgroundDepth == 0) {
        @try { OKBDrawGlowRim(self, traits); } @catch (__unused id e) {}
    }
}

// Ordinary views (prediction words, dock icons): a layer shadow does the same job.
static void OKBApplyGlowLayer(CALayer *layer, UIColor *color) {
    if (!layer) return;
    if (color) {
        CGColorRef cg = color.CGColor;
        if (layer.shadowOpacity != 0.85f || !layer.shadowColor || !CGColorEqualToColor(layer.shadowColor, cg)) {
            layer.shadowColor = cg;
            layer.shadowOffset = CGSizeZero;
            layer.shadowRadius = 3.5;
            layer.shadowOpacity = 0.85f;
        }
    } else if (layer.shadowOpacity == 0.85f && layer.shadowRadius == 3.5) {
        layer.shadowOpacity = 0;     // only undo a glow we added
    }
}

static id (*orig_darkGlyphColor)(id, SEL);
static id okb_darkGlyphColor(id self, SEL _cmd) {
    OKBSettings s = OKBCurrent();
    if (s.enabled && s.tintDock) {
        UIColor *c = OKBLabelUIColor();
        if (c) return c;
    }
    return orig_darkGlyphColor(self, _cmd);
}

#pragma mark - hooks: backgrounds (behaviour of the original OledKeyboard)

static BOOL OKBViewIsDark(id view) {
    if (!view) return NO;
    if ([view respondsToSelector:@selector(_mapkit_isDarkModeEnabled)])
        return [(id<OKBKeyboardBits>)view _mapkit_isDarkModeEnabled];
    UIViewController *vc = [view respondsToSelector:@selector(_viewControllerForAncestor)]
                         ? [(id<OKBKeyboardBits>)view _viewControllerForAncestor] : nil;
    UITraitCollection *tc = vc ? vc.traitCollection
                          : ([view isKindOfClass:[UIView class]] ? [(UIView *)view traitCollection] : nil);
    return tc.userInterfaceStyle == UIUserInterfaceStyleDark;
}

static UIColor *OKBBackdropColor(id view) {
    return OKBViewIsDark(view) ? [UIColor blackColor] : [UIColor clearColor];
}

static void (*orig_keyboardDisplayLayer)(id, SEL, id);
static void okb_keyboardDisplayLayer(UIView *self, SEL _cmd, id layer) {
    orig_keyboardDisplayLayer(self, _cmd, layer);
    if (OKBCurrent().enabled) self.backgroundColor = OKBBackdropColor(self);
}

static id (*orig_currentTextSuggestions)(id, SEL);
static id okb_currentTextSuggestions(UIViewController *self, SEL _cmd) {
    if (OKBCurrent().enabled) {
        Class kbClass = objc_getClass("UIKeyboard");
        UIView *kb = [(id)kbClass respondsToSelector:@selector(activeKeyboard)]
                   ? [(Class<OKBKeyboardBits>)kbClass activeKeyboard] : nil;
        UIColor *c = OKBBackdropColor(kb);
        self.view.backgroundColor = c;
        if ([kb isKindOfClass:[UIView class]]) kb.backgroundColor = c;
    }
    return orig_currentTextSuggestions(self, _cmd);
}

static void (*orig_dockLayoutSubviews)(id, SEL);
// Dock icons under the keys: the globe, the mic, and buttons other tweaks put there
// (e.g. Textyle). Template / SF Symbol images follow tintColor; UIKit's own dock
// items also ask +[UIKeyboardDockItem _darkStyleGlyphColor] (hooked above).
static void OKBTintDockSubviews(UIView *view, UIColor *color, UIColor *glow, int depth) {
    if (depth > 6) return;
    for (UIView *v in view.subviews) {
        if (([v isKindOfClass:[UIButton class]] || [v isKindOfClass:[UIImageView class]]) && ![v.tintColor isEqual:color])
            v.tintColor = color;
        if ([v isKindOfClass:[UIButton class]]) OKBApplyGlowLayer(v.layer, glow);
        OKBTintDockSubviews(v, color, glow, depth + 1);
    }
}

static void okb_dockLayoutSubviews(UIView *self, SEL _cmd) {
    orig_dockLayoutSubviews(self, _cmd);
    OKBSettings s = OKBCurrent();
    if (!s.enabled) return;
    self.backgroundColor = OKBBackdropColor(self);
    if (s.tintDock && OKBViewIsDark(self)) {
        UIColor *c = OKBLabelUIColor();
        if (c) OKBTintDockSubviews(self, c, s.glowLetters ? c : nil, 0);
    }
}

static Class OKBLazyClass(Class *slot, const char *name) {
    if (!*slot) *slot = objc_getClass(name);
    return *slot;
}

static void (*orig_inputViewLayoutSubviews)(id, SEL);
static void okb_inputViewLayoutSubviews(UIView *self, SEL _cmd) {
    orig_inputViewLayoutSubviews(self, _cmd);
    if (!OKBCurrent().enabled) return;
    static Class emojiSearch, autoFill;
    Class a = OKBLazyClass(&emojiSearch, "TUIEmojiSearchInputView");
    Class b = OKBLazyClass(&autoFill, "_SFAutoFillInputView");
    if ((a && [self isKindOfClass:a]) || (b && [self isKindOfClass:b]))
        self.backgroundColor = OKBBackdropColor(self);
}

static void (*orig_effectLayoutSubviews)(id, SEL);
static void okb_effectLayoutSubviews(UIView *self, SEL _cmd) {
    orig_effectLayoutSubviews(self, _cmd);
    if (OKBCurrent().enabled && OKBViewIsDark(self)) {
        if ([self respondsToSelector:@selector(setBackgroundEffects:)])
            [(id<OKBKeyboardBits>)self setBackgroundEffects:nil];
        self.backgroundColor = [UIColor blackColor];
    }
}

#pragma mark - hooks: prediction bar words (TextInputUI)
//
// Each suggestion is a TUIPredictionViewCell with a UILabel ("normalLabel") and a
// UIMorphingLabel. The cell picks its colors in _updateColorsForRenderConfig:highlighted:
// and builds text attributes in displayTextAttributesForMultiline:header:. We swap the
// text color at every one of those points, only on a dark keyboard.

static Class gPredictionCellClass;

// works for TUIPredictionViewCell and TUIPredictionView (both have -renderConfig)
static BOOL OKBPredictionViewIsDark(id view) {
    id rc = [view respondsToSelector:@selector(renderConfig)] ? [(id<OKBPredictionCell>)view renderConfig] : nil;
    if ([rc respondsToSelector:@selector(lightKeyboard)]) return ![(id<OKBRenderConfig>)rc lightKeyboard];
    return OKBViewIsDark(view);
}

// colored words
static BOOL OKBPredictionThemeActive(id cell) {
    OKBSettings s = OKBCurrent();
    return s.enabled && s.colorPredictions && OKBPredictionViewIsDark(cell);
}

// black box behind the suggested / autocorrect word (and the press highlight)
static BOOL OKBPredictionBlackActive(id view) {
    OKBSettings s = OKBCurrent();
    return s.enabled && s.blackKeys && OKBPredictionViewIsDark(view);
}

static void OKBBlackenPredictionCell(id cell) {
    static __thread BOOL busy;   // the setters below can re-enter our cell hooks
    if (busy || !OKBPredictionBlackActive(cell)) return;
    busy = YES;
    UIColor *black = [UIColor blackColor];
    id<OKBPredictionCell> c = cell;
    if ([cell respondsToSelector:@selector(backgroundViewHighlightColor)] &&
        [cell respondsToSelector:@selector(setBackgroundViewHighlightColor:)] &&
        ![[c backgroundViewHighlightColor] isEqual:black])
        [c setBackgroundViewHighlightColor:black];
    if ([cell respondsToSelector:@selector(highlightColor)] && [cell respondsToSelector:@selector(setHighlightColor:)] &&
        ![[c highlightColor] isEqual:black])
        [c setHighlightColor:black];
    UIView *bg = [cell respondsToSelector:@selector(backgroundView)] ? [c backgroundView] : nil;
    UIColor *bgColor = [bg isKindOfClass:[UIView class]] ? bg.backgroundColor : nil;
    if (bgColor && CGColorGetAlpha(bgColor.CGColor) > 0.01 && ![bgColor isEqual:black]) bg.backgroundColor = black;
    busy = NO;
}

static void OKBApplyPredictionColors(id cell) {
    OKBBlackenPredictionCell(cell);
    UILabel *normal = [cell respondsToSelector:@selector(normalLabel)] ? [(id<OKBPredictionCell>)cell normalLabel] : nil;
    id morph = [cell respondsToSelector:@selector(morphingLabel)] ? [(id<OKBPredictionCell>)cell morphingLabel] : nil;
    UIColor *c = OKBPredictionThemeActive(cell) ? OKBLabelUIColor() : nil;
    UIColor *glow = (c && OKBCurrent().glowLetters) ? c : nil;
    if ([normal isKindOfClass:[UILabel class]]) OKBApplyGlowLayer(normal.layer, glow);
    if ([morph isKindOfClass:[UIView class]]) OKBApplyGlowLayer([(UIView *)morph layer], glow);
    if (!c) return;
    if ([normal isKindOfClass:[UILabel class]] && ![normal.textColor isEqual:c]) normal.textColor = c;
    if ([morph respondsToSelector:@selector(textColor)] && [morph respondsToSelector:@selector(setTextColor:)]) {
        if (![[(id<OKBColoredLabel>)morph textColor] isEqual:c]) [(id<OKBColoredLabel>)morph setTextColor:c];
    }
}

// +[TUIPredictionViewCell cellHighlightColorForDarkStyle:]
static id (*orig_predCellHighlightColor)(id, SEL, BOOL);
static id okb_predCellHighlightColor(id self, SEL _cmd, BOOL darkStyle) {
    OKBSettings s = OKBCurrent();
    if (darkStyle && s.enabled && s.blackKeys) return [UIColor blackColor];
    return orig_predCellHighlightColor(self, _cmd, darkStyle);
}

// -[TUIPredictionView setHighlightColor:] (the view hands this to its cells)
static void (*orig_predViewSetHighlightColor)(id, SEL, id);
static void okb_predViewSetHighlightColor(id self, SEL _cmd, id color) {
    if (OKBPredictionBlackActive(self)) color = [UIColor blackColor];
    orig_predViewSetHighlightColor(self, _cmd, color);
}

static NSDictionary *OKBRecolorAttributes(id cell, NSDictionary *attrs) {
    if (![attrs isKindOfClass:[NSDictionary class]] || !attrs[NSForegroundColorAttributeName]) return attrs;
    if (!OKBPredictionThemeActive(cell)) return attrs;
    UIColor *c = OKBLabelUIColor();
    if (!c) return attrs;
    NSMutableDictionary *m = [attrs mutableCopy];
    m[NSForegroundColorAttributeName] = c;
    return m;
}

static void (*orig_predSetTextColor)(id, SEL, id);
static void okb_predSetTextColor(id self, SEL _cmd, id color) {
    if (OKBPredictionThemeActive(self)) {
        UIColor *c = OKBLabelUIColor();
        if (c) color = c;
    }
    orig_predSetTextColor(self, _cmd, color);
}

static void (*orig_predUpdateColors)(id, SEL, id, BOOL);
static void okb_predUpdateColors(id self, SEL _cmd, id renderConfig, BOOL highlighted) {
    orig_predUpdateColors(self, _cmd, renderConfig, highlighted);
    OKBApplyPredictionColors(self);
}

static void (*orig_predLayoutSubviews)(id, SEL);
static void okb_predLayoutSubviews(id self, SEL _cmd) {
    orig_predLayoutSubviews(self, _cmd);
    OKBApplyPredictionColors(self);
}

static id (*orig_predDisplayAttrs)(id, SEL, BOOL, BOOL);
static id okb_predDisplayAttrs(id self, SEL _cmd, BOOL multiline, BOOL header) {
    return OKBRecolorAttributes(self, orig_predDisplayAttrs(self, _cmd, multiline, header));
}

static id (*orig_predHeaderAttrs)(id, SEL);
static id okb_predHeaderAttrs(id self, SEL _cmd) {
    return OKBRecolorAttributes(self, orig_predHeaderAttrs(self, _cmd));
}

// After a settings change: let each visible cell recompute its stock colors (our hooks
// then re-apply ours if the theme is on), so turning the option off restores white.
static void OKBRefreshPredictionCells(UIView *root) {
    if (!root || !gPredictionCellClass) return;
    SEL update = @selector(_updateColorsForRenderConfig:highlighted:);
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count && visited++ < 4000) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([v isKindOfClass:gPredictionCellClass]) {
            if ([v respondsToSelector:update] && [v respondsToSelector:@selector(renderConfig)]) {
                BOOL hl = [v respondsToSelector:@selector(highlighted)]
                        ? ((BOOL (*)(id, SEL))objc_msgSend)(v, @selector(highlighted)) : NO;
                ((void (*)(id, SEL, id, BOOL))objc_msgSend)(v, update, [(id<OKBPredictionCell>)v renderConfig], hl);
            }
            OKBApplyPredictionColors(v);
            [v setNeedsLayout];
            continue;
        }
        [stack addObjectsFromArray:v.subviews];
    }
}

#pragma mark - hook installation

static BOOL OKBHookMethod(Class cls, SEL sel, IMP replacement, IMP *orig) {
    if (!cls || !sel || !replacement || !orig) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    IMP current = method_getImplementation(m);
    if (class_addMethod(cls, sel, replacement, method_getTypeEncoding(m))) {
        *orig = current;                         // inherited: we now override it on cls
    } else {
        *orig = method_setImplementation(m, replacement);
    }
    return *orig != NULL;
}

static BOOL OKBHookClassMethod(Class cls, SEL sel, IMP replacement, IMP *orig) {
    return cls ? OKBHookMethod(object_getClass(cls), sel, replacement, orig) : NO;
}

#define OKB_HOOK(clsName, selName, fn) \
    OKBHookMethod(objc_getClass(clsName), @selector(selName), (IMP)&okb_##fn, (IMP *)&orig_##fn)

static void OKBInstallHooks(void) {
    // backgrounds (original tweak)
    OKB_HOOK("UIKeyboard", displayLayer:, keyboardDisplayLayer);
    OKB_HOOK("UIPredictionViewController", _currentTextSuggestions, currentTextSuggestions);
    OKB_HOOK("UIKeyboardDockView", layoutSubviews, dockLayoutSubviews);
    OKB_HOOK("UIInputView", layoutSubviews, inputViewLayoutSubviews);
    OKB_HOOK("UIKBVisualEffectView", layoutSubviews, effectLayoutSubviews);

    // keys
    OKB_HOOK("UIKBRenderFactory", traitsForKey:onKeyplane:, traitsForKey);
    OKB_HOOK("UIKBRenderFactory", backgroundTraitsForKeyplane:, backgroundTraits);
    OKB_HOOK("UIKBKeyplaneView", displayLayer:, keyplaneDisplayLayer);
    OKB_HOOK("UIKBKeyView", displayLayer:, keyViewDisplayLayer);
    OKB_HOOK("UIKBRenderer", renderKeyContents:withTraits:, renderKeyContents);
    OKB_HOOK("UIKBRenderer", renderBackgroundTraits:, renderBackground);
    OKB_HOOK("UIKBRenderer", renderBackgroundTraits:allowCaching:, renderBackgroundCaching);
    OKB_HOOK("UIKBKeyplaneView", cacheKey, kpCacheKey);
    OKB_HOOK("UIKBKeyplaneView", cacheKeysForRenderFlags:, kpCacheKeys);
    OKB_HOOK("UIKBKeyView", cacheKey, kvCacheKey);
    OKB_HOOK("UIKBKeyView", cacheKeysForRenderFlags:, kvCacheKeys);
    OKB_HOOK("UIKBBackgroundView", cacheKey, bgCacheKey);
    OKB_HOOK("UIKBBackgroundView", cacheKeysForRenderFlags:, bgCacheKeys);
    OKBHookClassMethod(objc_getClass("UIKeyboardCache"), @selector(enabled),
                       (IMP)&okb_cacheEnabled, (IMP *)&orig_cacheEnabled);
    OKBHookClassMethod(objc_getClass("UIKeyboardDockItem"), @selector(_darkStyleGlyphColor),
                       (IMP)&okb_darkGlyphColor, (IMP *)&orig_darkGlyphColor);

    // prediction bar words. UIKit loads TextInputUI lazily; load it now so the class
    // exists to be hooked (same approach as other keyboard tweaks).
    dlopen("/System/Library/PrivateFrameworks/TextInputUI.framework/TextInputUI", RTLD_LAZY);
    gPredictionCellClass = objc_getClass("TUIPredictionViewCell");
    OKB_HOOK("TUIPredictionViewCell", setTextColor:, predSetTextColor);
    OKB_HOOK("TUIPredictionViewCell", _updateColorsForRenderConfig:highlighted:, predUpdateColors);
    OKB_HOOK("TUIPredictionViewCell", layoutSubviews, predLayoutSubviews);
    OKB_HOOK("TUIPredictionViewCell", displayTextAttributesForMultiline:header:, predDisplayAttrs);
    OKB_HOOK("TUIPredictionViewCell", headerTextAttributes, predHeaderAttrs);
    OKBHookClassMethod(objc_getClass("TUIPredictionViewCell"), @selector(cellHighlightColorForDarkStyle:),
                       (IMP)&okb_predCellHighlightColor, (IMP *)&orig_predCellHighlightColor);
    OKB_HOOK("TUIPredictionView", setHighlightColor:, predViewSetHighlightColor);

#if OKB_SIMULATOR
    atomic_store(&gNameHookInstalled, getenv("OKB_SIM_ASSUME_NAME_HOOK") != NULL);
#else
    void *sym = dlsym(RTLD_DEFAULT, "UIKBGetNamedColor");
    if (sym) {
        MSHookFunction(sym, (void *)&okb_UIKBGetNamedColor, (void **)&orig_UIKBGetNamedColor);
        atomic_store(&gNameHookInstalled, orig_UIKBGetNamedColor != NULL);
    }
#endif
}

#pragma mark - init

__attribute__((constructor)) static void OKBInit(void) {
    @autoreleasepool {
        gColorCache = [NSMutableDictionary dictionary];
        gIsSpringBoard = [[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.springboard"];
        if (notify_register_check(OKB_NOTIFY_STATE, &gStateToken) != NOTIFY_STATUS_OK)
            gStateToken = NOTIFY_TOKEN_INVALID;
        gSettings = OKBDefaultSettings();
        OKBReloadSettings();
        OKBInstallHooks();

        int changedToken;
        notify_register_dispatch(OKB_NOTIFY_CHANGED, &changedToken, dispatch_get_main_queue(), ^(__unused int t) {
            OKBSettingsMayHaveChanged();
        });
        // a suspended app can miss the notification; check again when it comes back
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *n) {
            OKBSettingsMayHaveChanged();
        }];
        // At every app launch (and every respring): drop this process's keyboard image
        // cache. Unsandboxed apps (TrollStore installs, SpringBoard) map keyboard images
        // straight from disk; this clears anything rendered before this version, e.g. stock
        // gray keys, or themed images 0.1.0-0.1.2 stored under Apple's own keys.
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *n) {
            OKBPurgeKeyboardCache();
        }];
    }
}
