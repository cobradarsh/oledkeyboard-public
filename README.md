# OledKeyboard 0.1.6 (custom build)

OLED-black iOS keyboard with colored characters, for RootHide (iOS 15–16, ElleKit).
Rewrite of dvntm's OledKeyboard 0.0.3: same background behaviour, plus black key caps,
colored labels, and a Settings pane.

## What it does

| Part | How |
|---|---|
| Black keyboard background, prediction bar, dock, emoji search / AutoFill bars | Same five hooks as 0.0.3 (`UIKeyboard`, `UIPredictionViewController`, `UIKeyboardDockView`, `UIInputView`, `UIKBVisualEffectView`) |
| Black key caps and key pop-ups | `-[UIKBRenderFactory traitsForKey:onKeyplane:]` → background gradient `UIKBColorBlack`, render effects (shadows/edges) removed |
| Colored characters | Text color in the key traits is set to a custom name `OKBC_RRGGBBAA`; a `UIKBGetNamedColor` hook turns it into the color picked in Settings |
| Long-press accent menu | Selected entry is filled with the label color, black text |
| Prediction bar words | `TUIPredictionViewCell` (TextInputUI): `setTextColor:`, `_updateColorsForRenderConfig:highlighted:`, `layoutSubviews`, text-attribute methods |
| Box behind the suggested / autocorrect word | `TUIPredictionViewCell` highlight colors and background view, `+cellHighlightColorForDarkStyle:`, `-[TUIPredictionView setHighlightColor:]` → black |
| Glowing letters (on by default) | `-[UIKBRenderer renderKeyContents:withTraits:]` drawn with a soft `CGContextSetShadowWithColor` halo in the label color; prediction words and dock icons get a matching layer shadow |
| Glowing key edges (on by default) | after `-[UIKBRenderer renderBackgroundTraits:(allowCaching:)]`, the key outline (`addPathForTraits:displayRect:`) is stroked faintly with a glowing shadow |
| Globe / dock icons (on by default) | `+[UIKeyboardDockItem _darkStyleGlyphColor]`, plus `tintColor` on every button / image view in `UIKeyboardDockView` |

Only the dark keyboard is changed (Dark Mode, or apps that ask for a dark keyboard).
Lock-screen passcode keyboards are never touched.

### Safety nets
- If the color-name hook can't be installed, labels fall back to UIKit's own white.
- Self-test: if key traits carrying our color name get drawn but UIKit never asks the
  hook to resolve one, the tweak switches to white labels and redraws.
- Keyboard image cache: UIKit keeps rendered keyboard images in a cache that outlives
  the app, and some apps (TrollStore installs) read it even when `+[UIKeyboardCache enabled]`
  says no. So themed keyplanes and keys get their own cache keys (every value of
  `cacheKeysForRenderFlags:` and `cacheKey` on `UIKBKeyplaneView`, `UIKBKeyView` and `UIKBBackgroundView` gets an `_okb…` suffix
  that includes the color). A stock gray image can never be reused for a themed keyboard,
  and each app purges its keyboard cache at launch and on every settings change. Turning the tweak off, or
  removing it, gives the stock keyboard back.

## Settings → OLED Keyboard
- **Enabled**
- **Black keys**, **Color the characters**, **Color prediction words**
- **Color**: opens the iOS color picker. Presets: red, orange, yellow, green, cyan, blue, purple, pink, white
- **Glowing letters**, **Glowing key edges**
- **Color globe & dock icons**
- **Try it**: a text field to see the keyboard without leaving Settings
- **Reset to defaults**

Settings reach sandboxed App Store apps through notify state (`com.dvntm.oledkeyboard/state`),
because RootHide keeps app sandboxes closed to the preference file. See `Shared/OKBShared.h`.

## Build
GitHub Actions (`.github/workflows/build.yml`), macOS + Xcode clang + RootHide Theos +
iPhoneOS16.5 SDK. Xcode's clang is required: the arm64e slice must use the versioned
ptrauth ABI (`cpusubtype 0x80000002`), and `tools/verify_arm64e.py` fails the build otherwise.

The `simtest` job compiles the tweak into a small simulator app (`sim/probe`), shows a dark
keyboard and screenshots it: stock, self-test fallback, and colored with a live color change.
In the simulator, lldb (`sim/lldb_okb.py`) stands in for the `UIKBGetNamedColor` hook,
since a simulator process can't patch UIKit's code.

Local build on a Mac with RootHide Theos:
```
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide
```
