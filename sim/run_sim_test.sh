#!/bin/bash
# Simulator render test for OledKeyboard (CI only).
#   A  stock keyboard (tweak off)                         -> A_stock.png
#   B  tweak on, nobody resolves our color name           -> B_*.png  (self-test must fall back to white labels)
#   C  tweak on, lldb plays the UIKBGetNamedColor hook    -> C_*.png  (pink labels, then green after a live change)
# usage: run_sim_test.sh <preferred iOS version> <output dir>
set -u
WANT="${1:-17.0}"
OUT="$(pwd)/${2:-simout}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$OUT"
log() { echo "== $*"; }

sudo DevToolsSecurity -enable >/dev/null 2>&1 || true
sudo dscl . append /Groups/_developer GroupMembership "$(whoami)" >/dev/null 2>&1 || true
defaults write com.apple.iphonesimulator ConnectHardwareKeyboard -bool false || true

log "Xcode: $(xcodebuild -version | tr '\n' ' ')"
xcrun simctl list runtimes > "$OUT/runtimes.txt"
PICK="$(python3 "$ROOT/sim/pick_sim.py" "$WANT")" || { echo "no runtime"; exit 1; }
RUNTIME="${PICK%%|*}"
REST="${PICK#*|}"
DEVTYPE="${REST%%|*}"
LABEL="${REST#*|}"
log "using $LABEL ($RUNTIME / $DEVTYPE)"
echo "$LABEL" > "$OUT/simulator.txt"

# ---- build the probe app (tweak compiled in, OKB_SIMULATOR=1)
ARCH="$(uname -m)"
APP="$ROOT/build/OKBProbe.app"
rm -rf "$ROOT/build"
mkdir -p "$APP"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
xcrun -sdk iphonesimulator clang -target "$ARCH-apple-ios15.0-simulator" -isysroot "$SDK" \
    -fobjc-arc -fmodules -g -O0 -Wall -DOKB_SIMULATOR=1 \
    "$ROOT/sim/probe/main.m" "$ROOT/Tweak/OKBTweak.m" \
    -framework UIKit -framework CoreGraphics -framework QuartzCore \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$ROOT/sim/probe/probe.entitlements" \
    -o "$APP/OKBProbe" > "$OUT/probe_build.log" 2>&1
cat "$OUT/probe_build.log"
[ -x "$APP/OKBProbe" ] || { echo "probe build failed"; exit 1; }
cp "$ROOT/sim/probe/Info.plist" "$APP/Info.plist"
# simulator apps carry entitlements in __TEXT,__entitlements; the signature stays plain ad-hoc
codesign --force --sign - --timestamp=none "$APP"

# ---- simulator
UDID="$(xcrun simctl create OKBPhone "$DEVTYPE" "$RUNTIME")"
log "device $UDID"
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b > /dev/null 2>&1 || sleep 60
xcrun simctl ui "$UDID" appearance dark || true
for k in DidShowContinuousPathIntroduction DidShowGestureKeyboardIntroduction; do
    xcrun simctl spawn "$UDID" defaults write com.apple.keyboard.preferences "$k" -bool true || true
done
xcrun simctl install "$UDID" "$APP"
sleep 5

shot() {
    xcrun simctl io "$UDID" screenshot "$OUT/$1.png" > /dev/null 2>&1 && log "screenshot $1"
}
grab_log() {
    local data
    data="$(xcrun simctl get_app_container "$UDID" com.okb.probe data 2>/dev/null)"
    if [ -n "$data" ]; then cp "$data/tmp/okb_probe.log" "$OUT/$1_probe.log" 2>/dev/null; fi
    xcrun simctl terminate "$UDID" com.okb.probe > /dev/null 2>&1 || true
    sleep 2
}

# ---- A: stock
log "scenario A (stock)"
SIMCTL_CHILD_OKB_SIM_STOCK=1 SIMCTL_CHILD_OKB_SIM_TYPE=Thsi xcrun simctl launch --terminate-running-process "$UDID" com.okb.probe
sleep 30
shot A_stock
grab_log A

# ---- B: the tweak believes its hook is live, but nothing resolves the names
log "scenario B (self-test)"
SIMCTL_CHILD_OKB_SIM_ASSUME_NAME_HOOK=1 xcrun simctl launch --terminate-running-process "$UDID" com.okb.probe
sleep 5
shot B_t5
sleep 9
shot B_t14
grab_log B

# ---- C: lldb resolves our names the way the device hook would
log "scenario C (lldb hook)"
export SIMCTL_CHILD_OKB_SIM_ASSUME_NAME_HOOK=1
export SIMCTL_CHILD_OKB_SIM_COLOR1="FF2D55"
export SIMCTL_CHILD_OKB_SIM_COLOR2="30D158"
export SIMCTL_CHILD_OKB_SIM_CHANGE_AFTER=45
export SIMCTL_CHILD_OKB_SIM_TYPE=Thsi
OUTPUT="$(xcrun simctl launch --wait-for-debugger --terminate-running-process "$UDID" com.okb.probe)"
unset SIMCTL_CHILD_OKB_SIM_ASSUME_NAME_HOOK SIMCTL_CHILD_OKB_SIM_COLOR1 SIMCTL_CHILD_OKB_SIM_COLOR2 SIMCTL_CHILD_OKB_SIM_CHANGE_AFTER SIMCTL_CHILD_OKB_SIM_TYPE
echo "$OUTPUT"
PID="${OUTPUT##*: }"
{
    echo "process attach --pid $PID"
    echo "command script import $ROOT/sim/lldb_okb.py"
    echo "process continue"
} > "$OUT/lldb_cmds.txt"
(sleep 200) | OKB_LLDB_LOG="$OUT/C_lldb.log" lldb -s "$OUT/lldb_cmds.txt" > "$OUT/C_lldb_stdout.log" 2>&1 &
LLDB_PID=$!
sleep 40
shot C_color1
sleep 55
shot C_color2
sleep 20
shot C_color2_late
grab_log C
kill "$LLDB_PID" > /dev/null 2>&1 || true

# ---- logs
xcrun simctl spawn "$UDID" log show --last 20m --style compact --predicate 'process == "OKBProbe"' > "$OUT/syslog.txt" 2>&1 || true
cp ~/Library/Logs/DiagnosticReports/OKBProbe* "$OUT/" 2>/dev/null || true
xcrun simctl shutdown "$UDID" || true
ls -la "$OUT"
