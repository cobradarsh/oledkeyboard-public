// OKBRootListController.m - Settings > OLED Keyboard
//
// Switches, a "Color" row that opens the system color picker, a row of preset
// swatches, and a text field to try the keyboard without leaving Settings.
// Every change is written to the com.dvntm.oledkeyboard domain AND mirrored into
// notify state, so the tweak can read it inside sandboxed apps (see OKBShared.h).

#import <UIKit/UIKit.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>
#import <Preferences/PSTableCell.h>
#import <notify.h>
#include <math.h>
#include "../Shared/OKBShared.h"

#define OKB_CF_DOMAIN CFSTR(OKB_DOMAIN)

#pragma mark - prefs helpers

static id OKBPref(NSString *key) {
    if (!key) return nil;
    return CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key, OKB_CF_DOMAIN));
}

static void OKBSetPref(NSString *key, id value) {
    if (!key) return;
    CFPreferencesSetAppValue((__bridge CFStringRef)key, (__bridge CFPropertyListRef)value, OKB_CF_DOMAIN);
    CFPreferencesAppSynchronize(OKB_CF_DOMAIN);
}

static BOOL OKBPrefBool(const char *key, BOOL fallback) {
    id v = OKBPref(@(key));
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : fallback;
}

static uint32_t OKBPrefLabelRGBA(void) {
    id v = OKBPref(@OKB_KEY_LABEL_COLOR);
    uint32_t rgba;
    if ([v isKindOfClass:[NSString class]] && OKBParseHexColor([v UTF8String], &rgba)) return rgba | 0xFFu;
    return OKB_DEFAULT_LABEL_RGBA;
}

static OKBSettings OKBReadSettings(void) {
    CFPreferencesAppSynchronize(OKB_CF_DOMAIN);
    OKBSettings s = OKBDefaultSettings();
    s.enabled     = OKBPrefBool(OKB_KEY_ENABLED, s.enabled);
    s.blackKeys   = OKBPrefBool(OKB_KEY_BLACK_KEYS, s.blackKeys);
    s.colorLabels = OKBPrefBool(OKB_KEY_COLOR_LABELS, s.colorLabels);
    s.tintDock    = OKBPrefBool(OKB_KEY_TINT_DOCK, s.tintDock);
    s.colorPredictions = OKBPrefBool(OKB_KEY_COLOR_PREDICTIONS, s.colorPredictions);
    s.glowLetters = OKBPrefBool(OKB_KEY_GLOW_LETTERS, s.glowLetters);
    s.glowEdges   = OKBPrefBool(OKB_KEY_GLOW_EDGES, s.glowEdges);
    s.labelRGBA   = OKBPrefLabelRGBA();
    return s;
}

// Mirror into notify state first, then tell every process to reload.
static void OKBPublish(void) {
    static int token = NOTIFY_TOKEN_INVALID;
    if (token == NOTIFY_TOKEN_INVALID && notify_register_check(OKB_NOTIFY_STATE, &token) != NOTIFY_STATUS_OK)
        token = NOTIFY_TOKEN_INVALID;
    if (token != NOTIFY_TOKEN_INVALID) notify_set_state(token, OKBPackSettings(OKBReadSettings()));
    notify_post(OKB_NOTIFY_CHANGED);
}

static UIColor *OKBColorFromRGBA(uint32_t rgba) {
    return [UIColor colorWithRed:((rgba >> 24) & 0xFF) / 255.0
                           green:((rgba >> 16) & 0xFF) / 255.0
                            blue:((rgba >> 8) & 0xFF) / 255.0
                           alpha:1.0];
}

static CGFloat OKBClamp01(CGFloat v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }

static NSString *OKBHexFromColor(UIColor *color) {
    CGFloat r = 0, g = 0, b = 0, a = 1, w = 0;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) {
        if ([color getWhite:&w alpha:&a]) r = g = b = w;
    }
    return [NSString stringWithFormat:@"#%02X%02X%02X",
            (int)lround(OKBClamp01(r) * 255), (int)lround(OKBClamp01(g) * 255), (int)lround(OKBClamp01(b) * 255)];
}

static NSArray<NSString *> *OKBPresetHexes(void) {
    return @[ @"#FF453A", @"#FF9F0A", @"#FFD60A", @"#30D158", @"#64D2FF",
              @"#0A84FF", @"#BF5AF2", @"#FF375F", @"#FFFFFF" ];
}

static NSArray<NSString *> *OKBPresetNames(void) {
    return @[ @"Red", @"Orange", @"Yellow", @"Green", @"Cyan", @"Blue", @"Purple", @"Pink", @"White" ];
}

#pragma mark - controller

@interface OKBRootListController : PSListController <UIColorPickerViewControllerDelegate>
- (void)applyLabelColorHex:(NSString *)hex;
@end

#pragma mark - "Color" row: swatch + hex

@interface OKBColorCell : PSTableCell
@end

@implementation OKBColorCell {
    UIView *_swatch;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:reuseIdentifier specifier:specifier];
    if (self) {
        _swatch = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 30, 30)];
        _swatch.layer.cornerRadius = 15;
        _swatch.layer.borderWidth = 1;
        _swatch.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.6].CGColor;
        _swatch.userInteractionEnabled = NO;
        self.accessoryView = _swatch;
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    uint32_t rgba = OKBPrefLabelRGBA();
    _swatch.backgroundColor = OKBColorFromRGBA(rgba);
    self.textLabel.textColor = [UIColor labelColor];
    self.detailTextLabel.text = [NSString stringWithFormat:@"#%06X", (unsigned)(rgba >> 8)];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.textLabel.textColor = [UIColor labelColor];   // a button row, but should read like a normal row
}

@end

#pragma mark - preset swatches row

@interface OKBPresetsCell : PSTableCell
@end

@implementation OKBPresetsCell {
    NSArray<UIButton *> *_buttons;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier specifier:specifier];
    if (self) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        UIStackView *stack = [[UIStackView alloc] init];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.alignment = UIStackViewAlignmentCenter;
        stack.distribution = UIStackViewDistributionEqualSpacing;
        stack.translatesAutoresizingMaskIntoConstraints = NO;

        NSMutableArray *buttons = [NSMutableArray array];
        NSArray *hexes = OKBPresetHexes(), *names = OKBPresetNames();
        for (NSUInteger i = 0; i < hexes.count; i++) {
            uint32_t rgba = OKB_DEFAULT_LABEL_RGBA;
            OKBParseHexColor([hexes[i] UTF8String], &rgba);
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            b.tag = (NSInteger)i;
            b.backgroundColor = OKBColorFromRGBA(rgba);
            b.layer.cornerRadius = 14;
            b.layer.borderColor = [UIColor labelColor].CGColor;
            b.accessibilityLabel = names[i];
            b.translatesAutoresizingMaskIntoConstraints = NO;
            [b.widthAnchor constraintEqualToConstant:28].active = YES;
            [b.heightAnchor constraintEqualToConstant:28].active = YES;
            [b addTarget:self action:@selector(okb_tapped:) forControlEvents:UIControlEventTouchUpInside];
            [stack addArrangedSubview:b];
            [buttons addObject:b];
        }
        _buttons = buttons;
        [self.contentView addSubview:stack];
        UILayoutGuide *m = self.contentView.layoutMarginsGuide;
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:m.leadingAnchor],
            [stack.trailingAnchor constraintEqualToAnchor:m.trailingAnchor],
            [stack.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        ]];
    }
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    self.textLabel.text = nil;
    uint32_t current = OKBPrefLabelRGBA();
    NSArray *hexes = OKBPresetHexes();
    for (UIButton *b in _buttons) {
        uint32_t rgba = 0;
        OKBParseHexColor([hexes[(NSUInteger)b.tag] UTF8String], &rgba);
        BOOL selected = (rgba | 0xFFu) == current;
        b.layer.borderColor = [UIColor labelColor].CGColor;
        b.layer.borderWidth = selected ? 3 : 0;
    }
}

- (void)okb_tapped:(UIButton *)sender {
    NSArray *hexes = OKBPresetHexes();
    if ((NSUInteger)sender.tag >= hexes.count) return;
    id target = self.specifier.target;
    if ([target respondsToSelector:@selector(applyLabelColorHex:)])
        [(OKBRootListController *)target applyLabelColorHex:hexes[(NSUInteger)sender.tag]];
}

@end

#pragma mark - controller implementation

@implementation OKBRootListController {
    UIColor *_pendingColor;
}

- (PSSpecifier *)okb_switch:(NSString *)name key:(const char *)key fallback:(BOOL)fallback {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self
                                                       set:@selector(setPreferenceValue:specifier:)
                                                       get:@selector(readPreferenceValue:)
                                                    detail:nil cell:PSSwitchCell edit:nil];
    [s setProperty:@(key) forKey:@"key"];
    [s setProperty:@(key) forKey:@"id"];
    [s setProperty:@(fallback) forKey:@"default"];
    [s setProperty:@OKB_DOMAIN forKey:@"defaults"];
    return s;
}

- (PSSpecifier *)okb_group:(NSString *)name footer:(NSString *)footer {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:name];
    if (footer) [g setProperty:footer forKey:@"footerText"];
    return g;
}

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *s = [NSMutableArray array];

        [s addObject:[self okb_group:nil footer:@"Works on the dark keyboard: Dark Mode, or apps that use a dark keyboard."]];
        [s addObject:[self okb_switch:@"Enabled" key:OKB_KEY_ENABLED fallback:YES]];

        [s addObject:[self okb_group:@"Keys" footer:@"Black keys makes every key, key pop-up and the box behind a suggested word pure black. Color the characters draws letters, numbers and symbols in the color below, and Color prediction words does the same for the suggestions above the keys."]];
        [s addObject:[self okb_switch:@"Black keys" key:OKB_KEY_BLACK_KEYS fallback:YES]];
        [s addObject:[self okb_switch:@"Color the characters" key:OKB_KEY_COLOR_LABELS fallback:YES]];
        [s addObject:[self okb_switch:@"Color prediction words" key:OKB_KEY_COLOR_PREDICTIONS fallback:YES]];

        [s addObject:[self okb_group:@"Character color" footer:@"Tap Color to pick any color, or tap a preset. A keyboard that is already open updates when you go back to that app."]];
        PSSpecifier *color = [PSSpecifier preferenceSpecifierNamed:@"Color" target:self set:nil get:nil
                                                            detail:nil cell:PSButtonCell edit:nil];
        color.buttonAction = @selector(okb_pickLabelColor:);
        [color setProperty:[OKBColorCell class] forKey:@"cellClass"];
        [color setProperty:@"labelColor" forKey:@"id"];
        [s addObject:color];

        PSSpecifier *presets = [PSSpecifier preferenceSpecifierNamed:@"" target:self set:nil get:nil
                                                              detail:nil cell:PSStaticTextCell edit:nil];
        [presets setProperty:[OKBPresetsCell class] forKey:@"cellClass"];
        [presets setProperty:@"presets" forKey:@"id"];
        [presets setProperty:@56 forKey:@"height"];
        [s addObject:presets];

        [s addObject:[self okb_group:@"Glow" footer:@"Glowing letters puts a soft halo in the character color around letters, suggestions and dock icons. Glowing key edges draws a faint glowing rim around each key."]];
        [s addObject:[self okb_switch:@"Glowing letters" key:OKB_KEY_GLOW_LETTERS fallback:YES]];
        [s addObject:[self okb_switch:@"Glowing key edges" key:OKB_KEY_GLOW_EDGES fallback:YES]];

        [s addObject:[self okb_group:@"Extras" footer:@"Colors the globe, microphone and other dock icons under the keys (including buttons added by other tweaks, when their icon follows the tint)."]];
        [s addObject:[self okb_switch:@"Color globe & dock icons" key:OKB_KEY_TINT_DOCK fallback:YES]];

        [s addObject:[self okb_group:@"Try it" footer:nil]];
        PSSpecifier *test = [PSSpecifier preferenceSpecifierNamed:@"" target:self
                                                              set:@selector(okb_setTestText:specifier:)
                                                              get:@selector(okb_testText:)
                                                           detail:nil cell:PSEditTextCell edit:nil];
        [test setProperty:@"Tap here to try the keyboard" forKey:@"placeholder"];
        [test setProperty:@"tryIt" forKey:@"id"];
        [s addObject:test];

        [s addObject:[PSSpecifier emptyGroupSpecifier]];
        PSSpecifier *reset = [PSSpecifier preferenceSpecifierNamed:@"Reset to defaults" target:self set:nil get:nil
                                                            detail:nil cell:PSButtonCell edit:nil];
        reset.buttonAction = @selector(okb_resetDefaults:);
        [s addObject:reset];

        _specifiers = s;
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"OLED Keyboard";
}

#pragma mark preferences

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    id v = OKBPref([specifier propertyForKey:@"key"]);
    return v ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key) return;
    OKBSetPref(key, value);
    OKBPublish();
}

- (id)okb_testText:(PSSpecifier *)specifier { return @""; }
- (void)okb_setTestText:(id)value specifier:(PSSpecifier *)specifier {}

#pragma mark color

- (void)applyLabelColorHex:(NSString *)hex {
    uint32_t rgba;
    if (!OKBParseHexColor([hex UTF8String], &rgba)) return;
    OKBSetPref(@OKB_KEY_LABEL_COLOR, [NSString stringWithFormat:@"#%06X", (unsigned)(rgba >> 8)]);
    OKBPublish();
    [self reloadSpecifierID:@"labelColor" animated:NO];
    [self reloadSpecifierID:@"presets" animated:NO];
}

- (void)okb_pickLabelColor:(PSSpecifier *)specifier {
    UIColorPickerViewController *picker = [[UIColorPickerViewController alloc] init];
    picker.delegate = self;
    picker.supportsAlpha = NO;
    picker.selectedColor = OKBColorFromRGBA(OKBPrefLabelRGBA());
    picker.title = @"Character color";
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)okb_commitPendingColor {
    if (!_pendingColor) return;
    UIColor *c = _pendingColor;
    _pendingColor = nil;
    [self applyLabelColorHex:OKBHexFromColor(c)];
}

- (void)colorPickerViewController:(UIColorPickerViewController *)viewController didSelectColor:(UIColor *)color continuously:(BOOL)continuously {
    _pendingColor = color;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(okb_commitPendingColor) object:nil];
    if (continuously) {
        // dragging a slider: save once it settles
        [self performSelector:@selector(okb_commitPendingColor) withObject:nil afterDelay:0.4];
    } else {
        [self okb_commitPendingColor];
    }
}

- (void)colorPickerViewControllerDidFinish:(UIColorPickerViewController *)viewController {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(okb_commitPendingColor) object:nil];
    if (_pendingColor) [self okb_commitPendingColor];
}

#pragma mark reset

- (void)okb_resetDefaults:(PSSpecifier *)specifier {
    const char *keys[] = { OKB_KEY_ENABLED, OKB_KEY_BLACK_KEYS, OKB_KEY_COLOR_LABELS,
                           OKB_KEY_LABEL_COLOR, OKB_KEY_TINT_DOCK, OKB_KEY_COLOR_PREDICTIONS,
                           OKB_KEY_GLOW_LETTERS, OKB_KEY_GLOW_EDGES, NULL };
    for (int i = 0; keys[i]; i++)
        CFPreferencesSetAppValue((__bridge CFStringRef)@(keys[i]), NULL, OKB_CF_DOMAIN);
    CFPreferencesAppSynchronize(OKB_CF_DOMAIN);
    OKBPublish();
    [self reloadSpecifiers];
}

@end
