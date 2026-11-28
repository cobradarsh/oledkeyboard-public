"""lldb stand-in for the tweak's UIKBGetNamedColor hook (simulator CI only).

On a jailbroken phone the tweak patches UIKBGetNamedColor with MSHookFunction.
A simulator process can't patch UIKit's code, so instead we stop at the very first
instruction of UIKBGetNamedColor and:
  * log every distinct color name and who asked for it (proves whether UIKit's key
    renderer really goes through this function);
  * for our own "OKBC_RRGGBBAA" names, call the tweak's resolver
    (OKBSimResolveNamedColor) and return its CGColor straight away - exactly what
    the device hook does.

Loaded with:  command script import sim/lldb_okb.py
"""
import os
import lldb

_log = open(os.environ.get("OKB_LLDB_LOG", "/tmp/okb_lldb.log"), "a", buffering=1)
_names = {}     # NSString pointer -> python str
_colors = {}    # NSString pointer -> CGColorRef
_pairs = set()  # (name, caller) already logged
_counts = {}
_arm64 = True
_hits = [0]


def log(msg):
    _log.write(msg + "\n")


def __lldb_init_module(debugger, internal_dict):
    global _arm64
    debugger.HandleCommand("settings set target.skip-prologue false")
    target = debugger.GetSelectedTarget()
    _arm64 = "arm64" in (target.GetTriple() or "")
    bp = target.BreakpointCreateByName("UIKBGetNamedColor")
    bp.SetScriptCallbackFunction("lldb_okb.on_named_color")
    log("triple=%s arm64=%s locations=%d" % (target.GetTriple(), _arm64, bp.GetNumLocations()))
    for loc in bp:
        log("  location %s" % loc.GetAddress())
    # trace who builds keyboard image cache keys and who reads the cache
    for rx in _TRACE_RX:
        tbp = target.BreakpointCreateByRegex(rx)
        tbp.SetScriptCallbackFunction("lldb_okb.on_trace")
        log("trace %s -> %d locations" % (rx, tbp.GetNumLocations()))


_TRACE_RX = [
    r"^-\[UIKBKeyplaneView cacheKey",
    r"^-\[UIKBKeyView cacheKey",
    r"^-\[UIKBBackgroundView cacheKey",
    r"^-\[UIKBKeyplaneView (cacheIdentifierForKey|drawContentsOfRenderers|useDefaultKeyplaneCacheToken)",
    r"^-\[UIKeyboardCache ",
    r"^-\[UIKBCacheToken (string|isUsable)",
    r"^-\[TIImageCacheClient ",
]
_trace_seen = set()


def on_trace(frame, bp_loc, internal_dict):
    try:
        th = frame.GetThread()
        n = th.GetNumFrames()
        names = [frame.GetFunctionName() or "?"]
        for i in (1, 2, 3):
            names.append((th.GetFrameAtIndex(i).GetFunctionName() or "?") if n > i else "-")
        key = tuple(names)
        if key not in _trace_seen and len(_trace_seen) < 600:
            _trace_seen.add(key)
            log("TRACE " + " <- ".join(key))
    except Exception as e:
        log("trace error: %r" % (e,))
    return False


def _eval(frame, expr):
    opts = lldb.SBExpressionOptions()
    opts.SetIgnoreBreakpoints(True)
    opts.SetUnwindOnError(True)
    opts.SetTimeoutInMicroSeconds(8 * 1000 * 1000)
    opts.SetLanguage(lldb.eLanguageTypeObjC)
    return frame.EvaluateExpression(expr, opts)


def _name_for(frame, ptr):
    name = _names.get(ptr)
    if name is not None:
        return name
    v = _eval(frame, "(const char *)[(id)%d UTF8String]" % ptr)
    name = "<unreadable>"
    if v.GetError().Success() and v.GetValueAsUnsigned():
        err = lldb.SBError()
        s = frame.GetThread().GetProcess().ReadCStringFromMemory(v.GetValueAsUnsigned(), 256, err)
        if err.Success():
            name = s
    _names[ptr] = name
    return name


def _force_return(frame, value):
    """Return from the current function (stopped at its first instruction) with value."""
    if _arm64:
        lr = frame.FindRegister("lr").GetValueAsUnsigned()
        frame.FindRegister("x0").SetValueFromCString("0x%x" % value)
        frame.SetPC(lr)
    else:
        process = frame.GetThread().GetProcess()
        rsp = frame.FindRegister("rsp").GetValueAsUnsigned()
        err = lldb.SBError()
        ret = process.ReadPointerFromMemory(rsp, err)
        frame.FindRegister("rax").SetValueFromCString("0x%x" % value)
        frame.FindRegister("rsp").SetValueFromCString("0x%x" % (rsp + 8))
        frame.SetPC(ret)


def on_named_color(frame, bp_loc, internal_dict):
    try:
        _hits[0] += 1
        ptr = frame.FindRegister("x0" if _arm64 else "rdi").GetValueAsUnsigned()
        if not ptr:
            return False
        name = _name_for(frame, ptr)
        caller = frame.GetThread().GetFrameAtIndex(1).GetFunctionName() or "?"
        _counts[name] = _counts.get(name, 0) + 1
        if (name, caller) not in _pairs and len(_pairs) < 3000:
            _pairs.add((name, caller))
            log("name=%s caller=%s" % (name, caller))
        if name.startswith("OKBC_"):
            color = _colors.get(ptr)
            if color is None:
                v = _eval(frame, "(void *)OKBSimResolveNamedColor((CFStringRef)%d)" % ptr)
                color = v.GetValueAsUnsigned() if v.GetError().Success() else 0
                _colors[ptr] = color
                log("resolve %s -> 0x%x %s" % (name, color, "" if v.GetError().Success() else v.GetError()))
            if color:
                _force_return(frame, color)
        if _hits[0] % 500 == 0:
            log("hits=%d counts=%s" % (_hits[0], sorted(_counts.items(), key=lambda kv: -kv[1])[:12]))
    except Exception as e:  # never let a harness bug stop the app
        log("callback error: %r" % (e,))
    return False
