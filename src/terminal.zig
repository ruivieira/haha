const std = @import("std");
const builtin = @import("builtin");
const test_support = @import("test_support.zig");

// ============================================================================
// Public constants / event types
// ============================================================================

pub const ColorDepth = enum { None, Ansi16, Ansi256, Truecolor };
pub const Mux = enum { None, Zellij, Tmux, Screen };

pub const Caps = struct {
    color_depth: ColorDepth = .Ansi16,
    mux: Mux = .None,
    /// Whether the Kitty keyboard protocol may be pushed (disabled for VS Code).
    kitty_keyboard: bool = true,
    /// OSC 8 hyperlinks are believed to work.
    osc8: bool = false,
    /// Erase fills with the pen background.
    bce: bool = true,
    /// Running under SSH/mosh (local terminal identity ignored).
    remote: bool = false,
};

pub fn capsFromEnv(env: test_support.Env) Caps {
    const term = env.get("TERM") orelse "";
    const colorterm = env.get("COLORTERM") orelse "";
    const no_color = envNonEmpty(env, "NO_COLOR");
    const has_tmux = envNonEmpty(env, "TMUX");
    const has_sty = envNonEmpty(env, "STY");
    const has_zellij = envNonEmpty(env, "ZELLIJ") or envNonEmpty(env, "ZELLIJ_SESSION_NAME") or envNonEmpty(env, "ZELLIJ_PANE_ID");
    const remote = envNonEmpty(env, "SSH_CONNECTION") or envNonEmpty(env, "SSH_CLIENT") or envNonEmpty(env, "SSH_TTY") or envNonEmpty(env, "MOSH_CONNECTION");
    const term_program = if (remote) "" else (env.get("TERM_PROGRAM") orelse "");
    const has_wt = envNonEmpty(env, "WT_SESSION");

    const prog_kind_screen = containsIgnoreCase(term_program, "screen") or eqlIgnoreCase(term_program, "gnu screen");
    const in_screen = has_sty or (!has_tmux and !has_zellij and !startsWith(term, "tmux") and
        (startsWith(term, "screen") or (!remote and prog_kind_screen)));

    const force_tc = isTrueFlag(env.get("OPENTUI_FORCE_TRUECOLOR")) or isTrueFlag(env.get("BLOOD_TERM_TRUECOLOR"));

    const depth: ColorDepth = if (no_color or eql(term, "dumb"))
        .None
    else if (force_tc)
        .Truecolor
    else if (in_screen)
        .Ansi256
    else if (eqlIgnoreCase(colorterm, "truecolor") or eqlIgnoreCase(colorterm, "24bit") or
        endsWith(term, "-direct") or (!remote and has_wt))
        .Truecolor
    else if (contains(term, "256color"))
        .Ansi256
    else
        .Ansi16;

    var mux: Mux = .None;
    if (!remote and has_tmux) {
        mux = .Tmux;
    } else if (!remote and has_zellij) {
        mux = .Zellij;
    } else if (in_screen) {
        mux = .Screen;
    } else if (!remote and (startsWith(term, "tmux") or eqlIgnoreCase(term_program, "tmux") or containsIgnoreCase(term_program, "tmux"))) {
        mux = .Tmux;
    } else if (!remote and (eqlIgnoreCase(term_program, "zellij") or containsIgnoreCase(term_program, "zellij"))) {
        mux = .Zellij;
    }

    const kitty_keyboard = !(eqlIgnoreCase(term_program, "vscode") or containsIgnoreCase(term, "vscode"));

    return .{
        .color_depth = depth,
        .mux = mux,
        .kitty_keyboard = kitty_keyboard,
        .osc8 = depth == .Truecolor or depth == .Ansi256,
        .bce = !in_screen,
        .remote = remote,
    };
}

// ---- key codes (Blood / Kitty private-use block values) --------------------

pub const KEY_TAB: u32 = 9;
pub const KEY_ENTER: u32 = 13;
pub const KEY_ESCAPE: u32 = 27;
pub const KEY_BACKSPACE: u32 = 127;
/// Shift+Tab is Tab with `MOD_SHIFT`; the alias keeps callers/tests readable.
pub const KEY_SHIFT_TAB: u32 = KEY_TAB;
pub const KEY_INSERT: u32 = 57348;
pub const KEY_DELETE: u32 = 57349;
pub const KEY_LEFT: u32 = 57350;
pub const KEY_RIGHT: u32 = 57351;
pub const KEY_UP: u32 = 57352;
pub const KEY_DOWN: u32 = 57353;
pub const KEY_PAGE_UP: u32 = 57354;
pub const KEY_PAGE_DOWN: u32 = 57355;
pub const KEY_HOME: u32 = 57356;
pub const KEY_END: u32 = 57357;
pub const KEY_MENU: u32 = 57363;
pub const KEY_F1: u32 = 57364;
pub const KEY_KP_BEGIN: u32 = 57427;

pub const MOD_SHIFT: u8 = 1;
pub const MOD_ALT: u8 = 2;
pub const MOD_CTRL: u8 = 4;
pub const MOD_SUPER: u8 = 8;
pub const MOD_HYPER: u8 = 16;
pub const MOD_META: u8 = 32;
pub const MOD_CAPS_LOCK: u8 = 64;
pub const MOD_NUM_LOCK: u8 = 128;

/// Key event kind. Note: these differ from Blood's raw 1/2/3 values.
pub const KEY_PRESS: u8 = 0;
pub const KEY_RELEASE: u8 = 1;
pub const KEY_REPEAT: u8 = 2;

/// Mouse event kind. Wheel codes differ from Blood's raw values.
pub const MOUSE_PRESS: u8 = 0;
pub const MOUSE_RELEASE: u8 = 1;
pub const MOUSE_SCROLL_UP: u8 = 2;
pub const MOUSE_SCROLL_DOWN: u8 = 3;
pub const MOUSE_DRAG: u8 = 4;
pub const MOUSE_MOVE: u8 = 5;
pub const MOUSE_SCROLL_LEFT: u8 = 6;
pub const MOUSE_SCROLL_RIGHT: u8 = 7;
pub const MOUSE_LEAVE: u8 = 8;

pub const Span = struct { off: u32, len: u32 };

pub const Event = union(enum) {
    Key: struct { code: u32, mods: u8, kind: u8 },
    Mouse: struct { kind: u8, button: u8, col: u32, row: u32, mods: u8 },
    Paste: struct { span: Span },
    Resize: struct { cols: u16, rows: u16, pixels_x: u32 = 0, pixels_y: u32 = 0 },
};

fn keyEvent(code: u32, mods: u8, kind: u8) Event {
    return .{ .Key = .{ .code = code, .mods = mods, .kind = kind } };
}

// ============================================================================
// sanitize / decodePaste
// ============================================================================

fn isHazardScalar(cp: u32) bool {
    if (cp <= 0x9f) return true;
    if (cp == 0x061c) return true;
    if (cp >= 0x200e and cp <= 0x200f) return true;
    if (cp >= 0x2028 and cp <= 0x202e) return true;
    if (cp >= 0x2066 and cp <= 0x2069) return true;
    return false;
}

/// Strip terminal hazards from untrusted text: complete CSI / OSC / DCS / SOS /
/// PM / APC and two-byte ESC sequences, lone ESC, C0 controls other than LF/TAB,
/// DEL, C1 controls, line/paragraph separators and BiDi controls. LF and TAB are
/// preserved. Invalid UTF-8 bytes become U+FFFD.
pub fn sanitize(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, text.len);

    var i: usize = 0;
    while (i < text.len) {
        const b = text[i];
        if (b == 0x1b) {
            i = skipEscapeSeq(text, i);
            continue;
        }
        if (b < 0x20) {
            if (b == '\n' or b == '\t') try out.append(allocator, b);
            // CR, BEL and every other C0 control are dropped.
            i += 1;
            continue;
        }
        if (b == 0x7f) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            try out.append(allocator, b);
            i += 1;
            continue;
        }
        switch (decodeUtf8(text, i)) {
            .ok => |ok| {
                if (ok.cp >= 0x80 and ok.cp <= 0x9f) {
                    // C1 control: may introduce a sequence.
                    i = skipC1Seq(text, i, ok.cp, ok.len);
                    continue;
                }
                if (isHazardScalar(ok.cp)) {
                    i += ok.len;
                    continue;
                }
                try out.appendSlice(allocator, text[i .. i + ok.len]);
                i += ok.len;
            },
            .invalid, .incomplete => {
                try out.appendSlice(allocator, "\xef\xbf\xbd");
                i += 1;
            },
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// Sanitize the pasted bytes referenced by `span` inside `rx`.
pub fn decodePaste(allocator: std.mem.Allocator, rx: []const u8, span: Span) ![]u8 {
    const off: usize = @min(@as(usize, span.off), rx.len);
    const available = rx.len - off;
    const len: usize = @min(@as(usize, span.len), available);
    return sanitize(allocator, rx[off .. off + len]);
}

fn skipEscapeSeq(s: []const u8, esc: usize) usize {
    if (esc + 1 >= s.len) return s.len;
    const b = s[esc + 1];
    if (b == '[') {
        var i = esc + 2;
        while (i < s.len) {
            const c = s[i];
            if (c == 0x1b) return i; // start of next sequence
            if (c == 0x18 or c == 0x1a) return i + 1; // CAN / SUB cancel
            if (c >= 0x40 and c <= 0x7e) return i + 1; // final byte
            i += 1;
        }
        return s.len;
    }
    if (b == ']' or b == 'P' or b == 'X' or b == '^' or b == '_') {
        // OSC / DCS / SOS / PM / APC string: until ST (ESC \ or C1 ST), BEL
        // (OSC only), or end.
        const is_osc = b == ']';
        var i = esc + 2;
        while (i < s.len) {
            const c = s[i];
            if (is_osc and c == 0x07) return i + 1;
            if (c == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
            if (c == 0xc2 and i + 1 < s.len and s[i + 1] == 0x9c) return i + 2;
            i += 1;
        }
        return s.len;
    }
    // Two-byte ESC sequence, possibly with intermediates (ESC ( B, ESC ) 0 ...).
    var i = esc + 1;
    while (i < s.len and s[i] >= 0x20 and s[i] <= 0x2f) i += 1;
    if (i < s.len and s[i] >= 0x30 and s[i] <= 0x7e) i += 1;
    return i;
}

fn skipC1Seq(s: []const u8, at: usize, cp: u32, n: usize) usize {
    if (cp == 0x9b) {
        // C1 CSI
        var i = at + n;
        while (i < s.len) {
            const c = s[i];
            if (c == 0x1b) return i;
            if (c >= 0x40 and c <= 0x7e) return i + 1;
            i += 1;
        }
        return s.len;
    }
    if (cp == 0x90 or cp == 0x98 or cp == 0x9d or cp == 0x9e or cp == 0x9f) {
        const is_osc = cp == 0x9d;
        var i = at + n;
        while (i < s.len) {
            const c = s[i];
            if (is_osc and c == 0x07) return i + 1;
            if (c == 0x1b and i + 1 < s.len and s[i + 1] == '\\') return i + 2;
            if (c == 0xc2 and i + 1 < s.len and s[i + 1] == 0x9c) return i + 2;
            i += 1;
        }
        return s.len;
    }
    return at + n;
}

// ============================================================================
// UTF-8 helper
// ============================================================================

const Utf8Result = union(enum) {
    ok: struct { cp: u32, len: usize },
    invalid,
    incomplete,
};

fn decodeUtf8(s: []const u8, at: usize) Utf8Result {
    const b = s[at];
    if (b < 0x80) return .{ .ok = .{ .cp = b, .len = 1 } };
    if (b < 0xc2 or b > 0xf4) return .invalid;
    const n: usize = if (b < 0xe0) 2 else if (b < 0xf0) 3 else 4;
    if (at + n > s.len) {
        // Validate the bytes we do have so malformed prefixes do not stall.
        if (at + 1 < s.len) {
            const lo: u8 = if (b == 0xe0) 0xa0 else if (b == 0xf0) 0x90 else 0x80;
            const hi: u8 = if (b == 0xed) 0x9f else if (b == 0xf4) 0x8f else 0xbf;
            const b1 = s[at + 1];
            if (b1 < lo or b1 > hi) return .invalid;
        }
        return .incomplete;
    }
    const cp = std.unicode.utf8Decode(s[at .. at + n]) catch return .invalid;
    return .{ .ok = .{ .cp = cp, .len = n } };
}

// ============================================================================
// Input decoder
// ============================================================================

const Csi = struct {
    marker: u8 = 0,
    params: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    sub1: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    sub2: [8]u32 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
    nparams: usize = 0,
    has_semi: bool = false,
    inter: u8 = 0,
    fin: u8 = 0,
    end: usize = 0,
};

const CsiParse = union(enum) {
    ok: Csi,
    incomplete,
    malformed: usize, // bytes to consume, starting at ESC
};

fn storeParam(csi: *Csi, p_idx: usize, sub_idx: usize, cur: u32) void {
    if (p_idx >= 8) return;
    if (sub_idx == 0) {
        csi.params[p_idx] = cur;
    } else if (sub_idx == 1) {
        csi.sub1[p_idx] = cur;
    } else if (sub_idx == 2) {
        csi.sub2[p_idx] = cur;
    }
}

fn parseCsi(s: []const u8, esc: usize) CsiParse {
    var i = esc + 2;
    if (i >= s.len) return .incomplete;
    var csi: Csi = .{};
    if (s[i] >= 0x3c and s[i] <= 0x3f) {
        csi.marker = s[i];
        i += 1;
    }
    var p_idx: usize = 0;
    var sub_idx: usize = 0;
    var cur: u32 = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= '0' and c <= '9') {
            const d: u32 = c - '0';
            if (cur > 100_000_000) cur = 1_000_000_000 else cur = cur * 10 + d;
            i += 1;
            continue;
        }
        if (c == ';') {
            storeParam(&csi, p_idx, sub_idx, cur);
            csi.has_semi = true;
            if (p_idx < 7) p_idx += 1;
            sub_idx = 0;
            cur = 0;
            i += 1;
            continue;
        }
        if (c == ':') {
            storeParam(&csi, p_idx, sub_idx, cur);
            if (sub_idx < 3) sub_idx += 1;
            cur = 0;
            i += 1;
            continue;
        }
        if (c >= 0x20 and c <= 0x2f) {
            csi.inter = if (csi.inter == 0) c else 0xff;
            i += 1;
            continue;
        }
        if (c >= 0x40 and c <= 0x7e) {
            storeParam(&csi, p_idx, sub_idx, cur);
            csi.nparams = p_idx + 1;
            csi.fin = c;
            csi.end = i + 1;
            return .{ .ok = csi };
        }
        // Malformed byte: consume everything scanned so far (including ESC [),
        // leaving the offending byte for the next parse step.
        const n = if (i > esc + 2) i - esc else 2;
        return .{ .malformed = n };
    }
    return .incomplete;
}

fn modsFromParam(p: u32) u8 {
    if (p > 1 and p <= 256) return @intCast((p - 1) & 0x3f);
    return 0;
}

fn kindFromSub(sub: u32) u8 {
    return switch (sub) {
        2 => KEY_REPEAT,
        3 => KEY_RELEASE,
        else => KEY_PRESS,
    };
}

fn tildeKey(n: u32) u32 {
    return switch (n) {
        1, 7 => KEY_HOME,
        2 => KEY_INSERT,
        3 => KEY_DELETE,
        4, 8 => KEY_END,
        5 => KEY_PAGE_UP,
        6 => KEY_PAGE_DOWN,
        11...15 => KEY_F1 + (n - 11),
        17...21 => KEY_F1 + (n - 12),
        23...26 => KEY_F1 + (n - 13),
        28 => KEY_F1 + 14,
        29 => KEY_F1 + 15,
        31...34 => KEY_F1 + (n - 15),
        57427 => KEY_KP_BEGIN,
        else => 0,
    };
}

fn letterKey(f: u8) u32 {
    return switch (f) {
        'A' => KEY_UP,
        'B' => KEY_DOWN,
        'C' => KEY_RIGHT,
        'D' => KEY_LEFT,
        'E' => KEY_KP_BEGIN,
        'H' => KEY_HOME,
        'F' => KEY_END,
        'P'...'S' => KEY_F1 + (f - 'P'),
        'M' => KEY_ENTER,
        else => 0,
    };
}

fn kittyKeypad(k: u32) u32 {
    if (k == 57414) return KEY_ENTER;
    if (k >= 57417 and k <= 57424) return k - 67;
    if (k == 57425 or k == 57426) return k - 77;
    return k;
}

fn isScalar(v: u32) bool {
    return v <= 0x10ffff and !(v >= 0xd800 and v <= 0xdfff);
}

fn isTextScalar(v: u32) bool {
    return v >= 32 and v != 127 and (v < 0x80 or v >= 0xa0) and isScalar(v);
}

fn lowestHeld(held: u8) u8 {
    if ((held & 1) != 0) return 0;
    if ((held & 2) != 0) return 1;
    if ((held & 4) != 0) return 2;
    return 3;
}

fn decodeMouse(cb: u32, col1: u32, row1: u32, release: bool, dec: *Decoder) ?Event {
    const low: u32 = cb & 3;
    const mods: u8 = (if ((cb & 4) != 0) MOD_SHIFT else 0) |
        (if ((cb & 8) != 0) MOD_ALT else 0) |
        (if ((cb & 16) != 0) MOD_CTRL else 0);
    const extra: bool = (cb & 128) != 0;
    const wheel: bool = !extra and (cb & 64) != 0;
    var button: u8 = @intCast(if (extra) low + 4 else low);
    var kind: u8 = MOUSE_PRESS;

    if ((cb & 256) != 0) {
        kind = MOUSE_LEAVE;
        button = 3;
    } else if ((cb & 32) != 0) {
        // Motion (checked before wheel: URxvt keeps the wheel bit during motion).
        if (wheel) {
            const held = lowestHeld(dec.held_buttons);
            if (held < 3) {
                kind = MOUSE_DRAG;
                button = held;
            } else {
                kind = MOUSE_MOVE;
                button = 3;
            }
        } else if (!extra and low == 3) {
            kind = MOUSE_MOVE;
            button = 3;
        } else {
            kind = MOUSE_DRAG;
        }
    } else if (wheel) {
        if (release) return null;
        kind = switch (low) {
            0 => MOUSE_SCROLL_UP,
            1 => MOUSE_SCROLL_DOWN,
            2 => MOUSE_SCROLL_LEFT,
            else => MOUSE_SCROLL_RIGHT,
        };
        button = @intCast(low);
    } else if (!extra and low == 3) {
        // X10/ConEmu encode release with button 3; resolve to the held button.
        const held = lowestHeld(dec.held_buttons);
        if (release and held < 3) {
            kind = MOUSE_RELEASE;
            button = held;
        } else return null;
    } else if (release) {
        kind = MOUSE_RELEASE;
        if (!extra and low < 3) {
            dec.held_buttons &= ~(@as(u8, 1) << @intCast(low));
        }
    } else {
        kind = MOUSE_PRESS;
        if (!extra and low < 3) {
            dec.held_buttons |= (@as(u8, 1) << @intCast(low));
        }
    }

    const col: u32 = if (col1 > 0) col1 - 1 else 0;
    const row: u32 = if (row1 > 0) row1 - 1 else 0;
    return .{ .Mouse = .{ .kind = kind, .button = button, .col = col, .row = row, .mods = mods } };
}

fn decodeCsiEvent(c: Csi, dec: *Decoder) ?Event {
    if (c.marker == '<' and c.inter == 0 and (c.fin == 'M' or c.fin == 'm')) {
        return decodeMouse(c.params[0], c.params[1], c.params[2], c.fin == 'm', dec);
    }
    if (c.marker != 0) return null;

    if (c.inter == 0) {
        const fin = c.fin;
        if (fin == 'u') {
            // Kitty keyboard protocol: CSI key:shifted:base ; mods:kind ; text u
            const key = c.params[0];
            const mods = modsFromParam(c.params[1]);
            const kind = kindFromSub(c.sub1[1]);
            const shifted = c.sub1[0];
            const text = c.params[2];
            var code: u32 = 0;
            if (text != 0 and isTextScalar(text)) {
                code = text;
            } else if ((mods & MOD_SHIFT) != 0 and shifted != 0 and isTextScalar(shifted)) {
                code = shifted;
            } else if (key != 0) {
                code = kittyKeypad(key);
            } else return null;
            if (!isScalar(code)) return null;
            return keyEvent(code, mods, kind);
        }
        if (fin == '~') {
            if (c.params[0] == 27 and c.params[2] != 0) {
                // xterm modifyOtherKeys: CSI 27 ; mods ; code ~
                const mods = modsFromParam(c.params[1]);
                const raw = c.params[2];
                const code: u32 = switch (raw) {
                    27 => KEY_ESCAPE,
                    13, 10 => KEY_ENTER,
                    9 => KEY_TAB,
                    8, 127 => KEY_BACKSPACE,
                    else => if (isTextScalar(raw)) raw else return null,
                };
                return keyEvent(code, mods, KEY_PRESS);
            }
            const k = tildeKey(c.params[0]);
            if (k == 0) return null;
            const mods = modsFromParam(c.params[1]);
            const kind = kindFromSub(c.sub1[1]);
            return keyEvent(k, mods, kind);
        }
        if (fin == 'Z') {
            const lmods = if (c.has_semi) modsFromParam(c.params[1]) else modsFromParam(c.params[0]);
            return keyEvent(KEY_TAB, MOD_SHIFT | lmods, KEY_PRESS);
        }
        if (fin == 'I' or fin == 'O') return null; // focus reports
        if (fin == 't') {
            if (c.params[0] == 48 and c.nparams >= 5) {
                const rows: u32 = c.params[1];
                const cols: u32 = c.params[2];
                const height: u32 = c.params[3];
                const width: u32 = c.params[4];
                return .{ .Resize = .{
                    .cols = @intCast(@min(cols, 0xffff)),
                    .rows = @intCast(@min(rows, 0xffff)),
                    .pixels_x = width,
                    .pixels_y = height,
                } };
            }
            return null;
        }
        if (fin == 'R') {
            // F3 vs cursor position report: only plausible F3 modifier shapes.
            const plausible = (!c.has_semi and c.params[0] <= 256) or
                (c.has_semi and c.params[0] == 1 and c.params[1] >= 2 and c.params[1] <= 256);
            if (!plausible) return null;
            const k = KEY_F1 + 2;
            const mods = if (c.has_semi) modsFromParam(c.params[1]) else modsFromParam(c.params[0]);
            return keyEvent(k, mods, kindFromSub(c.sub1[1]));
        }
        if (fin >= 'a' and fin <= 'e') {
            const mfield = if (c.has_semi) c.params[1] else c.params[0];
            const k = letterKey(fin - 32);
            if (k == 0) return null;
            return keyEvent(k, modsFromParam(mfield) | MOD_SHIFT, kindFromSub(c.sub1[1]));
        }
        const k = letterKey(fin);
        if (k == 0 or k == KEY_ENTER) return null;
        const mods = if (c.has_semi) modsFromParam(c.params[1]) else modsFromParam(c.params[0]);
        return keyEvent(k, mods, kindFromSub(c.sub1[1]));
    }
    return null;
}

fn findPasteEnd(s: []const u8, from: usize) ?usize {
    var i = from;
    while (i + 6 <= s.len) : (i += 1) {
        if (s[i] == 0x1b and s[i + 1] == '[' and s[i + 2] == '2' and s[i + 3] == '0' and
            s[i + 4] == '1' and s[i + 5] == '~')
        {
            return i;
        }
    }
    return null;
}

const Unit = union(enum) {
    ev: struct { ev: Event, n: usize },
    ignore: usize,
    incomplete,
};

fn controlKey(b: u8, extra_mods: u8) Event {
    if (b == '\t') return keyEvent(KEY_TAB, extra_mods, KEY_PRESS);
    if (b == '\r' or b == '\n') return keyEvent(KEY_ENTER, extra_mods, KEY_PRESS);
    if (b == 8 or b == 0x7f) return keyEvent(KEY_BACKSPACE, extra_mods, KEY_PRESS);
    if (b == 0x1b) return keyEvent(KEY_ESCAPE, extra_mods, KEY_PRESS);
    var code: u32 = undefined;
    if (b == 0) {
        code = 32;
    } else if (b <= 26) {
        code = @as(u32, b) + 96;
    } else {
        code = @as(u32, b) + 64;
    }
    return keyEvent(code, MOD_CTRL | extra_mods, KEY_PRESS);
}

fn decodeUnit(s: []const u8, at: usize, mods: u8) Unit {
    if (at >= s.len) return .incomplete;
    const b = s[at];
    if (b < 0x20 or b == 0x7f) {
        return .{ .ev = .{ .ev = controlKey(b, mods), .n = 1 } };
    }
    if (b < 0x80) {
        return .{ .ev = .{ .ev = keyEvent(@as(u32, b), mods, KEY_PRESS), .n = 1 } };
    }
    switch (decodeUtf8(s, at)) {
        .ok => |ok| {
            if (ok.cp >= 0x80 and ok.cp <= 0x9f) return .{ .ignore = ok.len };
            return .{ .ev = .{ .ev = keyEvent(ok.cp, mods, KEY_PRESS), .n = ok.len } };
        },
        .invalid => return .{ .ignore = 1 },
        .incomplete => return .incomplete,
    }
}

const Step = union(enum) {
    event: struct { ev: Event, n: usize },
    consumed: usize,
    need_more,
};

fn parseSs3(s: []const u8, esc: usize, final: bool) Step {
    if (esc + 2 >= s.len) {
        if (final) return .{ .event = .{ .ev = keyEvent(79, MOD_ALT, KEY_PRESS), .n = 2 } };
        return .need_more;
    }
    const start = esc + 2;
    var i = start;
    var p0: u32 = 0;
    var p1: u32 = 0;
    var seen_semi = false;
    while (i < s.len and i < esc + 18) {
        const ch = s[i];
        if (ch >= '0' and ch <= '9') {
            const d: u32 = ch - '0';
            if (seen_semi) {
                if (p1 < 1000) p1 = p1 * 10 + d;
            } else {
                if (p0 < 1000) p0 = p0 * 10 + d;
            }
            i += 1;
        } else if (ch == ';' and !seen_semi) {
            seen_semi = true;
            i += 1;
        } else break;
    }
    if (i >= esc + 18) return .{ .consumed = i - esc };
    if (i >= s.len) {
        if (final) return .{ .consumed = s.len - esc };
        return .need_more;
    }
    const fin = s[i];
    if (fin >= 0x20 and fin <= 0x3f) {
        const n = @max(i - esc, 2);
        return .{ .consumed = n };
    }
    if (fin < 0x40 or fin > 0x7e) {
        const n = @max(i - esc, 2);
        return .{ .consumed = n };
    }
    const mods = modsFromParam(if (seen_semi) p1 else p0);
    var ev: ?Event = null;
    if (fin >= 'a' and fin <= 'e') {
        const k = letterKey(fin - 32);
        if (k != 0) ev = keyEvent(k, mods | MOD_CTRL, KEY_PRESS);
    } else {
        const k = letterKey(fin);
        if (k != 0) ev = keyEvent(k, mods, KEY_PRESS);
    }
    const n = i + 1 - esc;
    if (ev) |e| return .{ .event = .{ .ev = e, .n = n } };
    return .{ .consumed = n };
}

fn skipLoneEscOk(final: bool, remaining: usize) Step {
    if (final) return .{ .consumed = remaining };
    return .need_more;
}

fn parseEscape(s: []const u8, esc: usize, final: bool, dec: *Decoder) Step {
    if (esc + 1 >= s.len) {
        if (final) return .{ .event = .{ .ev = keyEvent(KEY_ESCAPE, 0, KEY_PRESS), .n = 1 } };
        return .need_more;
    }
    const b = s[esc + 1];
    if (b == '[') {
        if (esc + 2 >= s.len) {
            if (final) return .{ .event = .{ .ev = keyEvent('[', MOD_ALT, KEY_PRESS), .n = 2 } };
            return .need_more;
        }
        // Linux console F1..F5: ESC [ [ A..E, and PuTTY ESC [ [ n ~ keys.
        if (s[esc + 2] == '[') {
            if (esc + 3 >= s.len) return skipLoneEscOk(final, s.len - esc);
            const fb = s[esc + 3];
            if (fb >= 'A' and fb <= 'E') {
                return .{ .event = .{ .ev = keyEvent(KEY_F1 + (fb - 'A'), 0, KEY_PRESS), .n = 4 } };
            }
            if (fb >= '0' and fb <= '9' or fb == ';') {
                var j = esc + 3;
                var p0: u32 = 0;
                var p1: u32 = 0;
                var semi = false;
                var bad = false;
                while (j < s.len) {
                    const ch = s[j];
                    if (ch >= '0' and ch <= '9') {
                        const d: u32 = ch - '0';
                        if (semi) p1 = p1 *| 10 +| d else p0 = p0 *| 10 +| d;
                        j += 1;
                    } else if (ch == ';') {
                        semi = true;
                        j += 1;
                    } else if (ch == '~') {
                        break;
                    } else {
                        bad = true;
                        break;
                    }
                }
                if (bad) return .{ .consumed = (if (j > esc + 3) j - esc else 2) };
                if (j >= s.len) return skipLoneEscOk(final, s.len - esc);
                const k = tildeKey(p0);
                const mods = modsFromParam(if (semi) p1 else 0);
                const n = j + 1 - esc;
                if (k != 0) return .{ .event = .{ .ev = keyEvent(k, mods, KEY_PRESS), .n = n } };
                return .{ .consumed = n };
            }
            return .{ .consumed = @max(@min(4, s.len - esc), 2) };
        }
        switch (parseCsi(s, esc)) {
            .incomplete => {
                if (final) return .{ .consumed = s.len - esc };
                return .need_more;
            },
            .malformed => |n| return .{ .consumed = n },
            .ok => |c| {
                // Bracketed paste start.
                if (c.marker == 0 and c.inter == 0 and c.fin == '~' and c.params[0] == 200 and !c.has_semi) {
                    const body = c.end;
                    if (findPasteEnd(s, body)) |stop| {
                        const off: u32 = std.math.cast(u32, body) orelse 0;
                        const len: u32 = std.math.cast(u32, stop - body) orelse 0;
                        return .{ .event = .{ .ev = .{ .Paste = .{ .span = .{ .off = off, .len = len } } }, .n = stop + 6 - esc } };
                    }
                    if (final) {
                        const off: u32 = std.math.cast(u32, body) orelse 0;
                        const len: u32 = std.math.cast(u32, s.len - body) orelse 0;
                        return .{ .event = .{ .ev = .{ .Paste = .{ .span = .{ .off = off, .len = len } } }, .n = s.len - esc } };
                    }
                    return .need_more;
                }
                // Legacy X10 mouse: ESC [ M Cb Cx Cy.
                if (c.marker == 0 and c.inter == 0 and c.fin == 'M' and c.end == esc + 3) {
                    if (c.end + 3 > s.len) {
                        if (final) return .{ .consumed = s.len - esc };
                        return .need_more;
                    }
                    const b0 = s[c.end];
                    const b1 = s[c.end + 1];
                    const b2 = s[c.end + 2];
                    const cb: u32 = (@as(u32, b0) + 256 - 32) & 0xff;
                    const col0: u32 = (@as(u32, b1) + 256 - 33) & 0xff;
                    const row0: u32 = (@as(u32, b2) + 256 - 33) & 0xff;
                    const release = (cb & 3) == 3 and (cb & 96) == 0;
                    const n = c.end + 3 - esc;
                    if (decodeMouse(cb, col0 + 1, row0 + 1, release, dec)) |ev| {
                        return .{ .event = .{ .ev = ev, .n = n } };
                    }
                    return .{ .consumed = n };
                }
                const n = c.end - esc;
                if (decodeCsiEvent(c, dec)) |ev| {
                    return .{ .event = .{ .ev = ev, .n = n } };
                }
                return .{ .consumed = n };
            },
        }
    }
    if (b == 'O') return parseSs3(s, esc, final);
    // Alt + next key (expecting mods MOD_ALT).
    switch (decodeUnit(s, esc + 1, MOD_ALT)) {
        .ev => |e| return .{ .event = .{ .ev = e.ev, .n = 1 + e.n } },
        .ignore => |n| return .{ .consumed = 1 + n },
        .incomplete => {
            if (final) return .{ .consumed = s.len - esc };
            return .need_more;
        },
    }
}

pub const Decoder = struct {
    allocator: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    at: usize = 0,
    held_buttons: u8 = 0,

    pub fn init(allocator: std.mem.Allocator) Decoder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Decoder) void {
        self.buf.deinit(self.allocator);
    }

    /// Append raw terminal bytes and decode every event that is now complete.
    /// Incomplete escape sequences/UTF-8 stay buffered until the next feed.
    pub fn feed(self: *Decoder, data: []const u8, out: *std.ArrayList(Event)) !void {
        try self.buf.appendSlice(self.allocator, data);
        try self.parse(out, false);
    }

    /// Flush at end of input: a lone ESC becomes Escape and an unterminated paste
    /// extends to the end of the buffer.
    pub fn finish(self: *Decoder, out: *std.ArrayList(Event)) !void {
        try self.parse(out, true);
    }

    /// The retained byte stream; `Paste.span` offsets index into this slice.
    pub fn bytes(self: *const Decoder) []const u8 {
        return self.buf.items;
    }

    /// Alias matching the TUI's receive-buffer naming.
    pub fn rx(self: *const Decoder) []const u8 {
        return self.buf.items;
    }

    pub fn pending(self: *const Decoder) bool {
        return self.at < self.buf.items.len;
    }

    pub fn consumed(self: *const Decoder) usize {
        return self.at;
    }

    pub fn reset(self: *Decoder) void {
        self.buf.clearRetainingCapacity();
        self.at = 0;
        self.held_buttons = 0;
    }

    fn parse(self: *Decoder, out: *std.ArrayList(Event), final: bool) !void {
        const s = self.buf.items;
        while (self.at < s.len) {
            const pos = self.at;
            const b = s[pos];
            var step: Step = undefined;
            if (b == 0x1b) {
                step = parseEscape(s, pos, final, self);
            } else if (b < 0x20 or b == 0x7f) {
                step = .{ .event = .{ .ev = controlKey(b, 0), .n = 1 } };
            } else if (b < 0x80) {
                step = .{ .event = .{ .ev = keyEvent(@as(u32, b), 0, KEY_PRESS), .n = 1 } };
            } else {
                switch (decodeUtf8(s, pos)) {
                    .ok => |ok| {
                        if (ok.cp >= 0x80 and ok.cp <= 0x9f) {
                            step = .{ .consumed = ok.len };
                        } else {
                            step = .{ .event = .{ .ev = keyEvent(ok.cp, 0, KEY_PRESS), .n = ok.len } };
                        }
                    },
                    .invalid => step = .{ .consumed = 1 },
                    .incomplete => {
                        if (final) {
                            step = .{ .consumed = s.len - pos };
                        } else {
                            step = .need_more;
                        }
                    },
                }
            }
            switch (step) {
                .event => |e| {
                    try out.append(self.allocator, e.ev);
                    self.at = pos + e.n;
                },
                .consumed => |n| {
                    if (n == 0) break;
                    self.at = pos + n;
                },
                .need_more => break,
            }
        }
    }
};

/// Decode a complete buffer of terminal bytes. Paste spans index into `bytes`.
pub fn decodeInput(allocator: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Event)) !void {
    var d = Decoder.init(allocator);
    defer d.deinit();
    try d.buf.appendSlice(allocator, bytes);
    try d.parse(out, true);
}

// ============================================================================
// POSIX helpers
// ============================================================================

const fd_t = std.posix.fd_t;

/// Whether to use libc wrappers instead of raw Linux syscalls. macOS (and any
/// non-Linux POSIX target) always has libc available for these calls.
fn useLibc() bool {
    return builtin.link_libc or builtin.os.tag != .linux;
}

fn rawReadSome(fd: fd_t, buf: []u8) usize {
    while (true) {
        if (comptime useLibc()) {
            const rc = std.c.read(fd, buf.ptr, buf.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => return 0,
            }
        } else {
            const rc = std.os.linux.read(fd, buf.ptr, buf.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => return 0,
            }
        }
    }
}

fn rawWriteAll(fd: fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const pending = bytes[off..];
        if (comptime useLibc()) {
            const rc = std.c.write(fd, pending.ptr, pending.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.WriteFailed;
                    off += @intCast(rc);
                },
                .INTR => continue,
                else => return error.WriteFailed,
            }
        } else {
            const rc = std.os.linux.write(fd, pending.ptr, pending.len);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.WriteFailed;
                    off += @intCast(rc);
                },
                .INTR => continue,
                else => return error.WriteFailed,
            }
        }
    }
}

fn rawWriteNonblockOne(fd: fd_t, byte: u8) void {
    if (comptime useLibc()) {
        const buf = [_]u8{byte};
        _ = std.c.write(fd, &buf, 1);
    } else {
        const buf = [_]u8{byte};
        _ = std.os.linux.write(fd, &buf, 1);
    }
}

fn rawClose(fd: fd_t) void {
    if (comptime useLibc()) {
        _ = std.c.close(fd);
    } else {
        _ = std.os.linux.close(fd);
    }
}

fn openNonblockPipe(fds: *[2]fd_t) !void {
    if (comptime useLibc()) {
        if (std.c.pipe(fds) != 0) return error.PipeFailed;
        for (fds) |fd| {
            const fl = std.c.fcntl(fd, std.c.F.GETFL);
            if (fl < 0) return error.FcntlFailed;
            var o: std.c.O = @bitCast(@as(u32, @intCast(fl)));
            o.NONBLOCK = true;
            const bits: u32 = @bitCast(o);
            if (std.c.fcntl(fd, std.c.F.SETFL, @as(c_int, @intCast(bits))) < 0) return error.FcntlFailed;
            // FD_CLOEXEC is 1 on all POSIX systems.
            _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, 1));
        }
    } else {
        const rc = std.os.linux.pipe2(fds, .{ .NONBLOCK = true, .CLOEXEC = true });
        if (std.posix.errno(rc) != .SUCCESS) return error.PipeFailed;
    }
}

fn getWinsize(fd: fd_t) ?std.posix.winsize {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (comptime useLibc()) {
        const req: c_int = @intCast(std.c.T.IOCGWINSZ);
        if (std.c.ioctl(fd, req, &ws) != 0) return null;
    } else {
        const req: u32 = @intCast(std.os.linux.T.IOCGWINSZ);
        if (std.posix.errno(std.os.linux.ioctl(fd, req, @intFromPtr(&ws))) != .SUCCESS) return null;
    }
    return ws;
}

// ============================================================================
// WakeChannel / Waker
// ============================================================================

pub const WakeChannel = struct {
    read_fd: fd_t = -1,
    write_fd: fd_t = -1,
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    lock_state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    fn lock(self: *WakeChannel) void {
        while (self.lock_state.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *WakeChannel) void {
        self.lock_state.store(0, .release);
    }

    pub fn open(allocator: std.mem.Allocator) !WakeChannel {
        _ = allocator;
        var fds: [2]fd_t = undefined;
        try openNonblockPipe(&fds);
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn waker(self: *WakeChannel) Waker {
        return .{ .ch = self };
    }

    /// Read end of the self-pipe, for `pollInput`.
    pub fn fd(self: *const WakeChannel) fd_t {
        return self.read_fd;
    }

    /// Empty every byte currently queued for wakeups.
    pub fn drain(self: *WakeChannel) void {
        self.lock();
        defer self.unlock();
        if (self.closed.load(.acquire) or self.read_fd < 0) return;
        var buf: [256]u8 = undefined;
        while (true) {
            const n = rawReadSome(self.read_fd, &buf);
            if (n == 0) break;
        }
    }

    pub fn cancel(self: *WakeChannel) void {
        self.close();
    }

    pub fn close(self: *WakeChannel) void {
        self.lock();
        defer self.unlock();
        if (self.closed.load(.acquire)) return;
        self.closed.store(true, .release);
        if (self.write_fd >= 0) {
            rawClose(self.write_fd);
            self.write_fd = -1;
        }
        if (self.read_fd >= 0) {
            rawClose(self.read_fd);
            self.read_fd = -1;
        }
    }
};

pub const Waker = struct {
    ch: *WakeChannel,

    /// Thread-safe: writes one byte to the non-blocking self-pipe. Coalesces
    /// naturally (a full pipe or a closed channel is a no-op).
    pub fn wake(self: Waker) void {
        self.ch.lock();
        defer self.ch.unlock();
        if (self.ch.closed.load(.acquire) or self.ch.write_fd < 0) return;
        rawWriteNonblockOne(self.ch.write_fd, 1);
    }
};

// ============================================================================
// poll helper
// ============================================================================

pub const PollResult = struct {
    input: bool = false,
    wake: bool = false,
    resize: bool = false,
};

/// Poll stdin and the wake self-pipe for readability up to `timeout_ms`.
/// Negative fds are ignored. Also consumes the pending SIGWINCH flag.
pub fn pollInput(stdin_fd: fd_t, wake_fd: fd_t, timeout_ms: i32) !PollResult {
    var fds: [2]std.posix.pollfd = undefined;
    var count: usize = 0;
    var stdin_idx: ?usize = null;
    var wake_idx: ?usize = null;
    if (stdin_fd >= 0) {
        fds[count] = .{ .fd = stdin_fd, .events = std.posix.POLL.IN, .revents = 0 };
        stdin_idx = count;
        count += 1;
    }
    if (wake_fd >= 0) {
        fds[count] = .{ .fd = wake_fd, .events = std.posix.POLL.IN, .revents = 0 };
        wake_idx = count;
        count += 1;
    }
    var result: PollResult = .{};
    if (count == 0) {
        result.resize = takeResizeFlag();
        return result;
    }
    const n = try std.posix.poll(fds[0..count], timeout_ms);
    if (n > 0) {
        const mask: i16 = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL;
        if (stdin_idx) |idx| {
            if ((fds[idx].revents & mask) != 0) result.input = true;
        }
        if (wake_idx) |idx| {
            if ((fds[idx].revents & mask) != 0) result.wake = true;
        }
    }
    result.resize = takeResizeFlag();
    return result;
}

// ============================================================================
// SIGWINCH
// ============================================================================

var winch_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn winchHandler(_: std.posix.SIG) callconv(.c) void {
    winch_flag.store(true, .release);
}

pub fn takeResizeFlag() bool {
    return winch_flag.swap(false, .acq_rel);
}

pub fn resizePending() bool {
    return winch_flag.load(.acquire);
}

pub fn clearResizeFlag() void {
    _ = winch_flag.swap(false, .acq_rel);
}

// ============================================================================
// Raw terminal runtime
// ============================================================================

pub const Size = struct {
    cols: u16,
    rows: u16,
};

pub const EnterOptions = struct {
    alt_screen: bool = true,
    mouse: bool = true,
    title: ?[]const u8 = null,
    bracketed_paste: bool = true,
};

pub const Terminal = struct {
    in_fd: fd_t = 0,
    out_fd: fd_t = 1,
    orig_termios: ?std.posix.termios = null,
    prev_winch: std.posix.Sigaction = undefined,
    raw_applied: bool = false,
    winch_installed: bool = false,
    alt_screen: bool = false,
    mouse: bool = false,
    bracketed_paste: bool = false,
    cursor_hidden: bool = false,
    active: bool = false,

    pub fn enter(io: std.Io, opts: EnterOptions) !Terminal {
        _ = io;
        var t: Terminal = .{};

        // Raw mode.
        t.orig_termios = try std.posix.tcgetattr(t.in_fd);
        var raw = t.orig_termios.?;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        try std.posix.tcsetattr(t.in_fd, .FLUSH, raw);
        t.raw_applied = true;
        t.active = true;
        errdefer t.restore();

        // SIGWINCH handler.
        var act: std.posix.Sigaction = .{
            .handler = .{ .handler = winchHandler },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.WINCH, &act, &t.prev_winch);
        t.winch_installed = true;
        clearResizeFlag();

        // Output modes.
        if (opts.alt_screen) {
            try t.write("\x1b[?1049h");
            t.alt_screen = true;
        }
        if (opts.mouse) {
            try t.write("\x1b[?1000h\x1b[?1006h");
            t.mouse = true;
        }
        if (opts.bracketed_paste) {
            try t.write("\x1b[?2004h");
            t.bracketed_paste = true;
        }
        try t.write("\x1b[?25l");
        t.cursor_hidden = true;
        if (opts.title) |title| {
            try t.writeTitle(title);
        }
        return t;
    }

    /// Restore every mode touched by `enter`. Idempotent; never fails.
    pub fn restore(self: *Terminal) void {
        if (!self.active and !self.raw_applied and !self.winch_installed) return;
        if (self.mouse) {
            self.write("\x1b[?1006l\x1b[?1000l") catch {};
            self.mouse = false;
        }
        if (self.bracketed_paste) {
            self.write("\x1b[?2004l") catch {};
            self.bracketed_paste = false;
        }
        if (self.cursor_hidden) {
            self.write("\x1b[0m\x1b[?25h") catch {};
            self.cursor_hidden = false;
        }
        if (self.alt_screen) {
            self.write("\x1b[?1049l") catch {};
            self.alt_screen = false;
        }
        if (self.raw_applied) {
            if (self.orig_termios) |orig| {
                std.posix.tcsetattr(self.in_fd, .FLUSH, orig) catch {};
            }
            self.raw_applied = false;
        }
        if (self.winch_installed) {
            std.posix.sigaction(std.posix.SIG.WINCH, &self.prev_winch, null);
            self.winch_installed = false;
        }
        self.active = false;
    }

    pub fn write(self: *Terminal, bytes: []const u8) !void {
        try rawWriteAll(self.out_fd, bytes);
    }

    pub fn writeTitle(self: *Terminal, title: []const u8) !void {
        const clean = sanitize(std.heap.page_allocator, title) catch {
            try self.write("\x1b]2;\x1b\\");
            return;
        };
        defer std.heap.page_allocator.free(clean);
        try self.write("\x1b]2;");
        // Titles are single-line: turn LF/TAB into spaces.
        var start: usize = 0;
        var i: usize = 0;
        while (i < clean.len) : (i += 1) {
            const b = clean[i];
            if (b == '\n' or b == '\t' or b == '\r') {
                if (i > start) try self.write(clean[start..i]);
                try self.write(" ");
                start = i + 1;
            }
        }
        if (start < clean.len) try self.write(clean[start..]);
        try self.write("\x1b\\");
    }

    /// Current terminal size, falling back to 80x24 when ioctl fails.
    pub fn size(self: *Terminal) Size {
        if (getWinsize(self.out_fd)) |ws| {
            const cols: u16 = if (ws.col > 0) ws.col else 80;
            const rows: u16 = if (ws.row > 0) ws.row else 24;
            return .{ .cols = cols, .rows = rows };
        }
        if (getWinsize(self.in_fd)) |ws| {
            const cols: u16 = if (ws.col > 0) ws.col else 80;
            const rows: u16 = if (ws.row > 0) ws.row else 24;
            return .{ .cols = cols, .rows = rows };
        }
        return .{ .cols = 80, .rows = 24 };
    }

    /// Size including pixel dimensions when the terminal reports them.
    pub fn sizeWithPixels(self: *Terminal) struct { cols: u16, rows: u16, pixels_x: u32, pixels_y: u32 } {
        const ws = getWinsize(self.out_fd) orelse getWinsize(self.in_fd) orelse
            return .{ .cols = 80, .rows = 24, .pixels_x = 0, .pixels_y = 0 };
        return .{
            .cols = if (ws.col > 0) ws.col else 80,
            .rows = if (ws.row > 0) ws.row else 24,
            .pixels_x = ws.xpixel,
            .pixels_y = ws.ypixel,
        };
    }
};

// ============================================================================
// Small string helpers
// ============================================================================

fn envNonEmpty(env: test_support.Env, key: []const u8) bool {
    const v = env.get(key) orelse return false;
    return v.len > 0;
}

fn isTrueFlag(v: ?[]const u8) bool {
    const s = v orelse return false;
    if (s.len == 0) return false;
    return !eql(s, "0") and !eqlIgnoreCase(s, "false") and !eqlIgnoreCase(s, "no") and !eqlIgnoreCase(s, "off");
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn startsWith(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn endsWith(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn expectKey(ev: Event, code: u32, mods: u8, kind: u8) !void {
    switch (ev) {
        .Key => |k| {
            try testing.expectEqual(code, k.code);
            try testing.expectEqual(mods, k.mods);
            try testing.expectEqual(kind, k.kind);
        },
        else => return error.TestExpectedKey,
    }
}

fn decodeAll(allocator: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Event)) !void {
    try decodeInput(allocator, bytes, out);
}

test "sanitize strips CSI and preserves newline and tab" {
    const a = testing.allocator;
    const got = try sanitize(a, "x\x1b[31my\nz");
    defer a.free(got);
    try testing.expectEqualStrings("xy\nz", got);

    const b = try sanitize(a, "\x1b[1;2Hhi\x1b[0m");
    defer a.free(b);
    try testing.expectEqualStrings("hi", b);

    const c = try sanitize(a, "a\tb\nc\r");
    defer a.free(c);
    try testing.expectEqualStrings("a\tb\nc", c);
}

test "sanitize strips OSC, DCS, APC, two-byte ESC and lone controls" {
    const a = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a\x1b]8;;https://evil\x07here\x1b]8;;\x07b", "ahereb" },
        .{ "x\x1bP1;2qpayload\x1b\\y", "xy" },
        .{ "x\x1b_apc\x1b\\y", "xy" },
        .{ "a\x1b7b", "ab" },
        .{ "a\x1b(Bb", "ab" },
        .{ "a\x00b\x01c\x7fd", "abcd" },
        .{ "abc\x1b", "abc" },
        .{ "abc\x1b[31", "abc" },
        .{ "abc\x1b]52;c;abc", "abc" },
        .{ "a\xe2\x80\xaeb", "ab" },
        .{ "a\xc2\x9b2Jb", "ab" },
    };
    for (cases) |case| {
        const got = try sanitize(a, case[0]);
        defer a.free(got);
        try testing.expectEqualStrings(case[1], got);
    }
    // Invalid UTF-8 becomes U+FFFD.
    const inv = try sanitize(a, "a\xffb");
    defer a.free(inv);
    try testing.expectEqualStrings("a\xef\xbf\xbdb", inv);
}

test "decodePaste slices and sanitizes" {
    const a = testing.allocator;
    const rx = "xx\x1b[31my\nzTAIL";
    const got = try decodePaste(a, rx, .{ .off = 2, .len = 12 });
    defer a.free(got);
    try testing.expectEqualStrings("y\nzTAIL", got);

    const clipped = try decodePaste(a, "abc", .{ .off = 1, .len = 99 });
    defer a.free(clipped);
    try testing.expectEqualStrings("bc", clipped);
}

test "capsFromEnv plain, color depths, muxes and overrides" {
    const a = testing.allocator;
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{.{ "TERM", "xterm" }});
        defer e.deinit();
        const caps = capsFromEnv(e.env());
        try testing.expectEqual(ColorDepth.Ansi16, caps.color_depth);
        try testing.expectEqual(Mux.None, caps.mux);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{.{ "TERM", "xterm-256color" }});
        defer e.deinit();
        const caps = capsFromEnv(e.env());
        try testing.expectEqual(ColorDepth.Ansi256, caps.color_depth);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{
            .{ "TERM", "xterm-256color" },
            .{ "COLORTERM", "truecolor" },
        });
        defer e.deinit();
        try testing.expectEqual(ColorDepth.Truecolor, capsFromEnv(e.env()).color_depth);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{
            .{ "TERM", "xterm-256color" },
            .{ "NO_COLOR", "1" },
        });
        defer e.deinit();
        try testing.expectEqual(ColorDepth.None, capsFromEnv(e.env()).color_depth);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{.{ "TERM", "dumb" }});
        defer e.deinit();
        try testing.expectEqual(ColorDepth.None, capsFromEnv(e.env()).color_depth);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{
            .{ "TERM", "tmux-256color" },
            .{ "TMUX", "/tmp/tmux-501/default,1,0" },
        });
        defer e.deinit();
        const caps = capsFromEnv(e.env());
        try testing.expectEqual(Mux.Tmux, caps.mux);
        try testing.expectEqual(ColorDepth.Ansi256, caps.color_depth);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{.{ "TERM", "tmux-256color" }});
        defer e.deinit();
        try testing.expectEqual(Mux.Tmux, capsFromEnv(e.env()).mux);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{
            .{ "TERM", "xterm-256color" },
            .{ "ZELLIJ", "0" },
        });
        defer e.deinit();
        try testing.expectEqual(Mux.Zellij, capsFromEnv(e.env()).mux);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{
            .{ "TERM", "screen-256color" },
            .{ "STY", "1234.pts-0" },
        });
        defer e.deinit();
        const caps = capsFromEnv(e.env());
        try testing.expectEqual(Mux.Screen, caps.mux);
        try testing.expectEqual(ColorDepth.Ansi256, caps.color_depth);
    }
    {
        var e = try test_support.EnvMap.fromPairs(a, &.{
            .{ "TERM", "screen" },
            .{ "STY", "1234.pts-0" },
            .{ "OPENTUI_FORCE_TRUECOLOR", "1" },
        });
        defer e.deinit();
        try testing.expectEqual(ColorDepth.Truecolor, capsFromEnv(e.env()).color_depth);
    }
}

test "decodeInput typed text and basic keys" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    try decodeAll(a, "a", &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try expectKey(out.items[0], 'a', 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "é東🦀", &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try expectKey(out.items[0], 0xe9, 0, KEY_PRESS);
    try expectKey(out.items[1], 0x6771, 0, KEY_PRESS);
    try expectKey(out.items[2], 0x1f980, 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\r\n\x7f\x08\t\x1b", &out);
    try testing.expectEqual(@as(usize, 6), out.items.len);
    try expectKey(out.items[0], KEY_ENTER, 0, KEY_PRESS);
    try expectKey(out.items[1], KEY_ENTER, 0, KEY_PRESS);
    try expectKey(out.items[2], KEY_BACKSPACE, 0, KEY_PRESS);
    try expectKey(out.items[3], KEY_BACKSPACE, 0, KEY_PRESS);
    try expectKey(out.items[4], KEY_TAB, 0, KEY_PRESS);
    try expectKey(out.items[5], KEY_ESCAPE, 0, KEY_PRESS);

    // Ctrl bytes
    out.clearRetainingCapacity();
    try decodeAll(a, "\x01\x03\x1a\x00\x1c", &out);
    try testing.expectEqual(@as(usize, 5), out.items.len);
    try expectKey(out.items[0], 'a', MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[1], 'c', MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[2], 'z', MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[3], ' ', MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[4], '\\', MOD_CTRL, KEY_PRESS);
}

test "decodeInput arrows, navigation, function and modified keys" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    try decodeAll(a, "\x1b[A\x1b[B\x1b[C\x1b[D\x1b[H\x1b[F", &out);
    try testing.expectEqual(@as(usize, 6), out.items.len);
    try expectKey(out.items[0], KEY_UP, 0, KEY_PRESS);
    try expectKey(out.items[1], KEY_DOWN, 0, KEY_PRESS);
    try expectKey(out.items[2], KEY_RIGHT, 0, KEY_PRESS);
    try expectKey(out.items[3], KEY_LEFT, 0, KEY_PRESS);
    try expectKey(out.items[4], KEY_HOME, 0, KEY_PRESS);
    try expectKey(out.items[5], KEY_END, 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1bOA\x1bOB\x1bOC\x1bOD\x1bOH\x1bOF\x1bOM", &out);
    try testing.expectEqual(@as(usize, 7), out.items.len);
    try expectKey(out.items[0], KEY_UP, 0, KEY_PRESS);
    try expectKey(out.items[1], KEY_DOWN, 0, KEY_PRESS);
    try expectKey(out.items[2], KEY_RIGHT, 0, KEY_PRESS);
    try expectKey(out.items[3], KEY_LEFT, 0, KEY_PRESS);
    try expectKey(out.items[4], KEY_HOME, 0, KEY_PRESS);
    try expectKey(out.items[5], KEY_END, 0, KEY_PRESS);
    try expectKey(out.items[6], KEY_ENTER, 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1b[1;5C\x1b[1;2D\x1b[1;3A\x1b[1;5B", &out);
    try testing.expectEqual(@as(usize, 4), out.items.len);
    try expectKey(out.items[0], KEY_RIGHT, MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[1], KEY_LEFT, MOD_SHIFT, KEY_PRESS);
    try expectKey(out.items[2], KEY_UP, MOD_ALT, KEY_PRESS);
    try expectKey(out.items[3], KEY_DOWN, MOD_CTRL, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1b[1~\x1b[2~\x1b[3~\x1b[4~\x1b[5~\x1b[6~\x1b[7~\x1b[8~", &out);
    try testing.expectEqual(@as(usize, 8), out.items.len);
    try expectKey(out.items[0], KEY_HOME, 0, KEY_PRESS);
    try expectKey(out.items[1], KEY_INSERT, 0, KEY_PRESS);
    try expectKey(out.items[2], KEY_DELETE, 0, KEY_PRESS);
    try expectKey(out.items[3], KEY_END, 0, KEY_PRESS);
    try expectKey(out.items[4], KEY_PAGE_UP, 0, KEY_PRESS);
    try expectKey(out.items[5], KEY_PAGE_DOWN, 0, KEY_PRESS);
    try expectKey(out.items[6], KEY_HOME, 0, KEY_PRESS);
    try expectKey(out.items[7], KEY_END, 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1b[3;5~\x1b[2;2~\x1b[Z", &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try expectKey(out.items[0], KEY_DELETE, MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[1], KEY_INSERT, MOD_SHIFT, KEY_PRESS);
    try expectKey(out.items[2], KEY_SHIFT_TAB, MOD_SHIFT, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1bOP\x1bOQ\x1bOR\x1bOS\x1b[R\x1b[15~\x1b[24;2~", &out);
    try testing.expectEqual(@as(usize, 7), out.items.len);
    try expectKey(out.items[0], KEY_F1, 0, KEY_PRESS);
    try expectKey(out.items[1], KEY_F1 + 1, 0, KEY_PRESS);
    try expectKey(out.items[2], KEY_F1 + 2, 0, KEY_PRESS);
    try expectKey(out.items[3], KEY_F1 + 3, 0, KEY_PRESS);
    try expectKey(out.items[4], KEY_F1 + 2, 0, KEY_PRESS);
    try expectKey(out.items[5], KEY_F1 + 4, 0, KEY_PRESS);
    try expectKey(out.items[6], KEY_F1 + 11, MOD_SHIFT, KEY_PRESS);
}

test "decodeInput modifyOtherKeys and Kitty CSI-u" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    try decodeAll(a, "\x1b[27;2;13~\x1b[27;5;97~\x1b[27;3;27~", &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try expectKey(out.items[0], KEY_ENTER, MOD_SHIFT, KEY_PRESS);
    try expectKey(out.items[1], 'a', MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[2], KEY_ESCAPE, MOD_ALT, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1b[97;5u\x1b[27u\x1b[13;2u\x1b[127;3u\x1b[97:65;2u", &out);
    try testing.expectEqual(@as(usize, 5), out.items.len);
    try expectKey(out.items[0], 'a', MOD_CTRL, KEY_PRESS);
    try expectKey(out.items[1], KEY_ESCAPE, 0, KEY_PRESS);
    try expectKey(out.items[2], KEY_ENTER, MOD_SHIFT, KEY_PRESS);
    try expectKey(out.items[3], KEY_BACKSPACE, MOD_ALT, KEY_PRESS);
    try expectKey(out.items[4], 65, MOD_SHIFT, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1b[97;1:3u\x1b[1;3:2A\x1b[3;1:3~", &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try expectKey(out.items[0], 'a', 0, KEY_RELEASE);
    try expectKey(out.items[1], KEY_UP, MOD_ALT, KEY_REPEAT);
    try expectKey(out.items[2], KEY_DELETE, 0, KEY_RELEASE);
}

test "decodeInput Alt and Escape" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    try decodeAll(a, "\x1ba\x1b\x01\x1b\x1b\x1bé", &out);
    try testing.expectEqual(@as(usize, 4), out.items.len);
    try expectKey(out.items[0], 'a', MOD_ALT, KEY_PRESS);
    try expectKey(out.items[1], 'a', MOD_CTRL | MOD_ALT, KEY_PRESS);
    try expectKey(out.items[2], KEY_ESCAPE, MOD_ALT, KEY_PRESS);
    try expectKey(out.items[3], 0xe9, MOD_ALT, KEY_PRESS);
}

test "decodeInput SGR mouse press release wheel and modifiers" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    try decodeAll(a, "\x1b[<0;10;5M\x1b[<2;1;1m\x1b[<20;300;200M\x1b[<64;3;3M\x1b[<65;3;3M", &out);
    try testing.expectEqual(@as(usize, 5), out.items.len);
    {
        const m = out.items[0].Mouse;
        try testing.expectEqual(MOUSE_PRESS, m.kind);
        try testing.expectEqual(@as(u8, 0), m.button);
        try testing.expectEqual(@as(u32, 9), m.col);
        try testing.expectEqual(@as(u32, 4), m.row);
        try testing.expectEqual(@as(u8, 0), m.mods);
    }
    {
        const m = out.items[1].Mouse;
        try testing.expectEqual(MOUSE_RELEASE, m.kind);
        try testing.expectEqual(@as(u8, 2), m.button);
        try testing.expectEqual(@as(u32, 0), m.col);
        try testing.expectEqual(@as(u32, 0), m.row);
    }
    {
        const m = out.items[2].Mouse;
        try testing.expectEqual(MOUSE_PRESS, m.kind);
        try testing.expectEqual(@as(u8, 0), m.button);
        try testing.expectEqual(@as(u32, 299), m.col);
        try testing.expectEqual(@as(u32, 199), m.row);
        try testing.expectEqual(MOD_CTRL | MOD_SHIFT, m.mods);
    }
    {
        const m = out.items[3].Mouse;
        try testing.expectEqual(MOUSE_SCROLL_UP, m.kind);
        try testing.expectEqual(@as(u8, 0), m.button);
        try testing.expectEqual(@as(u32, 2), m.col);
        try testing.expectEqual(@as(u32, 2), m.row);
    }
    {
        const m = out.items[4].Mouse;
        try testing.expectEqual(MOUSE_SCROLL_DOWN, m.kind);
        try testing.expectEqual(@as(u8, 1), m.button);
        try testing.expectEqual(@as(u32, 2), m.col);
        try testing.expectEqual(@as(u32, 2), m.row);
    }
}

test "decodeInput bracketed paste span and unknown sequences" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    const bytes = "a\x1b[200~hel\x1b[201~q";
    try decodeAll(a, bytes, &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try expectKey(out.items[0], 'a', 0, KEY_PRESS);
    switch (out.items[1]) {
        .Paste => |p| {
            try testing.expectEqual(@as(u32, 7), p.span.off);
            try testing.expectEqual(@as(u32, 3), p.span.len);
            const text = try decodePaste(a, bytes, p.span);
            defer a.free(text);
            try testing.expectEqualStrings("hel", text);
        },
        else => return error.TestExpectedPaste,
    }
    try expectKey(out.items[2], 'q', 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try decodeAll(a, "\x1b[5xq\x1b[201~z\x1b[?1u!\x1b[97;5;99u", &out);
    // Unknown CSI sequences are ignored; 'q', 'z', '!', then kitty text 'c' with ctrl.
    try testing.expectEqual(@as(usize, 4), out.items.len);
    try expectKey(out.items[0], 'q', 0, KEY_PRESS);
    try expectKey(out.items[1], 'z', 0, KEY_PRESS);
    try expectKey(out.items[2], '!', 0, KEY_PRESS);
    try expectKey(out.items[3], 'c', MOD_CTRL, KEY_PRESS);
}

test "decodeInput resize report" {
    const a = testing.allocator;
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    try decodeAll(a, "\x1b[48;24;80;480;1600t", &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    switch (out.items[0]) {
        .Resize => |r| {
            try testing.expectEqual(@as(u16, 80), r.cols);
            try testing.expectEqual(@as(u16, 24), r.rows);
            try testing.expectEqual(@as(u32, 1600), r.pixels_x);
            try testing.expectEqual(@as(u32, 480), r.pixels_y);
        },
        else => return error.TestExpectedResize,
    }
}

test "Decoder partial chunks, held ESC and incremental paste" {
    const a = testing.allocator;
    var d = Decoder.init(a);
    defer d.deinit();
    var out: std.ArrayList(Event) = .empty;
    defer out.deinit(a);

    // Partial CSI.
    try d.feed("a\x1b[", &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try expectKey(out.items[0], 'a', 0, KEY_PRESS);

    try d.feed("1;5C", &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try expectKey(out.items[1], KEY_RIGHT, MOD_CTRL, KEY_PRESS);

    // Partial UTF-8.
    out.clearRetainingCapacity();
    try d.feed("\xc3", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try d.feed("\xa9", &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try expectKey(out.items[0], 0xe9, 0, KEY_PRESS);

    // Partial paste.
    out.clearRetainingCapacity();
    const base = d.bytes().len;
    try d.feed("\x1b[200~hel", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try d.feed("lo\x1b[201~", &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    switch (out.items[0]) {
        .Paste => |p| {
            try testing.expectEqual(@as(u32, @intCast(base + 6)), p.span.off);
            try testing.expectEqual(@as(u32, 5), p.span.len);
            const text = try decodePaste(a, d.bytes(), p.span);
            defer a.free(text);
            try testing.expectEqualStrings("hello", text);
        },
        else => return error.TestExpectedPaste,
    }

    // Held lone ESC becomes Escape on finish; ESC followed by a key is Alt+key.
    out.clearRetainingCapacity();
    try d.feed("\x1b", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try d.finish(&out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try expectKey(out.items[0], KEY_ESCAPE, 0, KEY_PRESS);

    out.clearRetainingCapacity();
    try d.feed("\x1b", &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try d.feed("x", &out);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try expectKey(out.items[0], 'x', MOD_ALT, KEY_PRESS);
}

test "wake channel open wake poll drain close" {
    const a = testing.allocator;
    var wc = try WakeChannel.open(a);
    defer wc.close();
    try testing.expect(wc.fd() >= 0);

    wc.drain(); // empty pipe, must not block

    var res = try pollInput(-1, wc.fd(), 10);
    try testing.expect(!res.wake);

    const w = wc.waker();
    w.wake();
    res = try pollInput(-1, wc.fd(), 100);
    try testing.expect(res.wake);
    wc.drain();

    res = try pollInput(-1, wc.fd(), 10);
    try testing.expect(!res.wake);

    // Coalesced multiple wakes.
    for (0..5) |_| w.wake();
    res = try pollInput(-1, wc.fd(), 100);
    try testing.expect(res.wake);
    wc.drain();
    res = try pollInput(-1, wc.fd(), 10);
    try testing.expect(!res.wake);

    // Close is idempotent and stale wakers become no-ops.
    wc.close();
    wc.close();
    w.wake();
    wc.drain();
}

test "terminal runtime API compiles" {
    const p_enter = &Terminal.enter;
    const p_restore = &Terminal.restore;
    const p_write = &Terminal.write;
    const p_writeTitle = &Terminal.writeTitle;
    const p_size = &Terminal.size;
    const p_sizePx = &Terminal.sizeWithPixels;
    try testing.expect(@intFromPtr(p_enter) != 0);
    try testing.expect(@intFromPtr(p_restore) != 0);
    try testing.expect(@intFromPtr(p_write) != 0);
    try testing.expect(@intFromPtr(p_writeTitle) != 0);
    try testing.expect(@intFromPtr(p_size) != 0);
    try testing.expect(@intFromPtr(p_sizePx) != 0);
}
