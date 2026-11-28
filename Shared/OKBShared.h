// OKBShared.h - settings shared by the tweak (every UIKit app) and the Settings pane.
//
// Why there are two channels:
//   App Store apps (WhatsApp, Instagram...) run sandboxed. RootHide keeps the sandbox
//   intact, so a tweak inside them is often refused both the cfprefsd query for our
//   domain and a direct read of the plist. The keyboard lives inside those apps, so the
//   label color has to reach them some other way.
//
//   1. The normal preference domain (com.dvntm.oledkeyboard) is the source of truth.
//      Settings writes it; SpringBoard and other unsandboxed processes read it.
//   2. A notifyd "state" value (64 bits) mirrors it. Any process, sandboxed or not, can
//      read notify state. Settings publishes it on every change, and the tweak inside
//      SpringBoard re-publishes it at every respring/boot (notify state does not survive
//      a reboot).

#pragma once

#include <stdint.h>
#include <stdbool.h>
#include <notify.h>

#ifndef NOTIFY_TOKEN_INVALID
#define NOTIFY_TOKEN_INVALID -1
#endif

#define OKB_DOMAIN           "com.dvntm.oledkeyboard"
#define OKB_NOTIFY_CHANGED   "com.dvntm.oledkeyboard/changed"
#define OKB_NOTIFY_STATE     "com.dvntm.oledkeyboard/state"

// preference keys
#define OKB_KEY_ENABLED      "enabled"       // master switch
#define OKB_KEY_BLACK_KEYS   "blackKeys"     // pure black key caps
#define OKB_KEY_COLOR_LABELS "colorLabels"   // color the characters
#define OKB_KEY_LABEL_COLOR  "labelColor"    // "#RRGGBB"
#define OKB_KEY_TINT_DOCK    "tintDock"      // color the globe / dock icons under the keys
#define OKB_KEY_COLOR_PREDICTIONS "colorPredictions" // color the words in the prediction bar
#define OKB_KEY_GLOW_LETTERS "glowLetters"   // soft halo around characters, suggestions, dock icons
#define OKB_KEY_GLOW_EDGES   "glowEdges"     // faint glowing rim around each key

#define OKB_DEFAULT_LABEL_COLOR      "#64D2FF"
#define OKB_DEFAULT_LABEL_RGBA       0x64D2FFFFu

typedef struct {
    bool     enabled;
    bool     blackKeys;
    bool     colorLabels;
    bool     tintDock;
    bool     colorPredictions;
    bool     glowLetters;
    bool     glowEdges;
    uint32_t labelRGBA;      // 0xRRGGBBAA
} OKBSettings;

static inline OKBSettings OKBDefaultSettings(void) {
    OKBSettings s;
    s.enabled = true;
    s.blackKeys = true;
    s.colorLabels = true;
    s.tintDock = true;
    s.colorPredictions = true;
    s.glowLetters = true;
    s.glowEdges = true;
    s.labelRGBA = OKB_DEFAULT_LABEL_RGBA;
    return s;
}

// notify state layout (uint64):
//   bit 63      : valid marker (0 means "never published")
//   bits 16..47 : label color 0xRRGGBBAA
//   bit 0..3    : enabled, blackKeys, colorLabels, tintDock
//   bit 4       : prediction words NOT colored (inverted so state from 0.1.0 means "on")
//   bit 5, 6    : NO letter glow, NO key-edge glow (inverted the same way)
#define OKB_STATE_VALID (1ULL << 63)

static inline uint64_t OKBPackSettings(OKBSettings s) {
    uint64_t v = OKB_STATE_VALID;
    v |= ((uint64_t)s.labelRGBA) << 16;
    if (s.enabled)     v |= 1ULL << 0;
    if (s.blackKeys)   v |= 1ULL << 1;
    if (s.colorLabels) v |= 1ULL << 2;
    if (s.tintDock)    v |= 1ULL << 3;
    if (!s.colorPredictions) v |= 1ULL << 4;
    if (!s.glowLetters) v |= 1ULL << 5;
    if (!s.glowEdges)   v |= 1ULL << 6;
    return v;
}

static inline bool OKBUnpackSettings(uint64_t v, OKBSettings *out) {
    if (!(v & OKB_STATE_VALID) || !out) return false;
    out->labelRGBA   = (uint32_t)((v >> 16) & 0xFFFFFFFFULL);
    out->enabled     = (v >> 0) & 1;
    out->blackKeys   = (v >> 1) & 1;
    out->colorLabels = (v >> 2) & 1;
    out->tintDock    = (v >> 3) & 1;
    out->colorPredictions = !((v >> 4) & 1);
    out->glowLetters = !((v >> 5) & 1);
    out->glowEdges   = !((v >> 6) & 1);
    return true;
}

static inline bool OKBSettingsEqual(OKBSettings a, OKBSettings b) {
    return a.enabled == b.enabled && a.blackKeys == b.blackKeys &&
           a.colorLabels == b.colorLabels && a.tintDock == b.tintDock &&
           a.colorPredictions == b.colorPredictions &&
           a.glowLetters == b.glowLetters && a.glowEdges == b.glowEdges &&
           a.labelRGBA == b.labelRGBA;
}

// "#RRGGBB", "RRGGBB", "#RRGGBBAA" -> 0xRRGGBBAA. Returns false on junk.
static inline bool OKBParseHexColor(const char *str, uint32_t *rgba) {
    if (!str || !rgba) return false;
    if (*str == '#') str++;
    uint32_t v = 0; int n = 0;
    for (; str[n]; n++) {
        char c = str[n]; int d;
        if (c >= '0' && c <= '9') d = c - '0';
        else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
        else return false;
        if (n >= 8) return false;
        v = (v << 4) | (uint32_t)d;
    }
    if (n == 6) { *rgba = (v << 8) | 0xFFu; return true; }
    if (n == 8) { *rgba = v; return true; }
    return false;
}
