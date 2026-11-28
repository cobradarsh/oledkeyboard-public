// Simulator probe for OledKeyboard (CI only - never shipped).
//
// Tweak/OKBTweak.m is compiled straight into this app with OKB_SIMULATOR=1, so its
// constructor installs the same Objective-C hooks it installs on a phone. The one hook
// a simulator cannot do (patching the C function UIKBGetNamedColor) is emulated from
// lldb by sim/lldb_okb.py. The app shows a dark keyboard, logs what it finds, and can
// switch the label color mid-run to exercise the live-refresh path.
//
// Environment (pass as SIMCTL_CHILD_<name>):
//   OKB_SIM_STOCK=1            tweak disabled (baseline screenshot)
//   OKB_SIM_COLOR1=#RRGGBB     first label color
//   OKB_SIM_COLOR2=#RRGGBB     second label color, applied after OKB_SIM_CHANGE_AFTER s
//   OKB_SIM_ASSUME_NAME_HOOK=1 tell the tweak its color-name hook is live

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <notify.h>
#include "../../Shared/OKBShared.h"

extern unsigned OKBSimCounters(unsigned which);

static NSFileHandle *gLogFile;

static void PLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void PLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[OKBProbe] %@", s);
    if (!gLogFile) {
        NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"okb_probe.log"];
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
        gLogFile = [NSFileHandle fileHandleForWritingAtPath:path];
    }
    [gLogFile writeData:[[s stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
    [gLogFile synchronizeFile];
}

static uint32_t EnvColor(const char *name, uint32_t fallback) {
    const char *v = getenv(name);
    uint32_t rgba;
    return (v && OKBParseHexColor(v, &rgba)) ? rgba : fallback;
}

static void PublishState(BOOL enabled, uint32_t rgba) {
    OKBSettings s = OKBDefaultSettings();
    s.enabled = enabled;
    s.labelRGBA = rgba;
    int tok = NOTIFY_TOKEN_INVALID;
    notify_register_check(OKB_NOTIFY_STATE, &tok);
    notify_set_state(tok, OKBPackSettings(s));
    notify_post(OKB_NOTIFY_CHANGED);
    PLog(@"published state enabled=%d color=%08X", enabled, rgba);
}

static NSString *DescribeColor(CGColorRef c) {
    if (!c) return @"NULL";
    size_t n = CGColorGetNumberOfComponents(c);
    const CGFloat *k = CGColorGetComponents(c);
    NSMutableString *s = [NSMutableString stringWithString:@"("];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%s%.3f", i ? "," : "", k[i]];
    [s appendString:@")"];
    return s;
}

static void RunNameExperiment(void) {
    CGColorRef (*getNamed)(CFStringRef) = (CGColorRef (*)(CFStringRef))dlsym(RTLD_DEFAULT, "UIKBGetNamedColor");
    PLog(@"UIKBGetNamedColor = %p", getNamed);
    if (!getNamed) return;
    NSArray *names = @[ @"UIKBColorWhite", @"UIKBColorBlack", @"UIKBColorRed", @"UIKBColorBlue",
                        @"UIKBColorKeyGrayKeyDarkBackground", @"#FF0000", @"rgb(255,0,0)", @"OKBC_FF0000FF" ];
    for (NSString *n in names) PLog(@"  named %@ -> %@", n, DescribeColor(getNamed((__bridge CFStringRef)n)));
    Class cache = objc_getClass("UIKeyboardCache");
    if ([(id)cache respondsToSelector:@selector(enabled)])
        PLog(@"+[UIKeyboardCache enabled] = %d", ((BOOL (*)(id, SEL))objc_msgSend)(cache, @selector(enabled)));
}

static void DumpViews(UIView *v, int depth, int *budget) {
    if (!v || *budget <= 0 || depth > 9) return;
    (*budget)--;
    CGFloat w = 0, a = 0;
    UIColor *bg = v.backgroundColor;
    CGFloat r = 0, g = 0, b = 0;
    NSString *bgs = @"nil";
    if (bg && [bg getRed:&r green:&g blue:&b alpha:&a]) bgs = [NSString stringWithFormat:@"%.2f,%.2f,%.2f,%.2f", r, g, b, a];
    else if (bg && [bg getWhite:&w alpha:&a]) bgs = [NSString stringWithFormat:@"w%.2f,%.2f", w, a];
    PLog(@"%*s%@ %@ bg=%@%@", depth * 2, "", NSStringFromClass([v class]), NSStringFromCGRect(v.frame), bgs,
         v.hidden ? @" hidden" : @"");
    for (UIView *sub in v.subviews) DumpViews(sub, depth + 1, budget);
}

static void DumpKeyboardWindows(void) {
    NSArray *windows = nil;
    SEL all = NSSelectorFromString(@"allWindowsIncludingInternalWindows:onlyVisibleWindows:");
    if ([UIWindow respondsToSelector:all])
        windows = ((NSArray * (*)(id, SEL, BOOL, BOOL))objc_msgSend)([UIWindow class], all, YES, NO);
    int budget = 400;
    for (UIWindow *w in windows) {
        NSString *cls = NSStringFromClass([w class]);
        if ([cls containsString:@"Keyboard"] || [cls containsString:@"TextEffects"]) DumpViews(w, 0, &budget);
    }
}

static void LogCounters(NSString *when) {
    PLog(@"[%@] traits with our color name: %u, resolved by our resolver: %u", when, OKBSimCounters(0), OKBSimCounters(1));
}

@interface ProbeViewController : UIViewController
@property (nonatomic, strong) UITextField *field;
@end

@implementation ProbeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    UITextField *f = [[UITextField alloc] initWithFrame:CGRectMake(20, 120, self.view.bounds.size.width - 40, 44)];
    f.borderStyle = UITextBorderStyleRoundedRect;
    f.placeholder = @"OledKeyboard probe";
    f.keyboardAppearance = UIKeyboardAppearanceDark;
    f.autocorrectionType = UITextAutocorrectionTypeYes;
    [self.view addSubview:f];
    self.field = f;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    RunNameExperiment();
    double changeAfter = getenv("OKB_SIM_CHANGE_AFTER") ? atof(getenv("OKB_SIM_CHANGE_AFTER")) : 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id impl = ((id (*)(id, SEL))objc_msgSend)((id)objc_getClass("UIKeyboardImpl"), NSSelectorFromString(@"sharedInstance"));
        SEL minimize = NSSelectorFromString(@"setAutomaticMinimizationEnabled:");
        if ([impl respondsToSelector:minimize]) ((void (*)(id, SEL, BOOL))objc_msgSend)(impl, minimize, NO);
        BOOL ok = [self.field becomeFirstResponder];
        PLog(@"becomeFirstResponder -> %d", ok);
    });
    // type a misspelled word so the prediction bar shows its boxed autocorrect suggestion
    const char *typeText = getenv("OKB_SIM_TYPE");
    if (typeText) {
        NSString *t = @(typeText);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.field insertText:t];
            PLog(@"typed %@", t);
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LogCounters(@"t+8s");
        DumpKeyboardWindows();
    });
    if (changeAfter > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(changeAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LogCounters(@"before color change");
            PublishState(YES, EnvColor("OKB_SIM_COLOR2", 0x30D158FF));
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((changeAfter + 20) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LogCounters(@"after color change");
        });
    }
}

@end

@interface ProbeAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation ProbeAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.window.rootViewController = [ProbeViewController new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        BOOL stock = getenv("OKB_SIM_STOCK") != NULL;
        PLog(@"probe start stock=%d assumeHook=%d", stock, getenv("OKB_SIM_ASSUME_NAME_HOOK") != NULL);
        PublishState(!stock, EnvColor("OKB_SIM_COLOR1", 0xFF2D55FF));
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([ProbeAppDelegate class]));
    }
}
