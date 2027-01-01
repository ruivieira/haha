//! Unicode text helpers for haha: UTF-8 validation, grapheme segmentation, terminal
//! display width (four width methods matching Blood's `ui.tokens`), wrapping, and fitting.
//!
//! Width tables were generated from the Blood 0.0.25 `std.text.char_width` (Unicode 18.0.0)
//! and UAX #29 data files (GraphemeBreakProperty, emoji-data, DerivedCoreProperties).
//!
//! All functions here are pure: widths, wrapping, and fitting never allocate and return
//! slices into the input. `fitWith` returns the surviving slice of `text` (the text before or
//! after the omitted middle), reserving one cell for the `…` that callers append when the
//! returned slice is shorter than the input.

const std = @import("std");

pub const WidthMethod = enum { Unicode, Wcwidth, NoZwj, UnicodeWide };

pub const Cut = enum { Right, Left };

const Gcb = enum(u8) {
    other,
    cr,
    lf,
    control,
    extend,
    zwj,
    ri,
    prepend,
    spacing_mark,
    l,
    v,
    t,
    lv,
    lvt,
};

const Incb = enum(u8) { none, linker, consonant, extend };

const EpState = enum { none, ep, ep_zwj };

const GcbRange = struct { start: u32, end: u32, class: Gcb };
const gcb_ranges = [_]GcbRange{
    .{ .start = 0x7F, .end = 0x9F, .class = .control },
    .{ .start = 0xAD, .end = 0xAD, .class = .control },
    .{ .start = 0x300, .end = 0x36F, .class = .extend },
    .{ .start = 0x483, .end = 0x489, .class = .extend },
    .{ .start = 0x591, .end = 0x5BD, .class = .extend },
    .{ .start = 0x5BF, .end = 0x5BF, .class = .extend },
    .{ .start = 0x5C1, .end = 0x5C2, .class = .extend },
    .{ .start = 0x5C4, .end = 0x5C5, .class = .extend },
    .{ .start = 0x5C7, .end = 0x5C9, .class = .extend },
    .{ .start = 0x600, .end = 0x605, .class = .prepend },
    .{ .start = 0x610, .end = 0x61A, .class = .extend },
    .{ .start = 0x61C, .end = 0x61C, .class = .control },
    .{ .start = 0x64B, .end = 0x65F, .class = .extend },
    .{ .start = 0x670, .end = 0x670, .class = .extend },
    .{ .start = 0x6D6, .end = 0x6DC, .class = .extend },
    .{ .start = 0x6DD, .end = 0x6DD, .class = .prepend },
    .{ .start = 0x6DF, .end = 0x6E4, .class = .extend },
    .{ .start = 0x6E7, .end = 0x6E8, .class = .extend },
    .{ .start = 0x6EA, .end = 0x6ED, .class = .extend },
    .{ .start = 0x70F, .end = 0x70F, .class = .prepend },
    .{ .start = 0x711, .end = 0x711, .class = .extend },
    .{ .start = 0x730, .end = 0x74A, .class = .extend },
    .{ .start = 0x7A6, .end = 0x7B0, .class = .extend },
    .{ .start = 0x7EB, .end = 0x7F3, .class = .extend },
    .{ .start = 0x7FD, .end = 0x7FD, .class = .extend },
    .{ .start = 0x816, .end = 0x819, .class = .extend },
    .{ .start = 0x81B, .end = 0x823, .class = .extend },
    .{ .start = 0x825, .end = 0x827, .class = .extend },
    .{ .start = 0x829, .end = 0x82D, .class = .extend },
    .{ .start = 0x859, .end = 0x85B, .class = .extend },
    .{ .start = 0x890, .end = 0x891, .class = .prepend },
    .{ .start = 0x897, .end = 0x89F, .class = .extend },
    .{ .start = 0x8CA, .end = 0x8E1, .class = .extend },
    .{ .start = 0x8E2, .end = 0x8E2, .class = .prepend },
    .{ .start = 0x8E3, .end = 0x902, .class = .extend },
    .{ .start = 0x903, .end = 0x903, .class = .spacing_mark },
    .{ .start = 0x93A, .end = 0x93A, .class = .extend },
    .{ .start = 0x93B, .end = 0x93B, .class = .spacing_mark },
    .{ .start = 0x93C, .end = 0x93C, .class = .extend },
    .{ .start = 0x93E, .end = 0x940, .class = .spacing_mark },
    .{ .start = 0x941, .end = 0x948, .class = .extend },
    .{ .start = 0x949, .end = 0x94C, .class = .spacing_mark },
    .{ .start = 0x94D, .end = 0x94D, .class = .extend },
    .{ .start = 0x94E, .end = 0x94F, .class = .spacing_mark },
    .{ .start = 0x951, .end = 0x957, .class = .extend },
    .{ .start = 0x962, .end = 0x963, .class = .extend },
    .{ .start = 0x981, .end = 0x981, .class = .extend },
    .{ .start = 0x982, .end = 0x983, .class = .spacing_mark },
    .{ .start = 0x9BC, .end = 0x9BC, .class = .extend },
    .{ .start = 0x9BE, .end = 0x9BE, .class = .extend },
    .{ .start = 0x9BF, .end = 0x9C0, .class = .spacing_mark },
    .{ .start = 0x9C1, .end = 0x9C4, .class = .extend },
    .{ .start = 0x9C7, .end = 0x9C8, .class = .spacing_mark },
    .{ .start = 0x9CB, .end = 0x9CC, .class = .spacing_mark },
    .{ .start = 0x9CD, .end = 0x9CD, .class = .extend },
    .{ .start = 0x9D7, .end = 0x9D7, .class = .extend },
    .{ .start = 0x9E2, .end = 0x9E3, .class = .extend },
    .{ .start = 0x9FE, .end = 0x9FE, .class = .extend },
    .{ .start = 0xA01, .end = 0xA02, .class = .extend },
    .{ .start = 0xA03, .end = 0xA03, .class = .spacing_mark },
    .{ .start = 0xA3C, .end = 0xA3C, .class = .extend },
    .{ .start = 0xA3E, .end = 0xA40, .class = .spacing_mark },
    .{ .start = 0xA41, .end = 0xA42, .class = .extend },
    .{ .start = 0xA47, .end = 0xA48, .class = .extend },
    .{ .start = 0xA4B, .end = 0xA4D, .class = .extend },
    .{ .start = 0xA51, .end = 0xA51, .class = .extend },
    .{ .start = 0xA70, .end = 0xA71, .class = .extend },
    .{ .start = 0xA75, .end = 0xA75, .class = .extend },
    .{ .start = 0xA81, .end = 0xA82, .class = .extend },
    .{ .start = 0xA83, .end = 0xA83, .class = .spacing_mark },
    .{ .start = 0xABC, .end = 0xABC, .class = .extend },
    .{ .start = 0xABE, .end = 0xAC0, .class = .spacing_mark },
    .{ .start = 0xAC1, .end = 0xAC5, .class = .extend },
    .{ .start = 0xAC7, .end = 0xAC8, .class = .extend },
    .{ .start = 0xAC9, .end = 0xAC9, .class = .spacing_mark },
    .{ .start = 0xACB, .end = 0xACC, .class = .spacing_mark },
    .{ .start = 0xACD, .end = 0xACD, .class = .extend },
    .{ .start = 0xAE2, .end = 0xAE3, .class = .extend },
    .{ .start = 0xAFA, .end = 0xAFF, .class = .extend },
    .{ .start = 0xB01, .end = 0xB01, .class = .extend },
    .{ .start = 0xB02, .end = 0xB03, .class = .spacing_mark },
    .{ .start = 0xB3C, .end = 0xB3C, .class = .extend },
    .{ .start = 0xB3E, .end = 0xB3F, .class = .extend },
    .{ .start = 0xB40, .end = 0xB40, .class = .spacing_mark },
    .{ .start = 0xB41, .end = 0xB44, .class = .extend },
    .{ .start = 0xB47, .end = 0xB48, .class = .spacing_mark },
    .{ .start = 0xB4B, .end = 0xB4C, .class = .spacing_mark },
    .{ .start = 0xB4D, .end = 0xB4D, .class = .extend },
    .{ .start = 0xB53, .end = 0xB57, .class = .extend },
    .{ .start = 0xB62, .end = 0xB63, .class = .extend },
    .{ .start = 0xB82, .end = 0xB82, .class = .extend },
    .{ .start = 0xBBE, .end = 0xBBE, .class = .extend },
    .{ .start = 0xBBF, .end = 0xBBF, .class = .spacing_mark },
    .{ .start = 0xBC0, .end = 0xBC0, .class = .extend },
    .{ .start = 0xBC1, .end = 0xBC2, .class = .spacing_mark },
    .{ .start = 0xBC6, .end = 0xBC8, .class = .spacing_mark },
    .{ .start = 0xBCA, .end = 0xBCC, .class = .spacing_mark },
    .{ .start = 0xBCD, .end = 0xBCD, .class = .extend },
    .{ .start = 0xBD7, .end = 0xBD7, .class = .extend },
    .{ .start = 0xC00, .end = 0xC00, .class = .extend },
    .{ .start = 0xC01, .end = 0xC03, .class = .spacing_mark },
    .{ .start = 0xC04, .end = 0xC04, .class = .extend },
    .{ .start = 0xC3C, .end = 0xC3C, .class = .extend },
    .{ .start = 0xC3E, .end = 0xC40, .class = .extend },
    .{ .start = 0xC41, .end = 0xC44, .class = .spacing_mark },
    .{ .start = 0xC46, .end = 0xC48, .class = .extend },
    .{ .start = 0xC4A, .end = 0xC4D, .class = .extend },
    .{ .start = 0xC55, .end = 0xC56, .class = .extend },
    .{ .start = 0xC62, .end = 0xC63, .class = .extend },
    .{ .start = 0xC81, .end = 0xC81, .class = .extend },
    .{ .start = 0xC82, .end = 0xC83, .class = .spacing_mark },
    .{ .start = 0xCBC, .end = 0xCBC, .class = .extend },
    .{ .start = 0xCBE, .end = 0xCBE, .class = .spacing_mark },
    .{ .start = 0xCBF, .end = 0xCC0, .class = .extend },
    .{ .start = 0xCC1, .end = 0xCC1, .class = .spacing_mark },
    .{ .start = 0xCC2, .end = 0xCC2, .class = .extend },
    .{ .start = 0xCC3, .end = 0xCC4, .class = .spacing_mark },
    .{ .start = 0xCC6, .end = 0xCC8, .class = .extend },
    .{ .start = 0xCCA, .end = 0xCCD, .class = .extend },
    .{ .start = 0xCD5, .end = 0xCD6, .class = .extend },
    .{ .start = 0xCE2, .end = 0xCE3, .class = .extend },
    .{ .start = 0xCF3, .end = 0xCF3, .class = .spacing_mark },
    .{ .start = 0xD00, .end = 0xD01, .class = .extend },
    .{ .start = 0xD02, .end = 0xD03, .class = .spacing_mark },
    .{ .start = 0xD3B, .end = 0xD3C, .class = .extend },
    .{ .start = 0xD3E, .end = 0xD3E, .class = .extend },
    .{ .start = 0xD3F, .end = 0xD40, .class = .spacing_mark },
    .{ .start = 0xD41, .end = 0xD44, .class = .extend },
    .{ .start = 0xD46, .end = 0xD48, .class = .spacing_mark },
    .{ .start = 0xD4A, .end = 0xD4C, .class = .spacing_mark },
    .{ .start = 0xD4D, .end = 0xD4D, .class = .extend },
    .{ .start = 0xD4E, .end = 0xD4E, .class = .prepend },
    .{ .start = 0xD57, .end = 0xD57, .class = .extend },
    .{ .start = 0xD62, .end = 0xD63, .class = .extend },
    .{ .start = 0xD81, .end = 0xD81, .class = .extend },
    .{ .start = 0xD82, .end = 0xD83, .class = .spacing_mark },
    .{ .start = 0xDCA, .end = 0xDCA, .class = .extend },
    .{ .start = 0xDCF, .end = 0xDCF, .class = .extend },
    .{ .start = 0xDD0, .end = 0xDD1, .class = .spacing_mark },
    .{ .start = 0xDD2, .end = 0xDD4, .class = .extend },
    .{ .start = 0xDD6, .end = 0xDD6, .class = .extend },
    .{ .start = 0xDD8, .end = 0xDDE, .class = .spacing_mark },
    .{ .start = 0xDDF, .end = 0xDDF, .class = .extend },
    .{ .start = 0xDF2, .end = 0xDF3, .class = .spacing_mark },
    .{ .start = 0xE31, .end = 0xE31, .class = .extend },
    .{ .start = 0xE33, .end = 0xE33, .class = .spacing_mark },
    .{ .start = 0xE34, .end = 0xE3A, .class = .extend },
    .{ .start = 0xE47, .end = 0xE4E, .class = .extend },
    .{ .start = 0xEB1, .end = 0xEB1, .class = .extend },
    .{ .start = 0xEB3, .end = 0xEB3, .class = .spacing_mark },
    .{ .start = 0xEB4, .end = 0xEBC, .class = .extend },
    .{ .start = 0xEC8, .end = 0xECE, .class = .extend },
    .{ .start = 0xF18, .end = 0xF19, .class = .extend },
    .{ .start = 0xF35, .end = 0xF35, .class = .extend },
    .{ .start = 0xF37, .end = 0xF37, .class = .extend },
    .{ .start = 0xF39, .end = 0xF39, .class = .extend },
    .{ .start = 0xF3E, .end = 0xF3F, .class = .spacing_mark },
    .{ .start = 0xF71, .end = 0xF7E, .class = .extend },
    .{ .start = 0xF7F, .end = 0xF7F, .class = .spacing_mark },
    .{ .start = 0xF80, .end = 0xF84, .class = .extend },
    .{ .start = 0xF86, .end = 0xF87, .class = .extend },
    .{ .start = 0xF8D, .end = 0xF97, .class = .extend },
    .{ .start = 0xF99, .end = 0xFBC, .class = .extend },
    .{ .start = 0xFC6, .end = 0xFC6, .class = .extend },
    .{ .start = 0x102D, .end = 0x1030, .class = .extend },
    .{ .start = 0x1031, .end = 0x1031, .class = .spacing_mark },
    .{ .start = 0x1032, .end = 0x1037, .class = .extend },
    .{ .start = 0x1039, .end = 0x103A, .class = .extend },
    .{ .start = 0x103B, .end = 0x103C, .class = .spacing_mark },
    .{ .start = 0x103D, .end = 0x103E, .class = .extend },
    .{ .start = 0x1056, .end = 0x1057, .class = .spacing_mark },
    .{ .start = 0x1058, .end = 0x1059, .class = .extend },
    .{ .start = 0x105E, .end = 0x1060, .class = .extend },
    .{ .start = 0x1071, .end = 0x1074, .class = .extend },
    .{ .start = 0x1082, .end = 0x1082, .class = .extend },
    .{ .start = 0x1084, .end = 0x1084, .class = .spacing_mark },
    .{ .start = 0x1085, .end = 0x1086, .class = .extend },
    .{ .start = 0x108D, .end = 0x108D, .class = .extend },
    .{ .start = 0x109D, .end = 0x109D, .class = .extend },
    .{ .start = 0x1100, .end = 0x115F, .class = .l },
    .{ .start = 0x1160, .end = 0x11A7, .class = .v },
    .{ .start = 0x11A8, .end = 0x11FF, .class = .t },
    .{ .start = 0x135D, .end = 0x135F, .class = .extend },
    .{ .start = 0x1712, .end = 0x1715, .class = .extend },
    .{ .start = 0x1732, .end = 0x1734, .class = .extend },
    .{ .start = 0x1752, .end = 0x1753, .class = .extend },
    .{ .start = 0x1772, .end = 0x1773, .class = .extend },
    .{ .start = 0x17B4, .end = 0x17B5, .class = .extend },
    .{ .start = 0x17B6, .end = 0x17B6, .class = .spacing_mark },
    .{ .start = 0x17B7, .end = 0x17BD, .class = .extend },
    .{ .start = 0x17BE, .end = 0x17C5, .class = .spacing_mark },
    .{ .start = 0x17C6, .end = 0x17C6, .class = .extend },
    .{ .start = 0x17C7, .end = 0x17C8, .class = .spacing_mark },
    .{ .start = 0x17C9, .end = 0x17D3, .class = .extend },
    .{ .start = 0x17DD, .end = 0x17DD, .class = .extend },
    .{ .start = 0x180B, .end = 0x180D, .class = .extend },
    .{ .start = 0x180E, .end = 0x180E, .class = .control },
    .{ .start = 0x180F, .end = 0x180F, .class = .extend },
    .{ .start = 0x1885, .end = 0x1886, .class = .extend },
    .{ .start = 0x18A9, .end = 0x18A9, .class = .extend },
    .{ .start = 0x1920, .end = 0x1922, .class = .extend },
    .{ .start = 0x1923, .end = 0x1926, .class = .spacing_mark },
    .{ .start = 0x1927, .end = 0x1928, .class = .extend },
    .{ .start = 0x1929, .end = 0x192B, .class = .spacing_mark },
    .{ .start = 0x1930, .end = 0x1931, .class = .spacing_mark },
    .{ .start = 0x1932, .end = 0x1932, .class = .extend },
    .{ .start = 0x1933, .end = 0x1938, .class = .spacing_mark },
    .{ .start = 0x1939, .end = 0x193B, .class = .extend },
    .{ .start = 0x1A17, .end = 0x1A18, .class = .extend },
    .{ .start = 0x1A19, .end = 0x1A1A, .class = .spacing_mark },
    .{ .start = 0x1A1B, .end = 0x1A1B, .class = .extend },
    .{ .start = 0x1A55, .end = 0x1A55, .class = .spacing_mark },
    .{ .start = 0x1A56, .end = 0x1A56, .class = .extend },
    .{ .start = 0x1A57, .end = 0x1A57, .class = .spacing_mark },
    .{ .start = 0x1A58, .end = 0x1A5E, .class = .extend },
    .{ .start = 0x1A60, .end = 0x1A60, .class = .extend },
    .{ .start = 0x1A62, .end = 0x1A62, .class = .extend },
    .{ .start = 0x1A65, .end = 0x1A6C, .class = .extend },
    .{ .start = 0x1A6D, .end = 0x1A72, .class = .spacing_mark },
    .{ .start = 0x1A73, .end = 0x1A7C, .class = .extend },
    .{ .start = 0x1A7F, .end = 0x1A7F, .class = .extend },
    .{ .start = 0x1AB0, .end = 0x1AF0, .class = .extend },
    .{ .start = 0x1B00, .end = 0x1B03, .class = .extend },
    .{ .start = 0x1B04, .end = 0x1B04, .class = .spacing_mark },
    .{ .start = 0x1B34, .end = 0x1B3D, .class = .extend },
    .{ .start = 0x1B3E, .end = 0x1B41, .class = .spacing_mark },
    .{ .start = 0x1B42, .end = 0x1B44, .class = .extend },
    .{ .start = 0x1B6B, .end = 0x1B73, .class = .extend },
    .{ .start = 0x1B80, .end = 0x1B81, .class = .extend },
    .{ .start = 0x1B82, .end = 0x1B82, .class = .spacing_mark },
    .{ .start = 0x1BA1, .end = 0x1BA1, .class = .spacing_mark },
    .{ .start = 0x1BA2, .end = 0x1BA5, .class = .extend },
    .{ .start = 0x1BA6, .end = 0x1BA7, .class = .spacing_mark },
    .{ .start = 0x1BA8, .end = 0x1BAD, .class = .extend },
    .{ .start = 0x1BE6, .end = 0x1BE6, .class = .extend },
    .{ .start = 0x1BE7, .end = 0x1BE7, .class = .spacing_mark },
    .{ .start = 0x1BE8, .end = 0x1BE9, .class = .extend },
    .{ .start = 0x1BEA, .end = 0x1BEC, .class = .spacing_mark },
    .{ .start = 0x1BED, .end = 0x1BED, .class = .extend },
    .{ .start = 0x1BEE, .end = 0x1BEE, .class = .spacing_mark },
    .{ .start = 0x1BEF, .end = 0x1BF3, .class = .extend },
    .{ .start = 0x1C24, .end = 0x1C2B, .class = .spacing_mark },
    .{ .start = 0x1C2C, .end = 0x1C33, .class = .extend },
    .{ .start = 0x1C34, .end = 0x1C35, .class = .spacing_mark },
    .{ .start = 0x1C36, .end = 0x1C37, .class = .extend },
    .{ .start = 0x1CD0, .end = 0x1CD2, .class = .extend },
    .{ .start = 0x1CD4, .end = 0x1CE0, .class = .extend },
    .{ .start = 0x1CE1, .end = 0x1CE1, .class = .spacing_mark },
    .{ .start = 0x1CE2, .end = 0x1CE8, .class = .extend },
    .{ .start = 0x1CED, .end = 0x1CED, .class = .extend },
    .{ .start = 0x1CF4, .end = 0x1CF4, .class = .extend },
    .{ .start = 0x1CF7, .end = 0x1CF7, .class = .spacing_mark },
    .{ .start = 0x1CF8, .end = 0x1CF9, .class = .extend },
    .{ .start = 0x1DC0, .end = 0x1DFF, .class = .extend },
    .{ .start = 0x200B, .end = 0x200B, .class = .control },
    .{ .start = 0x200C, .end = 0x200C, .class = .extend },
    .{ .start = 0x200D, .end = 0x200D, .class = .zwj },
    .{ .start = 0x200E, .end = 0x200F, .class = .control },
    .{ .start = 0x2028, .end = 0x202E, .class = .control },
    .{ .start = 0x2060, .end = 0x206F, .class = .control },
    .{ .start = 0x20D0, .end = 0x20F0, .class = .extend },
    .{ .start = 0x2CEF, .end = 0x2CF1, .class = .extend },
    .{ .start = 0x2D7F, .end = 0x2D7F, .class = .extend },
    .{ .start = 0x2DE0, .end = 0x2DFF, .class = .extend },
    .{ .start = 0x302A, .end = 0x302F, .class = .extend },
    .{ .start = 0x3099, .end = 0x309A, .class = .extend },
    .{ .start = 0xA66F, .end = 0xA672, .class = .extend },
    .{ .start = 0xA674, .end = 0xA67D, .class = .extend },
    .{ .start = 0xA69E, .end = 0xA69F, .class = .extend },
    .{ .start = 0xA6F0, .end = 0xA6F1, .class = .extend },
    .{ .start = 0xA802, .end = 0xA802, .class = .extend },
    .{ .start = 0xA806, .end = 0xA806, .class = .extend },
    .{ .start = 0xA80B, .end = 0xA80B, .class = .extend },
    .{ .start = 0xA823, .end = 0xA824, .class = .spacing_mark },
    .{ .start = 0xA825, .end = 0xA826, .class = .extend },
    .{ .start = 0xA827, .end = 0xA827, .class = .spacing_mark },
    .{ .start = 0xA82C, .end = 0xA82C, .class = .extend },
    .{ .start = 0xA880, .end = 0xA881, .class = .spacing_mark },
    .{ .start = 0xA8B4, .end = 0xA8C3, .class = .spacing_mark },
    .{ .start = 0xA8C4, .end = 0xA8C5, .class = .extend },
    .{ .start = 0xA8E0, .end = 0xA8F1, .class = .extend },
    .{ .start = 0xA8FF, .end = 0xA8FF, .class = .extend },
    .{ .start = 0xA926, .end = 0xA92D, .class = .extend },
    .{ .start = 0xA947, .end = 0xA951, .class = .extend },
    .{ .start = 0xA952, .end = 0xA952, .class = .spacing_mark },
    .{ .start = 0xA953, .end = 0xA953, .class = .extend },
    .{ .start = 0xA960, .end = 0xA97C, .class = .l },
    .{ .start = 0xA980, .end = 0xA982, .class = .extend },
    .{ .start = 0xA983, .end = 0xA983, .class = .spacing_mark },
    .{ .start = 0xA9B3, .end = 0xA9B3, .class = .extend },
    .{ .start = 0xA9B4, .end = 0xA9B5, .class = .spacing_mark },
    .{ .start = 0xA9B6, .end = 0xA9B9, .class = .extend },
    .{ .start = 0xA9BA, .end = 0xA9BB, .class = .spacing_mark },
    .{ .start = 0xA9BC, .end = 0xA9BD, .class = .extend },
    .{ .start = 0xA9BE, .end = 0xA9BF, .class = .spacing_mark },
    .{ .start = 0xA9C0, .end = 0xA9C0, .class = .extend },
    .{ .start = 0xA9E5, .end = 0xA9E5, .class = .extend },
    .{ .start = 0xAA29, .end = 0xAA2E, .class = .extend },
    .{ .start = 0xAA2F, .end = 0xAA30, .class = .spacing_mark },
    .{ .start = 0xAA31, .end = 0xAA32, .class = .extend },
    .{ .start = 0xAA33, .end = 0xAA34, .class = .spacing_mark },
    .{ .start = 0xAA35, .end = 0xAA36, .class = .extend },
    .{ .start = 0xAA43, .end = 0xAA43, .class = .extend },
    .{ .start = 0xAA4C, .end = 0xAA4C, .class = .extend },
    .{ .start = 0xAA4D, .end = 0xAA4D, .class = .spacing_mark },
    .{ .start = 0xAA7C, .end = 0xAA7C, .class = .extend },
    .{ .start = 0xAAB0, .end = 0xAAB0, .class = .extend },
    .{ .start = 0xAAB2, .end = 0xAAB4, .class = .extend },
    .{ .start = 0xAAB7, .end = 0xAAB8, .class = .extend },
    .{ .start = 0xAABE, .end = 0xAABF, .class = .extend },
    .{ .start = 0xAAC1, .end = 0xAAC1, .class = .extend },
    .{ .start = 0xAAEB, .end = 0xAAEB, .class = .spacing_mark },
    .{ .start = 0xAAEC, .end = 0xAAED, .class = .extend },
    .{ .start = 0xAAEE, .end = 0xAAEF, .class = .spacing_mark },
    .{ .start = 0xAAF5, .end = 0xAAF5, .class = .spacing_mark },
    .{ .start = 0xAAF6, .end = 0xAAF6, .class = .extend },
    .{ .start = 0xABE3, .end = 0xABE4, .class = .spacing_mark },
    .{ .start = 0xABE5, .end = 0xABE5, .class = .extend },
    .{ .start = 0xABE6, .end = 0xABE7, .class = .spacing_mark },
    .{ .start = 0xABE8, .end = 0xABE8, .class = .extend },
    .{ .start = 0xABE9, .end = 0xABEA, .class = .spacing_mark },
    .{ .start = 0xABEC, .end = 0xABEC, .class = .spacing_mark },
    .{ .start = 0xABED, .end = 0xABED, .class = .extend },
    .{ .start = 0xD7B0, .end = 0xD7C6, .class = .v },
    .{ .start = 0xD7CB, .end = 0xD7FB, .class = .t },
    .{ .start = 0xFB1E, .end = 0xFB1E, .class = .extend },
    .{ .start = 0xFE00, .end = 0xFE0F, .class = .extend },
    .{ .start = 0xFE20, .end = 0xFE2F, .class = .extend },
    .{ .start = 0xFEFF, .end = 0xFEFF, .class = .control },
    .{ .start = 0xFF9E, .end = 0xFF9F, .class = .extend },
    .{ .start = 0xFFF0, .end = 0xFFFB, .class = .control },
    .{ .start = 0x101FD, .end = 0x101FD, .class = .extend },
    .{ .start = 0x102E0, .end = 0x102E0, .class = .extend },
    .{ .start = 0x10376, .end = 0x1037A, .class = .extend },
    .{ .start = 0x10A01, .end = 0x10A03, .class = .extend },
    .{ .start = 0x10A05, .end = 0x10A06, .class = .extend },
    .{ .start = 0x10A0C, .end = 0x10A0F, .class = .extend },
    .{ .start = 0x10A38, .end = 0x10A3A, .class = .extend },
    .{ .start = 0x10A3F, .end = 0x10A3F, .class = .extend },
    .{ .start = 0x10AE5, .end = 0x10AE6, .class = .extend },
    .{ .start = 0x10D24, .end = 0x10D27, .class = .extend },
    .{ .start = 0x10D69, .end = 0x10D6D, .class = .extend },
    .{ .start = 0x10EAB, .end = 0x10EAC, .class = .extend },
    .{ .start = 0x10ECB, .end = 0x10ECF, .class = .extend },
    .{ .start = 0x10EF0, .end = 0x10EFF, .class = .extend },
    .{ .start = 0x10F46, .end = 0x10F50, .class = .extend },
    .{ .start = 0x10F82, .end = 0x10F85, .class = .extend },
    .{ .start = 0x11000, .end = 0x11000, .class = .spacing_mark },
    .{ .start = 0x11001, .end = 0x11001, .class = .extend },
    .{ .start = 0x11002, .end = 0x11002, .class = .spacing_mark },
    .{ .start = 0x11038, .end = 0x11046, .class = .extend },
    .{ .start = 0x11070, .end = 0x11070, .class = .extend },
    .{ .start = 0x11073, .end = 0x11074, .class = .extend },
    .{ .start = 0x1107F, .end = 0x11081, .class = .extend },
    .{ .start = 0x11082, .end = 0x11082, .class = .spacing_mark },
    .{ .start = 0x110B0, .end = 0x110B2, .class = .spacing_mark },
    .{ .start = 0x110B3, .end = 0x110B6, .class = .extend },
    .{ .start = 0x110B7, .end = 0x110B8, .class = .spacing_mark },
    .{ .start = 0x110B9, .end = 0x110BA, .class = .extend },
    .{ .start = 0x110BD, .end = 0x110BD, .class = .prepend },
    .{ .start = 0x110C2, .end = 0x110C2, .class = .extend },
    .{ .start = 0x110CD, .end = 0x110CD, .class = .prepend },
    .{ .start = 0x11100, .end = 0x11102, .class = .extend },
    .{ .start = 0x11127, .end = 0x1112B, .class = .extend },
    .{ .start = 0x1112C, .end = 0x1112C, .class = .spacing_mark },
    .{ .start = 0x1112D, .end = 0x11134, .class = .extend },
    .{ .start = 0x11145, .end = 0x11146, .class = .spacing_mark },
    .{ .start = 0x11173, .end = 0x11173, .class = .extend },
    .{ .start = 0x11180, .end = 0x11181, .class = .extend },
    .{ .start = 0x11182, .end = 0x11182, .class = .spacing_mark },
    .{ .start = 0x111B3, .end = 0x111B5, .class = .spacing_mark },
    .{ .start = 0x111B6, .end = 0x111BE, .class = .extend },
    .{ .start = 0x111BF, .end = 0x111BF, .class = .spacing_mark },
    .{ .start = 0x111C0, .end = 0x111C0, .class = .extend },
    .{ .start = 0x111C2, .end = 0x111C3, .class = .prepend },
    .{ .start = 0x111C9, .end = 0x111CC, .class = .extend },
    .{ .start = 0x111CE, .end = 0x111CE, .class = .spacing_mark },
    .{ .start = 0x111CF, .end = 0x111CF, .class = .extend },
    .{ .start = 0x1122C, .end = 0x1122E, .class = .spacing_mark },
    .{ .start = 0x1122F, .end = 0x11231, .class = .extend },
    .{ .start = 0x11232, .end = 0x11233, .class = .spacing_mark },
    .{ .start = 0x11234, .end = 0x11237, .class = .extend },
    .{ .start = 0x1123E, .end = 0x1123E, .class = .extend },
    .{ .start = 0x11241, .end = 0x11241, .class = .extend },
    .{ .start = 0x112DF, .end = 0x112DF, .class = .extend },
    .{ .start = 0x112E0, .end = 0x112E2, .class = .spacing_mark },
    .{ .start = 0x112E3, .end = 0x112EA, .class = .extend },
    .{ .start = 0x11300, .end = 0x11301, .class = .extend },
    .{ .start = 0x11302, .end = 0x11303, .class = .spacing_mark },
    .{ .start = 0x1133B, .end = 0x1133C, .class = .extend },
    .{ .start = 0x1133E, .end = 0x1133E, .class = .extend },
    .{ .start = 0x1133F, .end = 0x1133F, .class = .spacing_mark },
    .{ .start = 0x11340, .end = 0x11340, .class = .extend },
    .{ .start = 0x11341, .end = 0x11344, .class = .spacing_mark },
    .{ .start = 0x11347, .end = 0x11348, .class = .spacing_mark },
    .{ .start = 0x1134B, .end = 0x1134C, .class = .spacing_mark },
    .{ .start = 0x1134D, .end = 0x1134D, .class = .extend },
    .{ .start = 0x11357, .end = 0x11357, .class = .extend },
    .{ .start = 0x11362, .end = 0x11363, .class = .spacing_mark },
    .{ .start = 0x11366, .end = 0x1136C, .class = .extend },
    .{ .start = 0x11370, .end = 0x11374, .class = .extend },
    .{ .start = 0x113B8, .end = 0x113B8, .class = .extend },
    .{ .start = 0x113B9, .end = 0x113BA, .class = .spacing_mark },
    .{ .start = 0x113BB, .end = 0x113C0, .class = .extend },
    .{ .start = 0x113C2, .end = 0x113C2, .class = .extend },
    .{ .start = 0x113C5, .end = 0x113C5, .class = .extend },
    .{ .start = 0x113C7, .end = 0x113C9, .class = .extend },
    .{ .start = 0x113CA, .end = 0x113CA, .class = .spacing_mark },
    .{ .start = 0x113CC, .end = 0x113CD, .class = .spacing_mark },
    .{ .start = 0x113CE, .end = 0x113D0, .class = .extend },
    .{ .start = 0x113D1, .end = 0x113D1, .class = .prepend },
    .{ .start = 0x113D2, .end = 0x113D2, .class = .extend },
    .{ .start = 0x113E1, .end = 0x113E2, .class = .extend },
    .{ .start = 0x11435, .end = 0x11437, .class = .spacing_mark },
    .{ .start = 0x11438, .end = 0x1143F, .class = .extend },
    .{ .start = 0x11440, .end = 0x11441, .class = .spacing_mark },
    .{ .start = 0x11442, .end = 0x11444, .class = .extend },
    .{ .start = 0x11445, .end = 0x11445, .class = .spacing_mark },
    .{ .start = 0x11446, .end = 0x11446, .class = .extend },
    .{ .start = 0x1145E, .end = 0x1145E, .class = .extend },
    .{ .start = 0x114B0, .end = 0x114B0, .class = .extend },
    .{ .start = 0x114B1, .end = 0x114B2, .class = .spacing_mark },
    .{ .start = 0x114B3, .end = 0x114B8, .class = .extend },
    .{ .start = 0x114B9, .end = 0x114B9, .class = .spacing_mark },
    .{ .start = 0x114BA, .end = 0x114BA, .class = .extend },
    .{ .start = 0x114BB, .end = 0x114BC, .class = .spacing_mark },
    .{ .start = 0x114BD, .end = 0x114BD, .class = .extend },
    .{ .start = 0x114BE, .end = 0x114BE, .class = .spacing_mark },
    .{ .start = 0x114BF, .end = 0x114C0, .class = .extend },
    .{ .start = 0x114C1, .end = 0x114C1, .class = .spacing_mark },
    .{ .start = 0x114C2, .end = 0x114C3, .class = .extend },
    .{ .start = 0x115AF, .end = 0x115AF, .class = .extend },
    .{ .start = 0x115B0, .end = 0x115B1, .class = .spacing_mark },
    .{ .start = 0x115B2, .end = 0x115B5, .class = .extend },
    .{ .start = 0x115B8, .end = 0x115BB, .class = .spacing_mark },
    .{ .start = 0x115BC, .end = 0x115BD, .class = .extend },
    .{ .start = 0x115BE, .end = 0x115BE, .class = .spacing_mark },
    .{ .start = 0x115BF, .end = 0x115C0, .class = .extend },
    .{ .start = 0x115DC, .end = 0x115DD, .class = .extend },
    .{ .start = 0x11630, .end = 0x11632, .class = .spacing_mark },
    .{ .start = 0x11633, .end = 0x1163A, .class = .extend },
    .{ .start = 0x1163B, .end = 0x1163C, .class = .spacing_mark },
    .{ .start = 0x1163D, .end = 0x1163D, .class = .extend },
    .{ .start = 0x1163E, .end = 0x1163E, .class = .spacing_mark },
    .{ .start = 0x1163F, .end = 0x11640, .class = .extend },
    .{ .start = 0x116AB, .end = 0x116AB, .class = .extend },
    .{ .start = 0x116AC, .end = 0x116AC, .class = .spacing_mark },
    .{ .start = 0x116AD, .end = 0x116AD, .class = .extend },
    .{ .start = 0x116AE, .end = 0x116AF, .class = .spacing_mark },
    .{ .start = 0x116B0, .end = 0x116B7, .class = .extend },
    .{ .start = 0x1171D, .end = 0x1171D, .class = .extend },
    .{ .start = 0x1171E, .end = 0x1171E, .class = .spacing_mark },
    .{ .start = 0x1171F, .end = 0x1171F, .class = .extend },
    .{ .start = 0x11722, .end = 0x11725, .class = .extend },
    .{ .start = 0x11726, .end = 0x11726, .class = .spacing_mark },
    .{ .start = 0x11727, .end = 0x1172B, .class = .extend },
    .{ .start = 0x1182C, .end = 0x1182E, .class = .spacing_mark },
    .{ .start = 0x1182F, .end = 0x11837, .class = .extend },
    .{ .start = 0x11838, .end = 0x11838, .class = .spacing_mark },
    .{ .start = 0x11839, .end = 0x1183A, .class = .extend },
    .{ .start = 0x11930, .end = 0x11930, .class = .extend },
    .{ .start = 0x11931, .end = 0x11935, .class = .spacing_mark },
    .{ .start = 0x11937, .end = 0x11938, .class = .spacing_mark },
    .{ .start = 0x1193B, .end = 0x1193E, .class = .extend },
    .{ .start = 0x1193F, .end = 0x1193F, .class = .prepend },
    .{ .start = 0x11940, .end = 0x11940, .class = .spacing_mark },
    .{ .start = 0x11941, .end = 0x11941, .class = .prepend },
    .{ .start = 0x11942, .end = 0x11942, .class = .spacing_mark },
    .{ .start = 0x11943, .end = 0x11943, .class = .extend },
    .{ .start = 0x119D1, .end = 0x119D3, .class = .spacing_mark },
    .{ .start = 0x119D4, .end = 0x119D7, .class = .extend },
    .{ .start = 0x119DA, .end = 0x119DB, .class = .extend },
    .{ .start = 0x119DC, .end = 0x119DF, .class = .spacing_mark },
    .{ .start = 0x119E0, .end = 0x119E0, .class = .extend },
    .{ .start = 0x119E4, .end = 0x119E4, .class = .spacing_mark },
    .{ .start = 0x11A01, .end = 0x11A0A, .class = .extend },
    .{ .start = 0x11A33, .end = 0x11A38, .class = .extend },
    .{ .start = 0x11A39, .end = 0x11A39, .class = .spacing_mark },
    .{ .start = 0x11A3B, .end = 0x11A3E, .class = .extend },
    .{ .start = 0x11A47, .end = 0x11A47, .class = .extend },
    .{ .start = 0x11A51, .end = 0x11A56, .class = .extend },
    .{ .start = 0x11A57, .end = 0x11A58, .class = .spacing_mark },
    .{ .start = 0x11A59, .end = 0x11A5B, .class = .extend },
    .{ .start = 0x11A84, .end = 0x11A89, .class = .prepend },
    .{ .start = 0x11A8A, .end = 0x11A96, .class = .extend },
    .{ .start = 0x11A97, .end = 0x11A97, .class = .spacing_mark },
    .{ .start = 0x11A98, .end = 0x11A99, .class = .extend },
    .{ .start = 0x11B60, .end = 0x11B60, .class = .extend },
    .{ .start = 0x11B61, .end = 0x11B61, .class = .spacing_mark },
    .{ .start = 0x11B62, .end = 0x11B64, .class = .extend },
    .{ .start = 0x11B65, .end = 0x11B65, .class = .spacing_mark },
    .{ .start = 0x11B66, .end = 0x11B66, .class = .extend },
    .{ .start = 0x11B67, .end = 0x11B67, .class = .spacing_mark },
    .{ .start = 0x11C2F, .end = 0x11C2F, .class = .spacing_mark },
    .{ .start = 0x11C30, .end = 0x11C36, .class = .extend },
    .{ .start = 0x11C38, .end = 0x11C3D, .class = .extend },
    .{ .start = 0x11C3E, .end = 0x11C3E, .class = .spacing_mark },
    .{ .start = 0x11C3F, .end = 0x11C3F, .class = .extend },
    .{ .start = 0x11C92, .end = 0x11CA7, .class = .extend },
    .{ .start = 0x11CA9, .end = 0x11CA9, .class = .spacing_mark },
    .{ .start = 0x11CAA, .end = 0x11CB0, .class = .extend },
    .{ .start = 0x11CB1, .end = 0x11CB1, .class = .spacing_mark },
    .{ .start = 0x11CB2, .end = 0x11CB3, .class = .extend },
    .{ .start = 0x11CB4, .end = 0x11CB4, .class = .spacing_mark },
    .{ .start = 0x11CB5, .end = 0x11CB6, .class = .extend },
    .{ .start = 0x11D31, .end = 0x11D36, .class = .extend },
    .{ .start = 0x11D3A, .end = 0x11D3A, .class = .extend },
    .{ .start = 0x11D3C, .end = 0x11D3D, .class = .extend },
    .{ .start = 0x11D3F, .end = 0x11D45, .class = .extend },
    .{ .start = 0x11D46, .end = 0x11D46, .class = .prepend },
    .{ .start = 0x11D47, .end = 0x11D47, .class = .extend },
    .{ .start = 0x11D8A, .end = 0x11D8E, .class = .spacing_mark },
    .{ .start = 0x11D90, .end = 0x11D91, .class = .extend },
    .{ .start = 0x11D93, .end = 0x11D94, .class = .spacing_mark },
    .{ .start = 0x11D95, .end = 0x11D95, .class = .extend },
    .{ .start = 0x11D96, .end = 0x11D96, .class = .spacing_mark },
    .{ .start = 0x11D97, .end = 0x11D97, .class = .extend },
    .{ .start = 0x11DF0, .end = 0x11DF0, .class = .extend },
    .{ .start = 0x11EF3, .end = 0x11EF4, .class = .extend },
    .{ .start = 0x11EF5, .end = 0x11EF6, .class = .spacing_mark },
    .{ .start = 0x11F00, .end = 0x11F01, .class = .extend },
    .{ .start = 0x11F02, .end = 0x11F02, .class = .prepend },
    .{ .start = 0x11F03, .end = 0x11F03, .class = .spacing_mark },
    .{ .start = 0x11F34, .end = 0x11F35, .class = .spacing_mark },
    .{ .start = 0x11F36, .end = 0x11F3A, .class = .extend },
    .{ .start = 0x11F3E, .end = 0x11F3F, .class = .spacing_mark },
    .{ .start = 0x11F40, .end = 0x11F42, .class = .extend },
    .{ .start = 0x11F5A, .end = 0x11F5A, .class = .extend },
    .{ .start = 0x13430, .end = 0x1343F, .class = .control },
    .{ .start = 0x13440, .end = 0x13440, .class = .extend },
    .{ .start = 0x13447, .end = 0x13455, .class = .extend },
    .{ .start = 0x1611E, .end = 0x16129, .class = .extend },
    .{ .start = 0x1612A, .end = 0x1612C, .class = .spacing_mark },
    .{ .start = 0x1612D, .end = 0x1612F, .class = .extend },
    .{ .start = 0x16AF0, .end = 0x16AF4, .class = .extend },
    .{ .start = 0x16B30, .end = 0x16B36, .class = .extend },
    .{ .start = 0x16D63, .end = 0x16D63, .class = .v },
    .{ .start = 0x16D67, .end = 0x16D6A, .class = .v },
    .{ .start = 0x16F4F, .end = 0x16F4F, .class = .extend },
    .{ .start = 0x16F51, .end = 0x16F87, .class = .spacing_mark },
    .{ .start = 0x16F8F, .end = 0x16F92, .class = .extend },
    .{ .start = 0x16FE4, .end = 0x16FE4, .class = .extend },
    .{ .start = 0x16FF0, .end = 0x16FF1, .class = .extend },
    .{ .start = 0x1BC9D, .end = 0x1BC9E, .class = .extend },
    .{ .start = 0x1BCA0, .end = 0x1BCA3, .class = .control },
    .{ .start = 0x1CF00, .end = 0x1CF2D, .class = .extend },
    .{ .start = 0x1CF30, .end = 0x1CF46, .class = .extend },
    .{ .start = 0x1D127, .end = 0x1D128, .class = .extend },
    .{ .start = 0x1D165, .end = 0x1D169, .class = .extend },
    .{ .start = 0x1D16D, .end = 0x1D172, .class = .extend },
    .{ .start = 0x1D173, .end = 0x1D17A, .class = .control },
    .{ .start = 0x1D17B, .end = 0x1D182, .class = .extend },
    .{ .start = 0x1D185, .end = 0x1D18B, .class = .extend },
    .{ .start = 0x1D1AA, .end = 0x1D1AD, .class = .extend },
    .{ .start = 0x1D242, .end = 0x1D244, .class = .extend },
    .{ .start = 0x1D250, .end = 0x1D252, .class = .extend },
    .{ .start = 0x1D25B, .end = 0x1D25C, .class = .extend },
    .{ .start = 0x1D25F, .end = 0x1D25F, .class = .extend },
    .{ .start = 0x1D280, .end = 0x1D281, .class = .extend },
    .{ .start = 0x1DA00, .end = 0x1DA36, .class = .extend },
    .{ .start = 0x1DA3B, .end = 0x1DA6C, .class = .extend },
    .{ .start = 0x1DA75, .end = 0x1DA75, .class = .extend },
    .{ .start = 0x1DA84, .end = 0x1DA84, .class = .extend },
    .{ .start = 0x1DA9B, .end = 0x1DA9F, .class = .extend },
    .{ .start = 0x1DAA1, .end = 0x1DAAF, .class = .extend },
    .{ .start = 0x1E000, .end = 0x1E006, .class = .extend },
    .{ .start = 0x1E008, .end = 0x1E018, .class = .extend },
    .{ .start = 0x1E01B, .end = 0x1E021, .class = .extend },
    .{ .start = 0x1E023, .end = 0x1E024, .class = .extend },
    .{ .start = 0x1E026, .end = 0x1E02A, .class = .extend },
    .{ .start = 0x1E08F, .end = 0x1E08F, .class = .extend },
    .{ .start = 0x1E130, .end = 0x1E136, .class = .extend },
    .{ .start = 0x1E2AE, .end = 0x1E2AE, .class = .extend },
    .{ .start = 0x1E2EC, .end = 0x1E2EF, .class = .extend },
    .{ .start = 0x1E4EC, .end = 0x1E4EF, .class = .extend },
    .{ .start = 0x1E5EE, .end = 0x1E5EF, .class = .extend },
    .{ .start = 0x1E6E3, .end = 0x1E6E3, .class = .extend },
    .{ .start = 0x1E6E6, .end = 0x1E6E6, .class = .extend },
    .{ .start = 0x1E6EE, .end = 0x1E6EF, .class = .extend },
    .{ .start = 0x1E6F5, .end = 0x1E6F5, .class = .extend },
    .{ .start = 0x1E8D0, .end = 0x1E8D6, .class = .extend },
    .{ .start = 0x1E944, .end = 0x1E94A, .class = .extend },
    .{ .start = 0x1F1E6, .end = 0x1F1FF, .class = .ri },
    .{ .start = 0x1F3FB, .end = 0x1F3FF, .class = .extend },
    .{ .start = 0xE0000, .end = 0xE001F, .class = .control },
    .{ .start = 0xE0020, .end = 0xE007F, .class = .extend },
    .{ .start = 0xE0080, .end = 0xE00FF, .class = .control },
    .{ .start = 0xE0100, .end = 0xE01EF, .class = .extend },
    .{ .start = 0xE01F0, .end = 0xE0FFF, .class = .control },
};

const IncbRange = struct { start: u32, end: u32, class: Incb };
const incb_ranges = [_]IncbRange{
    .{ .start = 0x300, .end = 0x36F, .class = .extend },
    .{ .start = 0x483, .end = 0x489, .class = .extend },
    .{ .start = 0x591, .end = 0x5BD, .class = .extend },
    .{ .start = 0x5BF, .end = 0x5BF, .class = .extend },
    .{ .start = 0x5C1, .end = 0x5C2, .class = .extend },
    .{ .start = 0x5C4, .end = 0x5C5, .class = .extend },
    .{ .start = 0x5C7, .end = 0x5C9, .class = .extend },
    .{ .start = 0x610, .end = 0x61A, .class = .extend },
    .{ .start = 0x64B, .end = 0x65F, .class = .extend },
    .{ .start = 0x670, .end = 0x670, .class = .extend },
    .{ .start = 0x6D6, .end = 0x6DC, .class = .extend },
    .{ .start = 0x6DF, .end = 0x6E4, .class = .extend },
    .{ .start = 0x6E7, .end = 0x6E8, .class = .extend },
    .{ .start = 0x6EA, .end = 0x6ED, .class = .extend },
    .{ .start = 0x711, .end = 0x711, .class = .extend },
    .{ .start = 0x730, .end = 0x74A, .class = .extend },
    .{ .start = 0x7A6, .end = 0x7B0, .class = .extend },
    .{ .start = 0x7EB, .end = 0x7F3, .class = .extend },
    .{ .start = 0x7FD, .end = 0x7FD, .class = .extend },
    .{ .start = 0x816, .end = 0x819, .class = .extend },
    .{ .start = 0x81B, .end = 0x823, .class = .extend },
    .{ .start = 0x825, .end = 0x827, .class = .extend },
    .{ .start = 0x829, .end = 0x82D, .class = .extend },
    .{ .start = 0x859, .end = 0x85B, .class = .extend },
    .{ .start = 0x897, .end = 0x89F, .class = .extend },
    .{ .start = 0x8CA, .end = 0x8E1, .class = .extend },
    .{ .start = 0x8E3, .end = 0x902, .class = .extend },
    .{ .start = 0x915, .end = 0x939, .class = .consonant },
    .{ .start = 0x93A, .end = 0x93A, .class = .extend },
    .{ .start = 0x93C, .end = 0x93C, .class = .extend },
    .{ .start = 0x941, .end = 0x948, .class = .extend },
    .{ .start = 0x94D, .end = 0x94D, .class = .linker },
    .{ .start = 0x951, .end = 0x957, .class = .extend },
    .{ .start = 0x958, .end = 0x95F, .class = .consonant },
    .{ .start = 0x962, .end = 0x963, .class = .extend },
    .{ .start = 0x978, .end = 0x97F, .class = .consonant },
    .{ .start = 0x981, .end = 0x981, .class = .extend },
    .{ .start = 0x995, .end = 0x9A8, .class = .consonant },
    .{ .start = 0x9AA, .end = 0x9B0, .class = .consonant },
    .{ .start = 0x9B2, .end = 0x9B2, .class = .consonant },
    .{ .start = 0x9B6, .end = 0x9B9, .class = .consonant },
    .{ .start = 0x9BC, .end = 0x9BC, .class = .extend },
    .{ .start = 0x9BE, .end = 0x9BE, .class = .extend },
    .{ .start = 0x9C1, .end = 0x9C4, .class = .extend },
    .{ .start = 0x9CD, .end = 0x9CD, .class = .linker },
    .{ .start = 0x9D7, .end = 0x9D7, .class = .extend },
    .{ .start = 0x9DC, .end = 0x9DD, .class = .consonant },
    .{ .start = 0x9DF, .end = 0x9DF, .class = .consonant },
    .{ .start = 0x9E2, .end = 0x9E3, .class = .extend },
    .{ .start = 0x9F0, .end = 0x9F1, .class = .consonant },
    .{ .start = 0x9FE, .end = 0x9FE, .class = .extend },
    .{ .start = 0xA01, .end = 0xA02, .class = .extend },
    .{ .start = 0xA3C, .end = 0xA3C, .class = .extend },
    .{ .start = 0xA41, .end = 0xA42, .class = .extend },
    .{ .start = 0xA47, .end = 0xA48, .class = .extend },
    .{ .start = 0xA4B, .end = 0xA4D, .class = .extend },
    .{ .start = 0xA51, .end = 0xA51, .class = .extend },
    .{ .start = 0xA70, .end = 0xA71, .class = .extend },
    .{ .start = 0xA75, .end = 0xA75, .class = .extend },
    .{ .start = 0xA81, .end = 0xA82, .class = .extend },
    .{ .start = 0xA95, .end = 0xAA8, .class = .consonant },
    .{ .start = 0xAAA, .end = 0xAB0, .class = .consonant },
    .{ .start = 0xAB2, .end = 0xAB3, .class = .consonant },
    .{ .start = 0xAB5, .end = 0xAB9, .class = .consonant },
    .{ .start = 0xABC, .end = 0xABC, .class = .extend },
    .{ .start = 0xAC1, .end = 0xAC5, .class = .extend },
    .{ .start = 0xAC7, .end = 0xAC8, .class = .extend },
    .{ .start = 0xACD, .end = 0xACD, .class = .linker },
    .{ .start = 0xAE2, .end = 0xAE3, .class = .extend },
    .{ .start = 0xAF9, .end = 0xAF9, .class = .consonant },
    .{ .start = 0xAFA, .end = 0xAFF, .class = .extend },
    .{ .start = 0xB01, .end = 0xB01, .class = .extend },
    .{ .start = 0xB15, .end = 0xB28, .class = .consonant },
    .{ .start = 0xB2A, .end = 0xB30, .class = .consonant },
    .{ .start = 0xB32, .end = 0xB33, .class = .consonant },
    .{ .start = 0xB35, .end = 0xB39, .class = .consonant },
    .{ .start = 0xB3C, .end = 0xB3C, .class = .extend },
    .{ .start = 0xB3E, .end = 0xB3F, .class = .extend },
    .{ .start = 0xB41, .end = 0xB44, .class = .extend },
    .{ .start = 0xB4D, .end = 0xB4D, .class = .linker },
    .{ .start = 0xB53, .end = 0xB57, .class = .extend },
    .{ .start = 0xB5C, .end = 0xB5D, .class = .consonant },
    .{ .start = 0xB5F, .end = 0xB5F, .class = .consonant },
    .{ .start = 0xB62, .end = 0xB63, .class = .extend },
    .{ .start = 0xB71, .end = 0xB71, .class = .consonant },
    .{ .start = 0xB82, .end = 0xB82, .class = .extend },
    .{ .start = 0xBBE, .end = 0xBBE, .class = .extend },
    .{ .start = 0xBC0, .end = 0xBC0, .class = .extend },
    .{ .start = 0xBCD, .end = 0xBCD, .class = .extend },
    .{ .start = 0xBD7, .end = 0xBD7, .class = .extend },
    .{ .start = 0xC00, .end = 0xC00, .class = .extend },
    .{ .start = 0xC04, .end = 0xC04, .class = .extend },
    .{ .start = 0xC15, .end = 0xC28, .class = .consonant },
    .{ .start = 0xC2A, .end = 0xC39, .class = .consonant },
    .{ .start = 0xC3C, .end = 0xC3C, .class = .extend },
    .{ .start = 0xC3E, .end = 0xC40, .class = .extend },
    .{ .start = 0xC46, .end = 0xC48, .class = .extend },
    .{ .start = 0xC4A, .end = 0xC4C, .class = .extend },
    .{ .start = 0xC4D, .end = 0xC4D, .class = .linker },
    .{ .start = 0xC55, .end = 0xC56, .class = .extend },
    .{ .start = 0xC58, .end = 0xC5A, .class = .consonant },
    .{ .start = 0xC62, .end = 0xC63, .class = .extend },
    .{ .start = 0xC81, .end = 0xC81, .class = .extend },
    .{ .start = 0xCBC, .end = 0xCBC, .class = .extend },
    .{ .start = 0xCBF, .end = 0xCC0, .class = .extend },
    .{ .start = 0xCC2, .end = 0xCC2, .class = .extend },
    .{ .start = 0xCC6, .end = 0xCC8, .class = .extend },
    .{ .start = 0xCCA, .end = 0xCCD, .class = .extend },
    .{ .start = 0xCD5, .end = 0xCD6, .class = .extend },
    .{ .start = 0xCE2, .end = 0xCE3, .class = .extend },
    .{ .start = 0xD00, .end = 0xD01, .class = .extend },
    .{ .start = 0xD15, .end = 0xD3A, .class = .consonant },
    .{ .start = 0xD3B, .end = 0xD3C, .class = .extend },
    .{ .start = 0xD3E, .end = 0xD3E, .class = .extend },
    .{ .start = 0xD41, .end = 0xD44, .class = .extend },
    .{ .start = 0xD4D, .end = 0xD4D, .class = .linker },
    .{ .start = 0xD57, .end = 0xD57, .class = .extend },
    .{ .start = 0xD62, .end = 0xD63, .class = .extend },
    .{ .start = 0xD81, .end = 0xD81, .class = .extend },
    .{ .start = 0xDCA, .end = 0xDCA, .class = .extend },
    .{ .start = 0xDCF, .end = 0xDCF, .class = .extend },
    .{ .start = 0xDD2, .end = 0xDD4, .class = .extend },
    .{ .start = 0xDD6, .end = 0xDD6, .class = .extend },
    .{ .start = 0xDDF, .end = 0xDDF, .class = .extend },
    .{ .start = 0xE31, .end = 0xE31, .class = .extend },
    .{ .start = 0xE34, .end = 0xE3A, .class = .extend },
    .{ .start = 0xE47, .end = 0xE4E, .class = .extend },
    .{ .start = 0xEB1, .end = 0xEB1, .class = .extend },
    .{ .start = 0xEB4, .end = 0xEBC, .class = .extend },
    .{ .start = 0xEC8, .end = 0xECE, .class = .extend },
    .{ .start = 0xF18, .end = 0xF19, .class = .extend },
    .{ .start = 0xF35, .end = 0xF35, .class = .extend },
    .{ .start = 0xF37, .end = 0xF37, .class = .extend },
    .{ .start = 0xF39, .end = 0xF39, .class = .extend },
    .{ .start = 0xF71, .end = 0xF7E, .class = .extend },
    .{ .start = 0xF80, .end = 0xF84, .class = .extend },
    .{ .start = 0xF86, .end = 0xF87, .class = .extend },
    .{ .start = 0xF8D, .end = 0xF97, .class = .extend },
    .{ .start = 0xF99, .end = 0xFBC, .class = .extend },
    .{ .start = 0xFC6, .end = 0xFC6, .class = .extend },
    .{ .start = 0x1000, .end = 0x102A, .class = .consonant },
    .{ .start = 0x102D, .end = 0x1030, .class = .extend },
    .{ .start = 0x1032, .end = 0x1037, .class = .extend },
    .{ .start = 0x1039, .end = 0x1039, .class = .linker },
    .{ .start = 0x103A, .end = 0x103A, .class = .extend },
    .{ .start = 0x103D, .end = 0x103E, .class = .extend },
    .{ .start = 0x103F, .end = 0x103F, .class = .consonant },
    .{ .start = 0x1050, .end = 0x1055, .class = .consonant },
    .{ .start = 0x1058, .end = 0x1059, .class = .extend },
    .{ .start = 0x105A, .end = 0x105D, .class = .consonant },
    .{ .start = 0x105E, .end = 0x1060, .class = .extend },
    .{ .start = 0x1061, .end = 0x1061, .class = .consonant },
    .{ .start = 0x1065, .end = 0x1066, .class = .consonant },
    .{ .start = 0x106E, .end = 0x1070, .class = .consonant },
    .{ .start = 0x1071, .end = 0x1074, .class = .extend },
    .{ .start = 0x1075, .end = 0x1081, .class = .consonant },
    .{ .start = 0x1082, .end = 0x1082, .class = .extend },
    .{ .start = 0x1085, .end = 0x1086, .class = .extend },
    .{ .start = 0x108D, .end = 0x108D, .class = .extend },
    .{ .start = 0x108E, .end = 0x108E, .class = .consonant },
    .{ .start = 0x109D, .end = 0x109D, .class = .extend },
    .{ .start = 0x135D, .end = 0x135F, .class = .extend },
    .{ .start = 0x1712, .end = 0x1715, .class = .extend },
    .{ .start = 0x1732, .end = 0x1734, .class = .extend },
    .{ .start = 0x1752, .end = 0x1753, .class = .extend },
    .{ .start = 0x1772, .end = 0x1773, .class = .extend },
    .{ .start = 0x1780, .end = 0x17B3, .class = .consonant },
    .{ .start = 0x17B4, .end = 0x17B5, .class = .extend },
    .{ .start = 0x17B7, .end = 0x17BD, .class = .extend },
    .{ .start = 0x17C6, .end = 0x17C6, .class = .extend },
    .{ .start = 0x17C9, .end = 0x17D1, .class = .extend },
    .{ .start = 0x17D2, .end = 0x17D2, .class = .linker },
    .{ .start = 0x17D3, .end = 0x17D3, .class = .extend },
    .{ .start = 0x17DD, .end = 0x17DD, .class = .extend },
    .{ .start = 0x180B, .end = 0x180D, .class = .extend },
    .{ .start = 0x180F, .end = 0x180F, .class = .extend },
    .{ .start = 0x1885, .end = 0x1886, .class = .extend },
    .{ .start = 0x18A9, .end = 0x18A9, .class = .extend },
    .{ .start = 0x1920, .end = 0x1922, .class = .extend },
    .{ .start = 0x1927, .end = 0x1928, .class = .extend },
    .{ .start = 0x1932, .end = 0x1932, .class = .extend },
    .{ .start = 0x1939, .end = 0x193B, .class = .extend },
    .{ .start = 0x1A17, .end = 0x1A18, .class = .extend },
    .{ .start = 0x1A1B, .end = 0x1A1B, .class = .extend },
    .{ .start = 0x1A20, .end = 0x1A54, .class = .consonant },
    .{ .start = 0x1A56, .end = 0x1A56, .class = .extend },
    .{ .start = 0x1A58, .end = 0x1A5E, .class = .extend },
    .{ .start = 0x1A60, .end = 0x1A60, .class = .linker },
    .{ .start = 0x1A62, .end = 0x1A62, .class = .extend },
    .{ .start = 0x1A65, .end = 0x1A6C, .class = .extend },
    .{ .start = 0x1A73, .end = 0x1A7C, .class = .extend },
    .{ .start = 0x1A7F, .end = 0x1A7F, .class = .extend },
    .{ .start = 0x1AB0, .end = 0x1AF0, .class = .extend },
    .{ .start = 0x1B00, .end = 0x1B03, .class = .extend },
    .{ .start = 0x1B0B, .end = 0x1B0C, .class = .consonant },
    .{ .start = 0x1B13, .end = 0x1B33, .class = .consonant },
    .{ .start = 0x1B34, .end = 0x1B3D, .class = .extend },
    .{ .start = 0x1B42, .end = 0x1B43, .class = .extend },
    .{ .start = 0x1B44, .end = 0x1B44, .class = .linker },
    .{ .start = 0x1B45, .end = 0x1B4C, .class = .consonant },
    .{ .start = 0x1B6B, .end = 0x1B73, .class = .extend },
    .{ .start = 0x1B80, .end = 0x1B81, .class = .extend },
    .{ .start = 0x1B83, .end = 0x1BA0, .class = .consonant },
    .{ .start = 0x1BA2, .end = 0x1BA5, .class = .extend },
    .{ .start = 0x1BA8, .end = 0x1BAA, .class = .extend },
    .{ .start = 0x1BAB, .end = 0x1BAB, .class = .linker },
    .{ .start = 0x1BAC, .end = 0x1BAD, .class = .extend },
    .{ .start = 0x1BAE, .end = 0x1BAF, .class = .consonant },
    .{ .start = 0x1BBB, .end = 0x1BBD, .class = .consonant },
    .{ .start = 0x1BE6, .end = 0x1BE6, .class = .extend },
    .{ .start = 0x1BE8, .end = 0x1BE9, .class = .extend },
    .{ .start = 0x1BED, .end = 0x1BED, .class = .extend },
    .{ .start = 0x1BEF, .end = 0x1BF3, .class = .extend },
    .{ .start = 0x1C2C, .end = 0x1C33, .class = .extend },
    .{ .start = 0x1C36, .end = 0x1C37, .class = .extend },
    .{ .start = 0x1CD0, .end = 0x1CD2, .class = .extend },
    .{ .start = 0x1CD4, .end = 0x1CE0, .class = .extend },
    .{ .start = 0x1CE2, .end = 0x1CE8, .class = .extend },
    .{ .start = 0x1CED, .end = 0x1CED, .class = .extend },
    .{ .start = 0x1CF4, .end = 0x1CF4, .class = .extend },
    .{ .start = 0x1CF5, .end = 0x1CF6, .class = .linker },
    .{ .start = 0x1CF8, .end = 0x1CF9, .class = .extend },
    .{ .start = 0x1DC0, .end = 0x1DFF, .class = .extend },
    .{ .start = 0x200D, .end = 0x200D, .class = .extend },
    .{ .start = 0x20D0, .end = 0x20F0, .class = .extend },
    .{ .start = 0x2CEF, .end = 0x2CF1, .class = .extend },
    .{ .start = 0x2D7F, .end = 0x2D7F, .class = .extend },
    .{ .start = 0x2DE0, .end = 0x2DFF, .class = .extend },
    .{ .start = 0x302A, .end = 0x302F, .class = .extend },
    .{ .start = 0x3099, .end = 0x309A, .class = .extend },
    .{ .start = 0xA66F, .end = 0xA672, .class = .extend },
    .{ .start = 0xA674, .end = 0xA67D, .class = .extend },
    .{ .start = 0xA69E, .end = 0xA69F, .class = .extend },
    .{ .start = 0xA6F0, .end = 0xA6F1, .class = .extend },
    .{ .start = 0xA802, .end = 0xA802, .class = .extend },
    .{ .start = 0xA806, .end = 0xA806, .class = .extend },
    .{ .start = 0xA80B, .end = 0xA80B, .class = .extend },
    .{ .start = 0xA825, .end = 0xA826, .class = .extend },
    .{ .start = 0xA82C, .end = 0xA82C, .class = .extend },
    .{ .start = 0xA8C4, .end = 0xA8C5, .class = .extend },
    .{ .start = 0xA8E0, .end = 0xA8F1, .class = .extend },
    .{ .start = 0xA8FF, .end = 0xA8FF, .class = .extend },
    .{ .start = 0xA926, .end = 0xA92D, .class = .extend },
    .{ .start = 0xA947, .end = 0xA951, .class = .extend },
    .{ .start = 0xA953, .end = 0xA953, .class = .extend },
    .{ .start = 0xA980, .end = 0xA982, .class = .extend },
    .{ .start = 0xA989, .end = 0xA98B, .class = .consonant },
    .{ .start = 0xA98F, .end = 0xA9B2, .class = .consonant },
    .{ .start = 0xA9B3, .end = 0xA9B3, .class = .extend },
    .{ .start = 0xA9B6, .end = 0xA9B9, .class = .extend },
    .{ .start = 0xA9BC, .end = 0xA9BD, .class = .extend },
    .{ .start = 0xA9C0, .end = 0xA9C0, .class = .linker },
    .{ .start = 0xA9E0, .end = 0xA9E4, .class = .consonant },
    .{ .start = 0xA9E5, .end = 0xA9E5, .class = .extend },
    .{ .start = 0xA9E7, .end = 0xA9EF, .class = .consonant },
    .{ .start = 0xA9FA, .end = 0xA9FE, .class = .consonant },
    .{ .start = 0xAA29, .end = 0xAA2E, .class = .extend },
    .{ .start = 0xAA31, .end = 0xAA32, .class = .extend },
    .{ .start = 0xAA35, .end = 0xAA36, .class = .extend },
    .{ .start = 0xAA43, .end = 0xAA43, .class = .extend },
    .{ .start = 0xAA4C, .end = 0xAA4C, .class = .extend },
    .{ .start = 0xAA60, .end = 0xAA6F, .class = .consonant },
    .{ .start = 0xAA71, .end = 0xAA73, .class = .consonant },
    .{ .start = 0xAA7A, .end = 0xAA7A, .class = .consonant },
    .{ .start = 0xAA7C, .end = 0xAA7C, .class = .extend },
    .{ .start = 0xAA7E, .end = 0xAA7F, .class = .consonant },
    .{ .start = 0xAAB0, .end = 0xAAB0, .class = .extend },
    .{ .start = 0xAAB2, .end = 0xAAB4, .class = .extend },
    .{ .start = 0xAAB7, .end = 0xAAB8, .class = .extend },
    .{ .start = 0xAABE, .end = 0xAABF, .class = .extend },
    .{ .start = 0xAAC1, .end = 0xAAC1, .class = .extend },
    .{ .start = 0xAAE0, .end = 0xAAEA, .class = .consonant },
    .{ .start = 0xAAEC, .end = 0xAAED, .class = .extend },
    .{ .start = 0xAAF6, .end = 0xAAF6, .class = .linker },
    .{ .start = 0xABC0, .end = 0xABDA, .class = .consonant },
    .{ .start = 0xABE5, .end = 0xABE5, .class = .extend },
    .{ .start = 0xABE8, .end = 0xABE8, .class = .extend },
    .{ .start = 0xABED, .end = 0xABED, .class = .extend },
    .{ .start = 0xFB1E, .end = 0xFB1E, .class = .extend },
    .{ .start = 0xFE00, .end = 0xFE0F, .class = .extend },
    .{ .start = 0xFE20, .end = 0xFE2F, .class = .extend },
    .{ .start = 0xFF9E, .end = 0xFF9F, .class = .extend },
    .{ .start = 0x101FD, .end = 0x101FD, .class = .extend },
    .{ .start = 0x102E0, .end = 0x102E0, .class = .extend },
    .{ .start = 0x10376, .end = 0x1037A, .class = .extend },
    .{ .start = 0x10A00, .end = 0x10A00, .class = .consonant },
    .{ .start = 0x10A01, .end = 0x10A03, .class = .extend },
    .{ .start = 0x10A05, .end = 0x10A06, .class = .extend },
    .{ .start = 0x10A0C, .end = 0x10A0F, .class = .extend },
    .{ .start = 0x10A10, .end = 0x10A13, .class = .consonant },
    .{ .start = 0x10A15, .end = 0x10A17, .class = .consonant },
    .{ .start = 0x10A19, .end = 0x10A35, .class = .consonant },
    .{ .start = 0x10A38, .end = 0x10A3A, .class = .extend },
    .{ .start = 0x10A3F, .end = 0x10A3F, .class = .linker },
    .{ .start = 0x10AE5, .end = 0x10AE6, .class = .extend },
    .{ .start = 0x10D24, .end = 0x10D27, .class = .extend },
    .{ .start = 0x10D69, .end = 0x10D6D, .class = .extend },
    .{ .start = 0x10EAB, .end = 0x10EAC, .class = .extend },
    .{ .start = 0x10ECB, .end = 0x10ECF, .class = .extend },
    .{ .start = 0x10EF0, .end = 0x10EFF, .class = .extend },
    .{ .start = 0x10F46, .end = 0x10F50, .class = .extend },
    .{ .start = 0x10F82, .end = 0x10F85, .class = .extend },
    .{ .start = 0x11001, .end = 0x11001, .class = .extend },
    .{ .start = 0x11038, .end = 0x11046, .class = .extend },
    .{ .start = 0x11070, .end = 0x11070, .class = .extend },
    .{ .start = 0x11073, .end = 0x11074, .class = .extend },
    .{ .start = 0x1107F, .end = 0x11081, .class = .extend },
    .{ .start = 0x110B3, .end = 0x110B6, .class = .extend },
    .{ .start = 0x110B9, .end = 0x110BA, .class = .extend },
    .{ .start = 0x110C2, .end = 0x110C2, .class = .extend },
    .{ .start = 0x11100, .end = 0x11102, .class = .extend },
    .{ .start = 0x11103, .end = 0x11126, .class = .consonant },
    .{ .start = 0x11127, .end = 0x1112B, .class = .extend },
    .{ .start = 0x1112D, .end = 0x11132, .class = .extend },
    .{ .start = 0x11133, .end = 0x11133, .class = .linker },
    .{ .start = 0x11134, .end = 0x11134, .class = .extend },
    .{ .start = 0x11144, .end = 0x11144, .class = .consonant },
    .{ .start = 0x11147, .end = 0x11147, .class = .consonant },
    .{ .start = 0x11173, .end = 0x11173, .class = .extend },
    .{ .start = 0x11180, .end = 0x11181, .class = .extend },
    .{ .start = 0x111B6, .end = 0x111BE, .class = .extend },
    .{ .start = 0x111C0, .end = 0x111C0, .class = .extend },
    .{ .start = 0x111C9, .end = 0x111CC, .class = .extend },
    .{ .start = 0x111CF, .end = 0x111CF, .class = .extend },
    .{ .start = 0x1122F, .end = 0x11231, .class = .extend },
    .{ .start = 0x11234, .end = 0x11237, .class = .extend },
    .{ .start = 0x1123E, .end = 0x1123E, .class = .extend },
    .{ .start = 0x11241, .end = 0x11241, .class = .extend },
    .{ .start = 0x112DF, .end = 0x112DF, .class = .extend },
    .{ .start = 0x112E3, .end = 0x112EA, .class = .extend },
    .{ .start = 0x11300, .end = 0x11301, .class = .extend },
    .{ .start = 0x1133B, .end = 0x1133C, .class = .extend },
    .{ .start = 0x1133E, .end = 0x1133E, .class = .extend },
    .{ .start = 0x11340, .end = 0x11340, .class = .extend },
    .{ .start = 0x1134D, .end = 0x1134D, .class = .extend },
    .{ .start = 0x11357, .end = 0x11357, .class = .extend },
    .{ .start = 0x11366, .end = 0x1136C, .class = .extend },
    .{ .start = 0x11370, .end = 0x11374, .class = .extend },
    .{ .start = 0x11380, .end = 0x11389, .class = .consonant },
    .{ .start = 0x1138B, .end = 0x1138B, .class = .consonant },
    .{ .start = 0x1138E, .end = 0x1138E, .class = .consonant },
    .{ .start = 0x11390, .end = 0x113B5, .class = .consonant },
    .{ .start = 0x113B8, .end = 0x113B8, .class = .extend },
    .{ .start = 0x113BB, .end = 0x113C0, .class = .extend },
    .{ .start = 0x113C2, .end = 0x113C2, .class = .extend },
    .{ .start = 0x113C5, .end = 0x113C5, .class = .extend },
    .{ .start = 0x113C7, .end = 0x113C9, .class = .extend },
    .{ .start = 0x113CE, .end = 0x113CF, .class = .extend },
    .{ .start = 0x113D0, .end = 0x113D0, .class = .linker },
    .{ .start = 0x113D2, .end = 0x113D2, .class = .extend },
    .{ .start = 0x113E1, .end = 0x113E2, .class = .extend },
    .{ .start = 0x11438, .end = 0x1143F, .class = .extend },
    .{ .start = 0x11442, .end = 0x11444, .class = .extend },
    .{ .start = 0x11446, .end = 0x11446, .class = .extend },
    .{ .start = 0x1145E, .end = 0x1145E, .class = .extend },
    .{ .start = 0x114B0, .end = 0x114B0, .class = .extend },
    .{ .start = 0x114B3, .end = 0x114B8, .class = .extend },
    .{ .start = 0x114BA, .end = 0x114BA, .class = .extend },
    .{ .start = 0x114BD, .end = 0x114BD, .class = .extend },
    .{ .start = 0x114BF, .end = 0x114C0, .class = .extend },
    .{ .start = 0x114C2, .end = 0x114C3, .class = .extend },
    .{ .start = 0x115AF, .end = 0x115AF, .class = .extend },
    .{ .start = 0x115B2, .end = 0x115B5, .class = .extend },
    .{ .start = 0x115BC, .end = 0x115BD, .class = .extend },
    .{ .start = 0x115BF, .end = 0x115C0, .class = .extend },
    .{ .start = 0x115DC, .end = 0x115DD, .class = .extend },
    .{ .start = 0x11633, .end = 0x1163A, .class = .extend },
    .{ .start = 0x1163D, .end = 0x1163D, .class = .extend },
    .{ .start = 0x1163F, .end = 0x11640, .class = .extend },
    .{ .start = 0x116AB, .end = 0x116AB, .class = .extend },
    .{ .start = 0x116AD, .end = 0x116AD, .class = .extend },
    .{ .start = 0x116B0, .end = 0x116B7, .class = .extend },
    .{ .start = 0x1171D, .end = 0x1171D, .class = .extend },
    .{ .start = 0x1171F, .end = 0x1171F, .class = .extend },
    .{ .start = 0x11722, .end = 0x11725, .class = .extend },
    .{ .start = 0x11727, .end = 0x1172B, .class = .extend },
    .{ .start = 0x1182F, .end = 0x11837, .class = .extend },
    .{ .start = 0x11839, .end = 0x1183A, .class = .extend },
    .{ .start = 0x11900, .end = 0x11906, .class = .consonant },
    .{ .start = 0x11909, .end = 0x11909, .class = .consonant },
    .{ .start = 0x1190C, .end = 0x11913, .class = .consonant },
    .{ .start = 0x11915, .end = 0x11916, .class = .consonant },
    .{ .start = 0x11918, .end = 0x1192F, .class = .consonant },
    .{ .start = 0x11930, .end = 0x11930, .class = .extend },
    .{ .start = 0x1193B, .end = 0x1193D, .class = .extend },
    .{ .start = 0x1193E, .end = 0x1193E, .class = .linker },
    .{ .start = 0x11943, .end = 0x11943, .class = .extend },
    .{ .start = 0x119D4, .end = 0x119D7, .class = .extend },
    .{ .start = 0x119DA, .end = 0x119DB, .class = .extend },
    .{ .start = 0x119E0, .end = 0x119E0, .class = .extend },
    .{ .start = 0x11A00, .end = 0x11A00, .class = .consonant },
    .{ .start = 0x11A01, .end = 0x11A0A, .class = .extend },
    .{ .start = 0x11A0B, .end = 0x11A32, .class = .consonant },
    .{ .start = 0x11A33, .end = 0x11A38, .class = .extend },
    .{ .start = 0x11A3A, .end = 0x11A3A, .class = .linker },
    .{ .start = 0x11A3B, .end = 0x11A3E, .class = .extend },
    .{ .start = 0x11A47, .end = 0x11A47, .class = .linker },
    .{ .start = 0x11A50, .end = 0x11A50, .class = .consonant },
    .{ .start = 0x11A51, .end = 0x11A56, .class = .extend },
    .{ .start = 0x11A59, .end = 0x11A5B, .class = .extend },
    .{ .start = 0x11A5C, .end = 0x11A83, .class = .consonant },
    .{ .start = 0x11A8A, .end = 0x11A96, .class = .extend },
    .{ .start = 0x11A98, .end = 0x11A98, .class = .extend },
    .{ .start = 0x11A99, .end = 0x11A99, .class = .linker },
    .{ .start = 0x11B0A, .end = 0x11B0A, .class = .consonant },
    .{ .start = 0x11B60, .end = 0x11B60, .class = .extend },
    .{ .start = 0x11B62, .end = 0x11B64, .class = .extend },
    .{ .start = 0x11B66, .end = 0x11B66, .class = .extend },
    .{ .start = 0x11C30, .end = 0x11C36, .class = .extend },
    .{ .start = 0x11C38, .end = 0x11C3D, .class = .extend },
    .{ .start = 0x11C3F, .end = 0x11C3F, .class = .extend },
    .{ .start = 0x11C92, .end = 0x11CA7, .class = .extend },
    .{ .start = 0x11CAA, .end = 0x11CB0, .class = .extend },
    .{ .start = 0x11CB2, .end = 0x11CB3, .class = .extend },
    .{ .start = 0x11CB5, .end = 0x11CB6, .class = .extend },
    .{ .start = 0x11D31, .end = 0x11D36, .class = .extend },
    .{ .start = 0x11D3A, .end = 0x11D3A, .class = .extend },
    .{ .start = 0x11D3C, .end = 0x11D3D, .class = .extend },
    .{ .start = 0x11D3F, .end = 0x11D45, .class = .extend },
    .{ .start = 0x11D47, .end = 0x11D47, .class = .extend },
    .{ .start = 0x11D90, .end = 0x11D91, .class = .extend },
    .{ .start = 0x11D95, .end = 0x11D95, .class = .extend },
    .{ .start = 0x11D97, .end = 0x11D97, .class = .extend },
    .{ .start = 0x11DF0, .end = 0x11DF0, .class = .extend },
    .{ .start = 0x11DF1, .end = 0x11DF1, .class = .consonant },
    .{ .start = 0x11EF3, .end = 0x11EF4, .class = .extend },
    .{ .start = 0x11F00, .end = 0x11F01, .class = .extend },
    .{ .start = 0x11F04, .end = 0x11F10, .class = .consonant },
    .{ .start = 0x11F12, .end = 0x11F33, .class = .consonant },
    .{ .start = 0x11F36, .end = 0x11F3A, .class = .extend },
    .{ .start = 0x11F40, .end = 0x11F41, .class = .extend },
    .{ .start = 0x11F42, .end = 0x11F42, .class = .linker },
    .{ .start = 0x11F5A, .end = 0x11F5A, .class = .extend },
    .{ .start = 0x13440, .end = 0x13440, .class = .extend },
    .{ .start = 0x13447, .end = 0x13455, .class = .extend },
    .{ .start = 0x1611E, .end = 0x16129, .class = .extend },
    .{ .start = 0x1612D, .end = 0x1612F, .class = .extend },
    .{ .start = 0x16AF0, .end = 0x16AF4, .class = .extend },
    .{ .start = 0x16B30, .end = 0x16B36, .class = .extend },
    .{ .start = 0x16F4F, .end = 0x16F4F, .class = .extend },
    .{ .start = 0x16F8F, .end = 0x16F92, .class = .extend },
    .{ .start = 0x16FE4, .end = 0x16FE4, .class = .extend },
    .{ .start = 0x16FF0, .end = 0x16FF1, .class = .extend },
    .{ .start = 0x1BC9D, .end = 0x1BC9E, .class = .extend },
    .{ .start = 0x1CF00, .end = 0x1CF2D, .class = .extend },
    .{ .start = 0x1CF30, .end = 0x1CF46, .class = .extend },
    .{ .start = 0x1D127, .end = 0x1D128, .class = .extend },
    .{ .start = 0x1D165, .end = 0x1D169, .class = .extend },
    .{ .start = 0x1D16D, .end = 0x1D172, .class = .extend },
    .{ .start = 0x1D17B, .end = 0x1D182, .class = .extend },
    .{ .start = 0x1D185, .end = 0x1D18B, .class = .extend },
    .{ .start = 0x1D1AA, .end = 0x1D1AD, .class = .extend },
    .{ .start = 0x1D242, .end = 0x1D244, .class = .extend },
    .{ .start = 0x1D250, .end = 0x1D252, .class = .extend },
    .{ .start = 0x1D25B, .end = 0x1D25C, .class = .extend },
    .{ .start = 0x1D25F, .end = 0x1D25F, .class = .extend },
    .{ .start = 0x1D280, .end = 0x1D281, .class = .extend },
    .{ .start = 0x1DA00, .end = 0x1DA36, .class = .extend },
    .{ .start = 0x1DA3B, .end = 0x1DA6C, .class = .extend },
    .{ .start = 0x1DA75, .end = 0x1DA75, .class = .extend },
    .{ .start = 0x1DA84, .end = 0x1DA84, .class = .extend },
    .{ .start = 0x1DA9B, .end = 0x1DA9F, .class = .extend },
    .{ .start = 0x1DAA1, .end = 0x1DAAF, .class = .extend },
    .{ .start = 0x1E000, .end = 0x1E006, .class = .extend },
    .{ .start = 0x1E008, .end = 0x1E018, .class = .extend },
    .{ .start = 0x1E01B, .end = 0x1E021, .class = .extend },
    .{ .start = 0x1E023, .end = 0x1E024, .class = .extend },
    .{ .start = 0x1E026, .end = 0x1E02A, .class = .extend },
    .{ .start = 0x1E08F, .end = 0x1E08F, .class = .extend },
    .{ .start = 0x1E130, .end = 0x1E136, .class = .extend },
    .{ .start = 0x1E2AE, .end = 0x1E2AE, .class = .extend },
    .{ .start = 0x1E2EC, .end = 0x1E2EF, .class = .extend },
    .{ .start = 0x1E4EC, .end = 0x1E4EF, .class = .extend },
    .{ .start = 0x1E5EE, .end = 0x1E5EF, .class = .extend },
    .{ .start = 0x1E6E3, .end = 0x1E6E3, .class = .extend },
    .{ .start = 0x1E6E6, .end = 0x1E6E6, .class = .extend },
    .{ .start = 0x1E6EE, .end = 0x1E6EF, .class = .extend },
    .{ .start = 0x1E6F5, .end = 0x1E6F5, .class = .extend },
    .{ .start = 0x1E8D0, .end = 0x1E8D6, .class = .extend },
    .{ .start = 0x1E944, .end = 0x1E94A, .class = .extend },
    .{ .start = 0x1F3FB, .end = 0x1F3FF, .class = .extend },
    .{ .start = 0xE0020, .end = 0xE007F, .class = .extend },
    .{ .start = 0xE0100, .end = 0xE01EF, .class = .extend },
};

const Range = struct { start: u32, end: u32 };
const ep_ranges = [_]Range{
    .{ .start = 0xA9, .end = 0xA9 },
    .{ .start = 0xAE, .end = 0xAE },
    .{ .start = 0x203C, .end = 0x203C },
    .{ .start = 0x2049, .end = 0x2049 },
    .{ .start = 0x2122, .end = 0x2122 },
    .{ .start = 0x2139, .end = 0x2139 },
    .{ .start = 0x2194, .end = 0x2199 },
    .{ .start = 0x21A9, .end = 0x21AA },
    .{ .start = 0x231A, .end = 0x231B },
    .{ .start = 0x2328, .end = 0x2328 },
    .{ .start = 0x23CF, .end = 0x23CF },
    .{ .start = 0x23E9, .end = 0x23F3 },
    .{ .start = 0x23F8, .end = 0x23FA },
    .{ .start = 0x24C2, .end = 0x24C2 },
    .{ .start = 0x25AA, .end = 0x25AB },
    .{ .start = 0x25B6, .end = 0x25B6 },
    .{ .start = 0x25C0, .end = 0x25C0 },
    .{ .start = 0x25FB, .end = 0x25FE },
    .{ .start = 0x2600, .end = 0x2604 },
    .{ .start = 0x260E, .end = 0x260E },
    .{ .start = 0x2611, .end = 0x2611 },
    .{ .start = 0x2614, .end = 0x2615 },
    .{ .start = 0x2618, .end = 0x2618 },
    .{ .start = 0x261D, .end = 0x261D },
    .{ .start = 0x2620, .end = 0x2620 },
    .{ .start = 0x2622, .end = 0x2623 },
    .{ .start = 0x2626, .end = 0x2626 },
    .{ .start = 0x262A, .end = 0x262A },
    .{ .start = 0x262E, .end = 0x262F },
    .{ .start = 0x2638, .end = 0x263A },
    .{ .start = 0x2640, .end = 0x2640 },
    .{ .start = 0x2642, .end = 0x2642 },
    .{ .start = 0x2648, .end = 0x2653 },
    .{ .start = 0x265F, .end = 0x2660 },
    .{ .start = 0x2663, .end = 0x2663 },
    .{ .start = 0x2665, .end = 0x2666 },
    .{ .start = 0x2668, .end = 0x2668 },
    .{ .start = 0x267B, .end = 0x267B },
    .{ .start = 0x267E, .end = 0x267F },
    .{ .start = 0x2692, .end = 0x2697 },
    .{ .start = 0x2699, .end = 0x2699 },
    .{ .start = 0x269B, .end = 0x269C },
    .{ .start = 0x26A0, .end = 0x26A1 },
    .{ .start = 0x26A7, .end = 0x26A7 },
    .{ .start = 0x26AA, .end = 0x26AB },
    .{ .start = 0x26B0, .end = 0x26B1 },
    .{ .start = 0x26BD, .end = 0x26BE },
    .{ .start = 0x26C4, .end = 0x26C5 },
    .{ .start = 0x26C8, .end = 0x26C8 },
    .{ .start = 0x26CE, .end = 0x26CF },
    .{ .start = 0x26D1, .end = 0x26D1 },
    .{ .start = 0x26D3, .end = 0x26D4 },
    .{ .start = 0x26E9, .end = 0x26EA },
    .{ .start = 0x26F0, .end = 0x26F5 },
    .{ .start = 0x26F7, .end = 0x26FA },
    .{ .start = 0x26FD, .end = 0x26FD },
    .{ .start = 0x2702, .end = 0x2702 },
    .{ .start = 0x2705, .end = 0x2705 },
    .{ .start = 0x2708, .end = 0x270D },
    .{ .start = 0x270F, .end = 0x270F },
    .{ .start = 0x2712, .end = 0x2712 },
    .{ .start = 0x2714, .end = 0x2714 },
    .{ .start = 0x2716, .end = 0x2716 },
    .{ .start = 0x271D, .end = 0x271D },
    .{ .start = 0x2721, .end = 0x2721 },
    .{ .start = 0x2728, .end = 0x2728 },
    .{ .start = 0x2733, .end = 0x2734 },
    .{ .start = 0x2744, .end = 0x2744 },
    .{ .start = 0x2747, .end = 0x2747 },
    .{ .start = 0x274C, .end = 0x274C },
    .{ .start = 0x274E, .end = 0x274E },
    .{ .start = 0x2753, .end = 0x2755 },
    .{ .start = 0x2757, .end = 0x2757 },
    .{ .start = 0x2763, .end = 0x2764 },
    .{ .start = 0x2795, .end = 0x2797 },
    .{ .start = 0x27A1, .end = 0x27A1 },
    .{ .start = 0x27B0, .end = 0x27B0 },
    .{ .start = 0x27BF, .end = 0x27BF },
    .{ .start = 0x2934, .end = 0x2935 },
    .{ .start = 0x2B05, .end = 0x2B07 },
    .{ .start = 0x2B1B, .end = 0x2B1C },
    .{ .start = 0x2B50, .end = 0x2B50 },
    .{ .start = 0x2B55, .end = 0x2B55 },
    .{ .start = 0x3030, .end = 0x3030 },
    .{ .start = 0x303D, .end = 0x303D },
    .{ .start = 0x3297, .end = 0x3297 },
    .{ .start = 0x3299, .end = 0x3299 },
    .{ .start = 0x1F004, .end = 0x1F004 },
    .{ .start = 0x1F02C, .end = 0x1F02F },
    .{ .start = 0x1F094, .end = 0x1F09F },
    .{ .start = 0x1F0AF, .end = 0x1F0B0 },
    .{ .start = 0x1F0C0, .end = 0x1F0C0 },
    .{ .start = 0x1F0CF, .end = 0x1F0D0 },
    .{ .start = 0x1F0F6, .end = 0x1F0FF },
    .{ .start = 0x1F170, .end = 0x1F171 },
    .{ .start = 0x1F17E, .end = 0x1F17F },
    .{ .start = 0x1F18E, .end = 0x1F18E },
    .{ .start = 0x1F191, .end = 0x1F19A },
    .{ .start = 0x1F1AF, .end = 0x1F1E5 },
    .{ .start = 0x1F201, .end = 0x1F20F },
    .{ .start = 0x1F21A, .end = 0x1F21A },
    .{ .start = 0x1F22F, .end = 0x1F22F },
    .{ .start = 0x1F232, .end = 0x1F23A },
    .{ .start = 0x1F23C, .end = 0x1F23F },
    .{ .start = 0x1F249, .end = 0x1F25F },
    .{ .start = 0x1F266, .end = 0x1F321 },
    .{ .start = 0x1F324, .end = 0x1F393 },
    .{ .start = 0x1F396, .end = 0x1F397 },
    .{ .start = 0x1F399, .end = 0x1F39B },
    .{ .start = 0x1F39E, .end = 0x1F3F0 },
    .{ .start = 0x1F3F3, .end = 0x1F3F5 },
    .{ .start = 0x1F3F7, .end = 0x1F3FA },
    .{ .start = 0x1F400, .end = 0x1F4FD },
    .{ .start = 0x1F4FF, .end = 0x1F53D },
    .{ .start = 0x1F549, .end = 0x1F54E },
    .{ .start = 0x1F550, .end = 0x1F567 },
    .{ .start = 0x1F56F, .end = 0x1F570 },
    .{ .start = 0x1F573, .end = 0x1F57A },
    .{ .start = 0x1F587, .end = 0x1F587 },
    .{ .start = 0x1F58A, .end = 0x1F58D },
    .{ .start = 0x1F590, .end = 0x1F590 },
    .{ .start = 0x1F595, .end = 0x1F596 },
    .{ .start = 0x1F5A4, .end = 0x1F5A5 },
    .{ .start = 0x1F5A8, .end = 0x1F5A8 },
    .{ .start = 0x1F5B1, .end = 0x1F5B2 },
    .{ .start = 0x1F5BC, .end = 0x1F5BC },
    .{ .start = 0x1F5C2, .end = 0x1F5C4 },
    .{ .start = 0x1F5D1, .end = 0x1F5D3 },
    .{ .start = 0x1F5DC, .end = 0x1F5DE },
    .{ .start = 0x1F5E1, .end = 0x1F5E1 },
    .{ .start = 0x1F5E3, .end = 0x1F5E3 },
    .{ .start = 0x1F5E8, .end = 0x1F5E8 },
    .{ .start = 0x1F5EF, .end = 0x1F5EF },
    .{ .start = 0x1F5F3, .end = 0x1F5F3 },
    .{ .start = 0x1F5FA, .end = 0x1F64F },
    .{ .start = 0x1F680, .end = 0x1F6C5 },
    .{ .start = 0x1F6CB, .end = 0x1F6D2 },
    .{ .start = 0x1F6D5, .end = 0x1F6E5 },
    .{ .start = 0x1F6E9, .end = 0x1F6E9 },
    .{ .start = 0x1F6EB, .end = 0x1F6F0 },
    .{ .start = 0x1F6F3, .end = 0x1F6FF },
    .{ .start = 0x1F7DC, .end = 0x1F7F0 },
    .{ .start = 0x1F80C, .end = 0x1F80F },
    .{ .start = 0x1F848, .end = 0x1F84F },
    .{ .start = 0x1F85A, .end = 0x1F85F },
    .{ .start = 0x1F888, .end = 0x1F88F },
    .{ .start = 0x1F8AE, .end = 0x1F8AF },
    .{ .start = 0x1F8BC, .end = 0x1F8BF },
    .{ .start = 0x1F8C2, .end = 0x1F8CF },
    .{ .start = 0x1F8D9, .end = 0x1F8FF },
    .{ .start = 0x1F90C, .end = 0x1F93A },
    .{ .start = 0x1F93C, .end = 0x1F945 },
    .{ .start = 0x1F947, .end = 0x1F9FF },
    .{ .start = 0x1FA58, .end = 0x1FA5F },
    .{ .start = 0x1FA6E, .end = 0x1FAFF },
    .{ .start = 0x1FC00, .end = 0x1FFFD },
};

const WidthRange = struct { start: u32, end: u32, width: u8 };
const width_ranges = [_]WidthRange{
    .{ .start = 0x0, .end = 0x1F, .width = 0 },
    .{ .start = 0x7F, .end = 0x9F, .width = 0 },
    .{ .start = 0x300, .end = 0x36F, .width = 0 },
    .{ .start = 0x483, .end = 0x489, .width = 0 },
    .{ .start = 0x591, .end = 0x5BD, .width = 0 },
    .{ .start = 0x5BF, .end = 0x5BF, .width = 0 },
    .{ .start = 0x5C1, .end = 0x5C2, .width = 0 },
    .{ .start = 0x5C4, .end = 0x5C5, .width = 0 },
    .{ .start = 0x5C7, .end = 0x5C9, .width = 0 },
    .{ .start = 0x610, .end = 0x61A, .width = 0 },
    .{ .start = 0x61C, .end = 0x61C, .width = 0 },
    .{ .start = 0x64B, .end = 0x65F, .width = 0 },
    .{ .start = 0x670, .end = 0x670, .width = 0 },
    .{ .start = 0x6D6, .end = 0x6DC, .width = 0 },
    .{ .start = 0x6DF, .end = 0x6E4, .width = 0 },
    .{ .start = 0x6E7, .end = 0x6E8, .width = 0 },
    .{ .start = 0x6EA, .end = 0x6ED, .width = 0 },
    .{ .start = 0x711, .end = 0x711, .width = 0 },
    .{ .start = 0x730, .end = 0x74A, .width = 0 },
    .{ .start = 0x7A6, .end = 0x7B0, .width = 0 },
    .{ .start = 0x7EB, .end = 0x7F3, .width = 0 },
    .{ .start = 0x7FD, .end = 0x7FD, .width = 0 },
    .{ .start = 0x816, .end = 0x819, .width = 0 },
    .{ .start = 0x81B, .end = 0x823, .width = 0 },
    .{ .start = 0x825, .end = 0x827, .width = 0 },
    .{ .start = 0x829, .end = 0x82D, .width = 0 },
    .{ .start = 0x859, .end = 0x85B, .width = 0 },
    .{ .start = 0x897, .end = 0x89F, .width = 0 },
    .{ .start = 0x8CA, .end = 0x8E1, .width = 0 },
    .{ .start = 0x8E3, .end = 0x902, .width = 0 },
    .{ .start = 0x93A, .end = 0x93A, .width = 0 },
    .{ .start = 0x93C, .end = 0x93C, .width = 0 },
    .{ .start = 0x941, .end = 0x948, .width = 0 },
    .{ .start = 0x94D, .end = 0x94D, .width = 0 },
    .{ .start = 0x951, .end = 0x957, .width = 0 },
    .{ .start = 0x962, .end = 0x963, .width = 0 },
    .{ .start = 0x981, .end = 0x981, .width = 0 },
    .{ .start = 0x9BC, .end = 0x9BC, .width = 0 },
    .{ .start = 0x9C1, .end = 0x9C4, .width = 0 },
    .{ .start = 0x9CD, .end = 0x9CD, .width = 0 },
    .{ .start = 0x9E2, .end = 0x9E3, .width = 0 },
    .{ .start = 0x9FE, .end = 0x9FE, .width = 0 },
    .{ .start = 0xA01, .end = 0xA02, .width = 0 },
    .{ .start = 0xA3C, .end = 0xA3C, .width = 0 },
    .{ .start = 0xA41, .end = 0xA42, .width = 0 },
    .{ .start = 0xA47, .end = 0xA48, .width = 0 },
    .{ .start = 0xA4B, .end = 0xA4D, .width = 0 },
    .{ .start = 0xA51, .end = 0xA51, .width = 0 },
    .{ .start = 0xA70, .end = 0xA71, .width = 0 },
    .{ .start = 0xA75, .end = 0xA75, .width = 0 },
    .{ .start = 0xA81, .end = 0xA82, .width = 0 },
    .{ .start = 0xABC, .end = 0xABC, .width = 0 },
    .{ .start = 0xAC1, .end = 0xAC5, .width = 0 },
    .{ .start = 0xAC7, .end = 0xAC8, .width = 0 },
    .{ .start = 0xACD, .end = 0xACD, .width = 0 },
    .{ .start = 0xAE2, .end = 0xAE3, .width = 0 },
    .{ .start = 0xAFA, .end = 0xAFF, .width = 0 },
    .{ .start = 0xB01, .end = 0xB01, .width = 0 },
    .{ .start = 0xB3C, .end = 0xB3C, .width = 0 },
    .{ .start = 0xB3F, .end = 0xB3F, .width = 0 },
    .{ .start = 0xB41, .end = 0xB44, .width = 0 },
    .{ .start = 0xB4D, .end = 0xB4D, .width = 0 },
    .{ .start = 0xB53, .end = 0xB56, .width = 0 },
    .{ .start = 0xB62, .end = 0xB63, .width = 0 },
    .{ .start = 0xB82, .end = 0xB82, .width = 0 },
    .{ .start = 0xBC0, .end = 0xBC0, .width = 0 },
    .{ .start = 0xBCD, .end = 0xBCD, .width = 0 },
    .{ .start = 0xC00, .end = 0xC00, .width = 0 },
    .{ .start = 0xC04, .end = 0xC04, .width = 0 },
    .{ .start = 0xC3C, .end = 0xC3C, .width = 0 },
    .{ .start = 0xC3E, .end = 0xC40, .width = 0 },
    .{ .start = 0xC46, .end = 0xC48, .width = 0 },
    .{ .start = 0xC4A, .end = 0xC4D, .width = 0 },
    .{ .start = 0xC55, .end = 0xC56, .width = 0 },
    .{ .start = 0xC62, .end = 0xC63, .width = 0 },
    .{ .start = 0xC81, .end = 0xC81, .width = 0 },
    .{ .start = 0xCBC, .end = 0xCBC, .width = 0 },
    .{ .start = 0xCBF, .end = 0xCBF, .width = 0 },
    .{ .start = 0xCC6, .end = 0xCC6, .width = 0 },
    .{ .start = 0xCCC, .end = 0xCCD, .width = 0 },
    .{ .start = 0xCE2, .end = 0xCE3, .width = 0 },
    .{ .start = 0xD00, .end = 0xD01, .width = 0 },
    .{ .start = 0xD3B, .end = 0xD3C, .width = 0 },
    .{ .start = 0xD41, .end = 0xD44, .width = 0 },
    .{ .start = 0xD4D, .end = 0xD4D, .width = 0 },
    .{ .start = 0xD62, .end = 0xD63, .width = 0 },
    .{ .start = 0xD81, .end = 0xD81, .width = 0 },
    .{ .start = 0xDCA, .end = 0xDCA, .width = 0 },
    .{ .start = 0xDD2, .end = 0xDD4, .width = 0 },
    .{ .start = 0xDD6, .end = 0xDD6, .width = 0 },
    .{ .start = 0xE31, .end = 0xE31, .width = 0 },
    .{ .start = 0xE34, .end = 0xE3A, .width = 0 },
    .{ .start = 0xE47, .end = 0xE4E, .width = 0 },
    .{ .start = 0xEB1, .end = 0xEB1, .width = 0 },
    .{ .start = 0xEB4, .end = 0xEBC, .width = 0 },
    .{ .start = 0xEC8, .end = 0xECE, .width = 0 },
    .{ .start = 0xF18, .end = 0xF19, .width = 0 },
    .{ .start = 0xF35, .end = 0xF35, .width = 0 },
    .{ .start = 0xF37, .end = 0xF37, .width = 0 },
    .{ .start = 0xF39, .end = 0xF39, .width = 0 },
    .{ .start = 0xF71, .end = 0xF7E, .width = 0 },
    .{ .start = 0xF80, .end = 0xF84, .width = 0 },
    .{ .start = 0xF86, .end = 0xF87, .width = 0 },
    .{ .start = 0xF8D, .end = 0xF97, .width = 0 },
    .{ .start = 0xF99, .end = 0xFBC, .width = 0 },
    .{ .start = 0xFC6, .end = 0xFC6, .width = 0 },
    .{ .start = 0x102D, .end = 0x1030, .width = 0 },
    .{ .start = 0x1032, .end = 0x1037, .width = 0 },
    .{ .start = 0x1039, .end = 0x103A, .width = 0 },
    .{ .start = 0x103D, .end = 0x103E, .width = 0 },
    .{ .start = 0x1058, .end = 0x1059, .width = 0 },
    .{ .start = 0x105E, .end = 0x1060, .width = 0 },
    .{ .start = 0x1071, .end = 0x1074, .width = 0 },
    .{ .start = 0x1082, .end = 0x1082, .width = 0 },
    .{ .start = 0x1085, .end = 0x1086, .width = 0 },
    .{ .start = 0x108D, .end = 0x108D, .width = 0 },
    .{ .start = 0x109D, .end = 0x109D, .width = 0 },
    .{ .start = 0x1100, .end = 0x115F, .width = 2 },
    .{ .start = 0x1160, .end = 0x11FF, .width = 0 },
    .{ .start = 0x135D, .end = 0x135F, .width = 0 },
    .{ .start = 0x1712, .end = 0x1714, .width = 0 },
    .{ .start = 0x1732, .end = 0x1733, .width = 0 },
    .{ .start = 0x1752, .end = 0x1753, .width = 0 },
    .{ .start = 0x1772, .end = 0x1773, .width = 0 },
    .{ .start = 0x17B4, .end = 0x17B5, .width = 0 },
    .{ .start = 0x17B7, .end = 0x17BD, .width = 0 },
    .{ .start = 0x17C6, .end = 0x17C6, .width = 0 },
    .{ .start = 0x17C9, .end = 0x17D3, .width = 0 },
    .{ .start = 0x17DD, .end = 0x17DD, .width = 0 },
    .{ .start = 0x180B, .end = 0x180F, .width = 0 },
    .{ .start = 0x1885, .end = 0x1886, .width = 0 },
    .{ .start = 0x18A9, .end = 0x18A9, .width = 0 },
    .{ .start = 0x1920, .end = 0x1922, .width = 0 },
    .{ .start = 0x1927, .end = 0x1928, .width = 0 },
    .{ .start = 0x1932, .end = 0x1932, .width = 0 },
    .{ .start = 0x1939, .end = 0x193B, .width = 0 },
    .{ .start = 0x1A17, .end = 0x1A18, .width = 0 },
    .{ .start = 0x1A1B, .end = 0x1A1B, .width = 0 },
    .{ .start = 0x1A56, .end = 0x1A56, .width = 0 },
    .{ .start = 0x1A58, .end = 0x1A5E, .width = 0 },
    .{ .start = 0x1A60, .end = 0x1A60, .width = 0 },
    .{ .start = 0x1A62, .end = 0x1A62, .width = 0 },
    .{ .start = 0x1A65, .end = 0x1A6C, .width = 0 },
    .{ .start = 0x1A73, .end = 0x1A7C, .width = 0 },
    .{ .start = 0x1A7F, .end = 0x1A7F, .width = 0 },
    .{ .start = 0x1AB0, .end = 0x1AF0, .width = 0 },
    .{ .start = 0x1B00, .end = 0x1B03, .width = 0 },
    .{ .start = 0x1B34, .end = 0x1B34, .width = 0 },
    .{ .start = 0x1B36, .end = 0x1B3A, .width = 0 },
    .{ .start = 0x1B3C, .end = 0x1B3C, .width = 0 },
    .{ .start = 0x1B42, .end = 0x1B42, .width = 0 },
    .{ .start = 0x1B6B, .end = 0x1B73, .width = 0 },
    .{ .start = 0x1B80, .end = 0x1B81, .width = 0 },
    .{ .start = 0x1BA2, .end = 0x1BA5, .width = 0 },
    .{ .start = 0x1BA8, .end = 0x1BA9, .width = 0 },
    .{ .start = 0x1BAB, .end = 0x1BAD, .width = 0 },
    .{ .start = 0x1BE6, .end = 0x1BE6, .width = 0 },
    .{ .start = 0x1BE8, .end = 0x1BE9, .width = 0 },
    .{ .start = 0x1BED, .end = 0x1BED, .width = 0 },
    .{ .start = 0x1BEF, .end = 0x1BF1, .width = 0 },
    .{ .start = 0x1C2C, .end = 0x1C33, .width = 0 },
    .{ .start = 0x1C36, .end = 0x1C37, .width = 0 },
    .{ .start = 0x1CD0, .end = 0x1CD2, .width = 0 },
    .{ .start = 0x1CD4, .end = 0x1CE0, .width = 0 },
    .{ .start = 0x1CE2, .end = 0x1CE8, .width = 0 },
    .{ .start = 0x1CED, .end = 0x1CED, .width = 0 },
    .{ .start = 0x1CF4, .end = 0x1CF4, .width = 0 },
    .{ .start = 0x1CF8, .end = 0x1CF9, .width = 0 },
    .{ .start = 0x1DC0, .end = 0x1DFF, .width = 0 },
    .{ .start = 0x200B, .end = 0x200F, .width = 0 },
    .{ .start = 0x2028, .end = 0x202E, .width = 0 },
    .{ .start = 0x2060, .end = 0x206F, .width = 0 },
    .{ .start = 0x20D0, .end = 0x20F0, .width = 0 },
    .{ .start = 0x231A, .end = 0x231B, .width = 2 },
    .{ .start = 0x2329, .end = 0x232A, .width = 2 },
    .{ .start = 0x23E9, .end = 0x23EC, .width = 2 },
    .{ .start = 0x23F0, .end = 0x23F0, .width = 2 },
    .{ .start = 0x23F3, .end = 0x23F3, .width = 2 },
    .{ .start = 0x25FD, .end = 0x25FE, .width = 2 },
    .{ .start = 0x2614, .end = 0x2615, .width = 2 },
    .{ .start = 0x2630, .end = 0x2637, .width = 2 },
    .{ .start = 0x2648, .end = 0x2653, .width = 2 },
    .{ .start = 0x267F, .end = 0x267F, .width = 2 },
    .{ .start = 0x268A, .end = 0x268F, .width = 2 },
    .{ .start = 0x2693, .end = 0x2693, .width = 2 },
    .{ .start = 0x26A1, .end = 0x26A1, .width = 2 },
    .{ .start = 0x26AA, .end = 0x26AB, .width = 2 },
    .{ .start = 0x26BD, .end = 0x26BE, .width = 2 },
    .{ .start = 0x26C4, .end = 0x26C5, .width = 2 },
    .{ .start = 0x26CE, .end = 0x26CE, .width = 2 },
    .{ .start = 0x26D4, .end = 0x26D4, .width = 2 },
    .{ .start = 0x26EA, .end = 0x26EA, .width = 2 },
    .{ .start = 0x26F2, .end = 0x26F3, .width = 2 },
    .{ .start = 0x26F5, .end = 0x26F5, .width = 2 },
    .{ .start = 0x26FA, .end = 0x26FA, .width = 2 },
    .{ .start = 0x26FD, .end = 0x26FD, .width = 2 },
    .{ .start = 0x2705, .end = 0x2705, .width = 2 },
    .{ .start = 0x270A, .end = 0x270B, .width = 2 },
    .{ .start = 0x2728, .end = 0x2728, .width = 2 },
    .{ .start = 0x274C, .end = 0x274C, .width = 2 },
    .{ .start = 0x274E, .end = 0x274E, .width = 2 },
    .{ .start = 0x2753, .end = 0x2755, .width = 2 },
    .{ .start = 0x2757, .end = 0x2757, .width = 2 },
    .{ .start = 0x2795, .end = 0x2797, .width = 2 },
    .{ .start = 0x27B0, .end = 0x27B0, .width = 2 },
    .{ .start = 0x27BF, .end = 0x27BF, .width = 2 },
    .{ .start = 0x2B1B, .end = 0x2B1C, .width = 2 },
    .{ .start = 0x2B50, .end = 0x2B50, .width = 2 },
    .{ .start = 0x2B55, .end = 0x2B55, .width = 2 },
    .{ .start = 0x2CEF, .end = 0x2CF1, .width = 0 },
    .{ .start = 0x2D7F, .end = 0x2D7F, .width = 0 },
    .{ .start = 0x2DE0, .end = 0x2DFF, .width = 0 },
    .{ .start = 0x2E80, .end = 0x2E99, .width = 2 },
    .{ .start = 0x2E9B, .end = 0x2EF3, .width = 2 },
    .{ .start = 0x2F00, .end = 0x2FD5, .width = 2 },
    .{ .start = 0x2FF0, .end = 0x3029, .width = 2 },
    .{ .start = 0x302A, .end = 0x302D, .width = 0 },
    .{ .start = 0x302E, .end = 0x303E, .width = 2 },
    .{ .start = 0x3041, .end = 0x3096, .width = 2 },
    .{ .start = 0x3099, .end = 0x309A, .width = 0 },
    .{ .start = 0x309B, .end = 0x30FF, .width = 2 },
    .{ .start = 0x3105, .end = 0x312F, .width = 2 },
    .{ .start = 0x3131, .end = 0x318E, .width = 2 },
    .{ .start = 0x3190, .end = 0x31E5, .width = 2 },
    .{ .start = 0x31EF, .end = 0x321E, .width = 2 },
    .{ .start = 0x3220, .end = 0x3247, .width = 2 },
    .{ .start = 0x3250, .end = 0xA48C, .width = 2 },
    .{ .start = 0xA490, .end = 0xA4C6, .width = 2 },
    .{ .start = 0xA66F, .end = 0xA672, .width = 0 },
    .{ .start = 0xA674, .end = 0xA67D, .width = 0 },
    .{ .start = 0xA69E, .end = 0xA69F, .width = 0 },
    .{ .start = 0xA6F0, .end = 0xA6F1, .width = 0 },
    .{ .start = 0xA802, .end = 0xA802, .width = 0 },
    .{ .start = 0xA806, .end = 0xA806, .width = 0 },
    .{ .start = 0xA80B, .end = 0xA80B, .width = 0 },
    .{ .start = 0xA825, .end = 0xA826, .width = 0 },
    .{ .start = 0xA82C, .end = 0xA82C, .width = 0 },
    .{ .start = 0xA8C4, .end = 0xA8C5, .width = 0 },
    .{ .start = 0xA8E0, .end = 0xA8F1, .width = 0 },
    .{ .start = 0xA8FF, .end = 0xA8FF, .width = 0 },
    .{ .start = 0xA926, .end = 0xA92D, .width = 0 },
    .{ .start = 0xA947, .end = 0xA951, .width = 0 },
    .{ .start = 0xA960, .end = 0xA97C, .width = 2 },
    .{ .start = 0xA980, .end = 0xA982, .width = 0 },
    .{ .start = 0xA9B3, .end = 0xA9B3, .width = 0 },
    .{ .start = 0xA9B6, .end = 0xA9B9, .width = 0 },
    .{ .start = 0xA9BC, .end = 0xA9BD, .width = 0 },
    .{ .start = 0xA9E5, .end = 0xA9E5, .width = 0 },
    .{ .start = 0xAA29, .end = 0xAA2E, .width = 0 },
    .{ .start = 0xAA31, .end = 0xAA32, .width = 0 },
    .{ .start = 0xAA35, .end = 0xAA36, .width = 0 },
    .{ .start = 0xAA43, .end = 0xAA43, .width = 0 },
    .{ .start = 0xAA4C, .end = 0xAA4C, .width = 0 },
    .{ .start = 0xAA7C, .end = 0xAA7C, .width = 0 },
    .{ .start = 0xAAB0, .end = 0xAAB0, .width = 0 },
    .{ .start = 0xAAB2, .end = 0xAAB4, .width = 0 },
    .{ .start = 0xAAB7, .end = 0xAAB8, .width = 0 },
    .{ .start = 0xAABE, .end = 0xAABF, .width = 0 },
    .{ .start = 0xAAC1, .end = 0xAAC1, .width = 0 },
    .{ .start = 0xAAEC, .end = 0xAAED, .width = 0 },
    .{ .start = 0xAAF6, .end = 0xAAF6, .width = 0 },
    .{ .start = 0xABE5, .end = 0xABE5, .width = 0 },
    .{ .start = 0xABE8, .end = 0xABE8, .width = 0 },
    .{ .start = 0xABED, .end = 0xABED, .width = 0 },
    .{ .start = 0xAC00, .end = 0xD7A3, .width = 2 },
    .{ .start = 0xD7B0, .end = 0xD7C6, .width = 0 },
    .{ .start = 0xD7CB, .end = 0xD7FB, .width = 0 },
    .{ .start = 0xF900, .end = 0xFAFF, .width = 2 },
    .{ .start = 0xFB1E, .end = 0xFB1E, .width = 0 },
    .{ .start = 0xFE00, .end = 0xFE0F, .width = 0 },
    .{ .start = 0xFE10, .end = 0xFE19, .width = 2 },
    .{ .start = 0xFE20, .end = 0xFE2F, .width = 0 },
    .{ .start = 0xFE30, .end = 0xFE52, .width = 2 },
    .{ .start = 0xFE54, .end = 0xFE66, .width = 2 },
    .{ .start = 0xFE68, .end = 0xFE6B, .width = 2 },
    .{ .start = 0xFEFF, .end = 0xFEFF, .width = 0 },
    .{ .start = 0xFF01, .end = 0xFF60, .width = 2 },
    .{ .start = 0xFFE0, .end = 0xFFE6, .width = 2 },
    .{ .start = 0xFFF0, .end = 0xFFFB, .width = 0 },
    .{ .start = 0x101FD, .end = 0x101FD, .width = 0 },
    .{ .start = 0x102E0, .end = 0x102E0, .width = 0 },
    .{ .start = 0x10376, .end = 0x1037A, .width = 0 },
    .{ .start = 0x10A01, .end = 0x10A03, .width = 0 },
    .{ .start = 0x10A05, .end = 0x10A06, .width = 0 },
    .{ .start = 0x10A0C, .end = 0x10A0F, .width = 0 },
    .{ .start = 0x10A38, .end = 0x10A3A, .width = 0 },
    .{ .start = 0x10A3F, .end = 0x10A3F, .width = 0 },
    .{ .start = 0x10AE5, .end = 0x10AE6, .width = 0 },
    .{ .start = 0x10D24, .end = 0x10D27, .width = 0 },
    .{ .start = 0x10D69, .end = 0x10D6D, .width = 0 },
    .{ .start = 0x10EAB, .end = 0x10EAC, .width = 0 },
    .{ .start = 0x10ECB, .end = 0x10ECF, .width = 0 },
    .{ .start = 0x10EF0, .end = 0x10EFF, .width = 0 },
    .{ .start = 0x10F46, .end = 0x10F50, .width = 0 },
    .{ .start = 0x10F82, .end = 0x10F85, .width = 0 },
    .{ .start = 0x11001, .end = 0x11001, .width = 0 },
    .{ .start = 0x11038, .end = 0x11046, .width = 0 },
    .{ .start = 0x11070, .end = 0x11070, .width = 0 },
    .{ .start = 0x11073, .end = 0x11074, .width = 0 },
    .{ .start = 0x1107F, .end = 0x11081, .width = 0 },
    .{ .start = 0x110B3, .end = 0x110B6, .width = 0 },
    .{ .start = 0x110B9, .end = 0x110BA, .width = 0 },
    .{ .start = 0x110C2, .end = 0x110C2, .width = 0 },
    .{ .start = 0x11100, .end = 0x11102, .width = 0 },
    .{ .start = 0x11127, .end = 0x1112B, .width = 0 },
    .{ .start = 0x1112D, .end = 0x11134, .width = 0 },
    .{ .start = 0x11173, .end = 0x11173, .width = 0 },
    .{ .start = 0x11180, .end = 0x11181, .width = 0 },
    .{ .start = 0x111B6, .end = 0x111BE, .width = 0 },
    .{ .start = 0x111C9, .end = 0x111CC, .width = 0 },
    .{ .start = 0x111CF, .end = 0x111CF, .width = 0 },
    .{ .start = 0x1122F, .end = 0x11231, .width = 0 },
    .{ .start = 0x11234, .end = 0x11234, .width = 0 },
    .{ .start = 0x11236, .end = 0x11237, .width = 0 },
    .{ .start = 0x1123E, .end = 0x1123E, .width = 0 },
    .{ .start = 0x11241, .end = 0x11241, .width = 0 },
    .{ .start = 0x112DF, .end = 0x112DF, .width = 0 },
    .{ .start = 0x112E3, .end = 0x112EA, .width = 0 },
    .{ .start = 0x11300, .end = 0x11301, .width = 0 },
    .{ .start = 0x1133B, .end = 0x1133C, .width = 0 },
    .{ .start = 0x11340, .end = 0x11340, .width = 0 },
    .{ .start = 0x11366, .end = 0x1136C, .width = 0 },
    .{ .start = 0x11370, .end = 0x11374, .width = 0 },
    .{ .start = 0x113BB, .end = 0x113C0, .width = 0 },
    .{ .start = 0x113CE, .end = 0x113CE, .width = 0 },
    .{ .start = 0x113D0, .end = 0x113D0, .width = 0 },
    .{ .start = 0x113D2, .end = 0x113D2, .width = 0 },
    .{ .start = 0x113E1, .end = 0x113E2, .width = 0 },
    .{ .start = 0x11438, .end = 0x1143F, .width = 0 },
    .{ .start = 0x11442, .end = 0x11444, .width = 0 },
    .{ .start = 0x11446, .end = 0x11446, .width = 0 },
    .{ .start = 0x1145E, .end = 0x1145E, .width = 0 },
    .{ .start = 0x114B3, .end = 0x114B8, .width = 0 },
    .{ .start = 0x114BA, .end = 0x114BA, .width = 0 },
    .{ .start = 0x114BF, .end = 0x114C0, .width = 0 },
    .{ .start = 0x114C2, .end = 0x114C3, .width = 0 },
    .{ .start = 0x115B2, .end = 0x115B5, .width = 0 },
    .{ .start = 0x115BC, .end = 0x115BD, .width = 0 },
    .{ .start = 0x115BF, .end = 0x115C0, .width = 0 },
    .{ .start = 0x115DC, .end = 0x115DD, .width = 0 },
    .{ .start = 0x11633, .end = 0x1163A, .width = 0 },
    .{ .start = 0x1163D, .end = 0x1163D, .width = 0 },
    .{ .start = 0x1163F, .end = 0x11640, .width = 0 },
    .{ .start = 0x116AB, .end = 0x116AB, .width = 0 },
    .{ .start = 0x116AD, .end = 0x116AD, .width = 0 },
    .{ .start = 0x116B0, .end = 0x116B5, .width = 0 },
    .{ .start = 0x116B7, .end = 0x116B7, .width = 0 },
    .{ .start = 0x1171D, .end = 0x1171D, .width = 0 },
    .{ .start = 0x1171F, .end = 0x1171F, .width = 0 },
    .{ .start = 0x11722, .end = 0x11725, .width = 0 },
    .{ .start = 0x11727, .end = 0x1172B, .width = 0 },
    .{ .start = 0x1182F, .end = 0x11837, .width = 0 },
    .{ .start = 0x11839, .end = 0x1183A, .width = 0 },
    .{ .start = 0x1193B, .end = 0x1193C, .width = 0 },
    .{ .start = 0x1193E, .end = 0x1193E, .width = 0 },
    .{ .start = 0x11943, .end = 0x11943, .width = 0 },
    .{ .start = 0x119D4, .end = 0x119D7, .width = 0 },
    .{ .start = 0x119DA, .end = 0x119DB, .width = 0 },
    .{ .start = 0x119E0, .end = 0x119E0, .width = 0 },
    .{ .start = 0x11A01, .end = 0x11A0A, .width = 0 },
    .{ .start = 0x11A33, .end = 0x11A38, .width = 0 },
    .{ .start = 0x11A3B, .end = 0x11A3E, .width = 0 },
    .{ .start = 0x11A47, .end = 0x11A47, .width = 0 },
    .{ .start = 0x11A51, .end = 0x11A56, .width = 0 },
    .{ .start = 0x11A59, .end = 0x11A5B, .width = 0 },
    .{ .start = 0x11A8A, .end = 0x11A96, .width = 0 },
    .{ .start = 0x11A98, .end = 0x11A99, .width = 0 },
    .{ .start = 0x11B60, .end = 0x11B60, .width = 0 },
    .{ .start = 0x11B62, .end = 0x11B64, .width = 0 },
    .{ .start = 0x11B66, .end = 0x11B66, .width = 0 },
    .{ .start = 0x11C30, .end = 0x11C36, .width = 0 },
    .{ .start = 0x11C38, .end = 0x11C3D, .width = 0 },
    .{ .start = 0x11C3F, .end = 0x11C3F, .width = 0 },
    .{ .start = 0x11C92, .end = 0x11CA7, .width = 0 },
    .{ .start = 0x11CAA, .end = 0x11CB0, .width = 0 },
    .{ .start = 0x11CB2, .end = 0x11CB3, .width = 0 },
    .{ .start = 0x11CB5, .end = 0x11CB6, .width = 0 },
    .{ .start = 0x11D31, .end = 0x11D36, .width = 0 },
    .{ .start = 0x11D3A, .end = 0x11D3A, .width = 0 },
    .{ .start = 0x11D3C, .end = 0x11D3D, .width = 0 },
    .{ .start = 0x11D3F, .end = 0x11D45, .width = 0 },
    .{ .start = 0x11D47, .end = 0x11D47, .width = 0 },
    .{ .start = 0x11D90, .end = 0x11D91, .width = 0 },
    .{ .start = 0x11D95, .end = 0x11D95, .width = 0 },
    .{ .start = 0x11D97, .end = 0x11D97, .width = 0 },
    .{ .start = 0x11DF0, .end = 0x11DF0, .width = 0 },
    .{ .start = 0x11EF3, .end = 0x11EF4, .width = 0 },
    .{ .start = 0x11F00, .end = 0x11F01, .width = 0 },
    .{ .start = 0x11F36, .end = 0x11F3A, .width = 0 },
    .{ .start = 0x11F40, .end = 0x11F40, .width = 0 },
    .{ .start = 0x11F42, .end = 0x11F42, .width = 0 },
    .{ .start = 0x11F5A, .end = 0x11F5A, .width = 0 },
    .{ .start = 0x13430, .end = 0x13440, .width = 0 },
    .{ .start = 0x13447, .end = 0x13455, .width = 0 },
    .{ .start = 0x1611E, .end = 0x16129, .width = 0 },
    .{ .start = 0x1612D, .end = 0x1612F, .width = 0 },
    .{ .start = 0x16AF0, .end = 0x16AF4, .width = 0 },
    .{ .start = 0x16B30, .end = 0x16B36, .width = 0 },
    .{ .start = 0x16F4F, .end = 0x16F4F, .width = 0 },
    .{ .start = 0x16F8F, .end = 0x16F92, .width = 0 },
    .{ .start = 0x16FE0, .end = 0x16FE3, .width = 2 },
    .{ .start = 0x16FE4, .end = 0x16FE4, .width = 0 },
    .{ .start = 0x16FF0, .end = 0x16FF6, .width = 2 },
    .{ .start = 0x17000, .end = 0x18CDA, .width = 2 },
    .{ .start = 0x18CFF, .end = 0x18D20, .width = 2 },
    .{ .start = 0x18D80, .end = 0x18DF2, .width = 2 },
    .{ .start = 0x18E00, .end = 0x19191, .width = 2 },
    .{ .start = 0x191A0, .end = 0x191D2, .width = 2 },
    .{ .start = 0x1AFF0, .end = 0x1AFF3, .width = 2 },
    .{ .start = 0x1AFF5, .end = 0x1AFFB, .width = 2 },
    .{ .start = 0x1AFFD, .end = 0x1AFFE, .width = 2 },
    .{ .start = 0x1B000, .end = 0x1B128, .width = 2 },
    .{ .start = 0x1B132, .end = 0x1B132, .width = 2 },
    .{ .start = 0x1B150, .end = 0x1B152, .width = 2 },
    .{ .start = 0x1B155, .end = 0x1B155, .width = 2 },
    .{ .start = 0x1B164, .end = 0x1B168, .width = 2 },
    .{ .start = 0x1B170, .end = 0x1B2FB, .width = 2 },
    .{ .start = 0x1BC9D, .end = 0x1BC9E, .width = 0 },
    .{ .start = 0x1BCA0, .end = 0x1BCA3, .width = 0 },
    .{ .start = 0x1CF00, .end = 0x1CF2D, .width = 0 },
    .{ .start = 0x1CF30, .end = 0x1CF46, .width = 0 },
    .{ .start = 0x1D127, .end = 0x1D128, .width = 0 },
    .{ .start = 0x1D167, .end = 0x1D169, .width = 0 },
    .{ .start = 0x1D173, .end = 0x1D182, .width = 0 },
    .{ .start = 0x1D185, .end = 0x1D18B, .width = 0 },
    .{ .start = 0x1D1AA, .end = 0x1D1AD, .width = 0 },
    .{ .start = 0x1D242, .end = 0x1D244, .width = 0 },
    .{ .start = 0x1D25B, .end = 0x1D25C, .width = 0 },
    .{ .start = 0x1D300, .end = 0x1D356, .width = 2 },
    .{ .start = 0x1D360, .end = 0x1D376, .width = 2 },
    .{ .start = 0x1DA00, .end = 0x1DA36, .width = 0 },
    .{ .start = 0x1DA3B, .end = 0x1DA6C, .width = 0 },
    .{ .start = 0x1DA75, .end = 0x1DA75, .width = 0 },
    .{ .start = 0x1DA84, .end = 0x1DA84, .width = 0 },
    .{ .start = 0x1DA9B, .end = 0x1DA9F, .width = 0 },
    .{ .start = 0x1DAA1, .end = 0x1DAAF, .width = 0 },
    .{ .start = 0x1E000, .end = 0x1E006, .width = 0 },
    .{ .start = 0x1E008, .end = 0x1E018, .width = 0 },
    .{ .start = 0x1E01B, .end = 0x1E021, .width = 0 },
    .{ .start = 0x1E023, .end = 0x1E024, .width = 0 },
    .{ .start = 0x1E026, .end = 0x1E02A, .width = 0 },
    .{ .start = 0x1E08F, .end = 0x1E08F, .width = 0 },
    .{ .start = 0x1E130, .end = 0x1E136, .width = 0 },
    .{ .start = 0x1E2AE, .end = 0x1E2AE, .width = 0 },
    .{ .start = 0x1E2EC, .end = 0x1E2EF, .width = 0 },
    .{ .start = 0x1E4EC, .end = 0x1E4EF, .width = 0 },
    .{ .start = 0x1E5EE, .end = 0x1E5EF, .width = 0 },
    .{ .start = 0x1E6E3, .end = 0x1E6E3, .width = 0 },
    .{ .start = 0x1E6E6, .end = 0x1E6E6, .width = 0 },
    .{ .start = 0x1E6EE, .end = 0x1E6EF, .width = 0 },
    .{ .start = 0x1E6F5, .end = 0x1E6F5, .width = 0 },
    .{ .start = 0x1E8D0, .end = 0x1E8D6, .width = 0 },
    .{ .start = 0x1E944, .end = 0x1E94A, .width = 0 },
    .{ .start = 0x1F004, .end = 0x1F004, .width = 2 },
    .{ .start = 0x1F0CF, .end = 0x1F0CF, .width = 2 },
    .{ .start = 0x1F18E, .end = 0x1F18E, .width = 2 },
    .{ .start = 0x1F191, .end = 0x1F19A, .width = 2 },
    .{ .start = 0x1F1AE, .end = 0x1F1AE, .width = 2 },
    .{ .start = 0x1F1E6, .end = 0x1F202, .width = 2 },
    .{ .start = 0x1F210, .end = 0x1F23B, .width = 2 },
    .{ .start = 0x1F240, .end = 0x1F248, .width = 2 },
    .{ .start = 0x1F250, .end = 0x1F251, .width = 2 },
    .{ .start = 0x1F260, .end = 0x1F265, .width = 2 },
    .{ .start = 0x1F300, .end = 0x1F320, .width = 2 },
    .{ .start = 0x1F32D, .end = 0x1F335, .width = 2 },
    .{ .start = 0x1F337, .end = 0x1F37C, .width = 2 },
    .{ .start = 0x1F37E, .end = 0x1F393, .width = 2 },
    .{ .start = 0x1F3A0, .end = 0x1F3CA, .width = 2 },
    .{ .start = 0x1F3CF, .end = 0x1F3D3, .width = 2 },
    .{ .start = 0x1F3E0, .end = 0x1F3F0, .width = 2 },
    .{ .start = 0x1F3F4, .end = 0x1F3F4, .width = 2 },
    .{ .start = 0x1F3F8, .end = 0x1F43E, .width = 2 },
    .{ .start = 0x1F440, .end = 0x1F440, .width = 2 },
    .{ .start = 0x1F442, .end = 0x1F4FC, .width = 2 },
    .{ .start = 0x1F4FF, .end = 0x1F53D, .width = 2 },
    .{ .start = 0x1F54B, .end = 0x1F54E, .width = 2 },
    .{ .start = 0x1F550, .end = 0x1F567, .width = 2 },
    .{ .start = 0x1F57A, .end = 0x1F57A, .width = 2 },
    .{ .start = 0x1F595, .end = 0x1F596, .width = 2 },
    .{ .start = 0x1F5A4, .end = 0x1F5A4, .width = 2 },
    .{ .start = 0x1F5FB, .end = 0x1F64F, .width = 2 },
    .{ .start = 0x1F680, .end = 0x1F6C5, .width = 2 },
    .{ .start = 0x1F6CC, .end = 0x1F6CC, .width = 2 },
    .{ .start = 0x1F6D0, .end = 0x1F6D2, .width = 2 },
    .{ .start = 0x1F6D5, .end = 0x1F6D9, .width = 2 },
    .{ .start = 0x1F6DC, .end = 0x1F6DF, .width = 2 },
    .{ .start = 0x1F6EB, .end = 0x1F6EC, .width = 2 },
    .{ .start = 0x1F6F4, .end = 0x1F6FC, .width = 2 },
    .{ .start = 0x1F7DA, .end = 0x1F7DA, .width = 2 },
    .{ .start = 0x1F7E0, .end = 0x1F7EB, .width = 2 },
    .{ .start = 0x1F7F0, .end = 0x1F7F0, .width = 2 },
    .{ .start = 0x1F90C, .end = 0x1F93A, .width = 2 },
    .{ .start = 0x1F93C, .end = 0x1F945, .width = 2 },
    .{ .start = 0x1F947, .end = 0x1F9FF, .width = 2 },
    .{ .start = 0x1FA70, .end = 0x1FA7C, .width = 2 },
    .{ .start = 0x1FA80, .end = 0x1FAC6, .width = 2 },
    .{ .start = 0x1FAC8, .end = 0x1FAC8, .width = 2 },
    .{ .start = 0x1FACC, .end = 0x1FADD, .width = 2 },
    .{ .start = 0x1FADF, .end = 0x1FAEB, .width = 2 },
    .{ .start = 0x1FAEF, .end = 0x1FAFA, .width = 2 },
    .{ .start = 0x20000, .end = 0x2FFFD, .width = 2 },
    .{ .start = 0x30000, .end = 0x3FFFD, .width = 2 },
    .{ .start = 0xE0000, .end = 0xE0FFF, .width = 0 },
};

fn byteAt(s: []const u8, i: u64) u8 {
    return s[@intCast(i)];
}

fn clampLen(s: []const u8, raw: u64) u64 {
    const n: u64 = @intCast(s.len);
    return if (raw > n) n else raw;
}

fn lookupGcb(c: u32) Gcb {
    var lo: usize = 0;
    var hi: usize = gcb_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = gcb_ranges[mid];
        if (c < r.start) {
            hi = mid;
        } else if (c > r.end) {
            lo = mid + 1;
        } else {
            return r.class;
        }
    }
    return .other;
}

fn gcbOf(c: u32) Gcb {
    if (c < 0x80) {
        if (c == 0x0D) return .cr;
        if (c == 0x0A) return .lf;
        if (c <= 0x1F or c == 0x7F) return .control;
        return .other;
    }
    if (c >= 0xAC00 and c <= 0xD7A3) {
        return if ((c - 0xAC00) % 28 == 0) .lv else .lvt;
    }
    return lookupGcb(c);
}

fn lookupIncb(c: u32) Incb {
    var lo: usize = 0;
    var hi: usize = incb_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = incb_ranges[mid];
        if (c < r.start) {
            hi = mid;
        } else if (c > r.end) {
            lo = mid + 1;
        } else {
            return r.class;
        }
    }
    return .none;
}

fn incbOf(c: u32) Incb {
    if (c < 0x80) return .none;
    return lookupIncb(c);
}

fn isExtendedPictographic(c: u32) bool {
    if (c < 0x80) return false;
    var lo: usize = 0;
    var hi: usize = ep_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ep_ranges[mid];
        if (c < r.start) {
            hi = mid;
        } else if (c > r.end) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

fn charWidthStd(c: u32) u64 {
    var lo: usize = 0;
    var hi: usize = width_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = width_ranges[mid];
        if (c < r.start) {
            hi = mid;
        } else if (c > r.end) {
            lo = mid + 1;
        } else {
            return r.width;
        }
    }
    return 1;
}

/// Standalone code-point width, preserving Hangul filler U+1160 as 1 and lone regional
/// indicators as 1 per `ui.tokens.scalar_width`.
fn scalarWidth(c: u32) u64 {
    if (c >= 32 and c < 127) return 1;
    if (c == 0x1160 or (c >= 0x1F1E6 and c <= 0x1F1FF)) return 1;
    return charWidthStd(c);
}

fn isFitzpatrick(c: u32) bool {
    return c >= 0x1F3FB and c <= 0x1F3FF;
}

fn isDevanagariBase(c: u32) bool {
    return (c >= 0x0915 and c <= 0x0939) or
        (c >= 0x0958 and c <= 0x095F) or
        (c >= 0x0978 and c <= 0x097F) or
        c == 0x11B0A;
}

fn isDevanagariVirama(c: u32) bool {
    return c == 0x094D or c == 0x1CF5 or c == 0x1CF6;
}

fn isConjunctLinker(c: u32) bool {
    return incbOf(c) == .linker;
}

fn isHangulLead(c: u32) bool {
    return (c >= 0x1100 and c <= 0x115F) or (c >= 0xA960 and c <= 0xA97C);
}

const Decoded = struct { c: u32, len: u64 };

/// Lossy bounded UTF-8 decode: invalid or truncated prefixes become U+FFFD, consuming the
/// available prefix of a truncated sequence (matching `std.text.decode_char_bounded`).
fn decodeBounded(s: []const u8, at: u64, end: u64) Decoded {
    if (at >= end) return .{ .c = 0xFFFD, .len = 0 };
    const b0 = byteAt(s, at);
    if (b0 < 0x80) return .{ .c = b0, .len = 1 };
    const avail = end - at;
    var need: u64 = 0;
    var cp: u32 = 0;
    var min_cp: u32 = 0;
    if (b0 >= 0xC2 and b0 <= 0xDF) {
        need = 2;
        cp = b0 & 0x1F;
        min_cp = 0x80;
    } else if (b0 >= 0xE0 and b0 <= 0xEF) {
        need = 3;
        cp = b0 & 0x0F;
        min_cp = 0x800;
    } else if (b0 >= 0xF0 and b0 <= 0xF4) {
        need = 4;
        cp = b0 & 0x07;
        min_cp = 0x10000;
    } else {
        return .{ .c = 0xFFFD, .len = 1 };
    }
    if (avail < need) {
        var k: u64 = 1;
        while (k < avail) : (k += 1) {
            const bk = byteAt(s, at + k);
            if ((bk & 0xC0) != 0x80) break;
        }
        return .{ .c = 0xFFFD, .len = k };
    }
    var i: u64 = 1;
    while (i < need) : (i += 1) {
        const bi = byteAt(s, at + i);
        if ((bi & 0xC0) != 0x80) return .{ .c = 0xFFFD, .len = i };
        cp = (cp << 6) | (bi & 0x3F);
    }
    if (cp < min_cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) {
        return .{ .c = 0xFFFD, .len = need };
    }
    return .{ .c = cp, .len = need };
}

/// End byte offset of the extended grapheme cluster starting at `at` within `s[..limit]`.
/// Implements the Unicode 18.0.0 UAX #29 extended grapheme cluster rules, including GB9c
/// (`InCB=Linker InCB=Extend* × InCB=Consonant`), GB11 emoji ZWJ, and GB12/13 flags.
fn clusterEnd(s: []const u8, at: u64, limit_raw: u64) u64 {
    const limit = clampLen(s, limit_raw);
    if (at >= limit) return at;
    const b0 = byteAt(s, at);
    if (b0 < 0x80) {
        if (at + 1 >= limit) return at + 1;
        const b1 = byteAt(s, at + 1);
        if (b1 < 0x80) {
            if (b0 == '\r' and b1 == '\n') return at + 2;
            return at + 1;
        }
    }
    const d0 = decodeBounded(s, at, limit);
    if (d0.len == 0) return at;
    var prev_cls = gcbOf(d0.c);
    var ri_run: u64 = if (prev_cls == .ri) 1 else 0;
    var ep_state: EpState = if (isExtendedPictographic(d0.c)) .ep else .none;
    var after_linker_extend: bool = incbOf(d0.c) == .linker;
    var i: u64 = at + d0.len;
    while (i < limit) {
        const d = decodeBounded(s, i, limit);
        if (d.len == 0) break;
        const c = d.c;
        const cls = gcbOf(c);
        const inc = incbOf(c);
        const epc = isExtendedPictographic(c);
        const no_break = blk: {
            if (prev_cls == .cr and cls == .lf) break :blk true;
            if (prev_cls == .control or prev_cls == .cr or prev_cls == .lf) break :blk false;
            if (cls == .control or cls == .cr or cls == .lf) break :blk false;
            if (prev_cls == .l and (cls == .l or cls == .v or cls == .lv or cls == .lvt)) break :blk true;
            if ((prev_cls == .lv or prev_cls == .v) and (cls == .v or cls == .t)) break :blk true;
            if ((prev_cls == .lvt or prev_cls == .t) and cls == .t) break :blk true;
            if (cls == .extend or cls == .zwj) break :blk true;
            if (cls == .spacing_mark) break :blk true;
            if (prev_cls == .prepend) break :blk true;
            if (inc == .consonant and after_linker_extend) break :blk true;
            if (epc and ep_state == .ep_zwj) break :blk true;
            if (prev_cls == .ri and cls == .ri and (ri_run % 2 == 1)) break :blk true;
            break :blk false;
        };
        if (!no_break) return i;

        if (cls == .ri) {
            ri_run = if (prev_cls == .ri) ri_run + 1 else 1;
        } else {
            ri_run = 0;
        }
        if (epc) {
            ep_state = .ep;
        } else if (cls == .extend) {
            if (ep_state == .ep_zwj) ep_state = .none;
        } else if (cls == .zwj) {
            ep_state = if (ep_state == .ep) .ep_zwj else .none;
        } else {
            ep_state = .none;
        }
        if (inc == .linker) {
            after_linker_extend = true;
        } else if (inc == .extend) {
            // keep the state
        } else {
            after_linker_extend = false;
        }
        prev_cls = cls;
        i += d.len;
    }
    return limit;
}

/// Width of the first grapheme cluster of `s[at..end)` as computed by Blood's `std.text`
/// (which supplies the base width folded into `clusterWidthWith`).
fn baseWidth(s: []const u8, at: u64, end: u64) u64 {
    if (at >= end) return 0;
    const stop = clusterEnd(s, at, end);
    if (stop <= at) return 0;
    const d0 = decodeBounded(s, at, stop);
    if (d0.len == 0) return 0;
    var w = charWidthStd(d0.c);
    const allow_follower_max = w > 0;
    const first_ep = isExtendedPictographic(d0.c);
    var ep_state: EpState = if (first_ep) .ep else .none;
    var i: u64 = at + d0.len;
    while (i < stop) {
        const d = decodeBounded(s, i, stop);
        if (d.len == 0) break;
        const c = d.c;
        if (allow_follower_max and !isFitzpatrick(c)) {
            const cw = charWidthStd(c);
            if (cw > w) w = cw;
        }
        if (c == 0xFE0F and w == 1) w = 2;
        if (isFitzpatrick(c) and first_ep and w < 2) w = 2;
        const epc = isExtendedPictographic(c);
        if (epc) {
            if (ep_state == .ep_zwj and w < 2) w = 2;
            ep_state = .ep;
        } else {
            const cls = gcbOf(c);
            if (cls == .extend) {
                if (ep_state == .ep_zwj) ep_state = .none;
            } else if (cls == .zwj) {
                ep_state = if (ep_state == .ep) .ep_zwj else .none;
            } else {
                ep_state = .none;
            }
        }
        i += d.len;
    }
    return w;
}

fn clusterWidthJoined(s: []const u8, at: u64, end_raw: u64, is_wide_mode: bool) u64 {
    const end = clampLen(s, end_raw);
    if (at >= end) return 0;
    const d0 = decodeBounded(s, at, end);
    const c0 = d0.c;
    const w0 = scalarWidth(c0);
    if (d0.len == 0 or at + d0.len >= end) return w0;
    var w: u64 = w0;
    var has_w: bool = w0 > 0;
    var is_ri0: bool = c0 >= 0x1F1E6 and c0 <= 0x1F1FF;
    const is_hangul_l: bool = isHangulLead(c0);
    var has_linker: bool = isConjunctLinker(c0);
    var has_dev_linker: bool = isDevanagariVirama(c0);
    var should_widen: bool = false;
    const base_w: u64 = if (is_wide_mode or is_ri0) 0 else baseWidth(s, at, end);
    var i: u64 = at + d0.len;
    while (i < end) {
        const d = decodeBounded(s, i, end);
        if (d.len == 0) break;
        const c = d.c;
        const cw = scalarWidth(c);
        if (is_wide_mode and cw > 0 and !isFitzpatrick(c) and
            !(has_linker and c == 0x0930) and !(is_hangul_l and c == 0x1160))
        {
            should_widen = true;
        }
        if (c == 0x200D) {
            // ZWJ alone does not change width.
        } else if (c == 0xFE0F) {
            if (has_w and w == 1) w = 2;
        } else if (c == 0xFE0E) {
            // Text presentation selector keeps the current width.
        } else if (isConjunctLinker(c)) {
            has_linker = true;
            has_dev_linker = isDevanagariVirama(c);
            if (!has_w and cw > 0) {
                w = cw;
                has_w = true;
            }
        } else if (is_ri0 and c >= 0x1F1E6 and c <= 0x1F1FF) {
            if (w < 2) w = 2;
            has_w = true;
            is_ri0 = false;
        } else if (!has_w and cw > 0) {
            w = cw;
            has_w = true;
            if (has_linker and isDevanagariBase(c)) {
                has_linker = false;
                has_dev_linker = false;
            }
        } else if (isFitzpatrick(c)) {
            if (!is_wide_mode and base_w == 2) w = 2;
        } else if (has_linker and isDevanagariBase(c) and cw > 0) {
            if (has_dev_linker and c != 0x0930) w += cw;
            has_linker = false;
            has_dev_linker = false;
        }
        i += d.len;
    }
    if (is_wide_mode and should_widen and w < 2) w = 2;
    return if (!is_wide_mode and base_w > w) base_w else w;
}

/// Cell width of the grapheme cluster `text[at..end]` under `method`.
pub fn clusterWidthWith(text: []const u8, at: u64, end_raw: u64, method: WidthMethod) u64 {
    const end = clampLen(text, end_raw);
    if (at >= end) return 0;
    const span = end - at;
    if (span == 1) {
        const b = byteAt(text, at);
        if (b >= ' ' and b < 127) return 1;
        if (b == '\t') return 1;
    }
    const d0 = decodeBounded(text, at, end);
    const w0 = scalarWidth(d0.c);
    if (d0.len == 0 or at + d0.len >= end) return w0;
    if (method == .Wcwidth) {
        var sum: u64 = w0;
        var i: u64 = at + d0.len;
        while (i < end) {
            const d = decodeBounded(text, i, end);
            if (d.len == 0) break;
            sum +|= scalarWidth(d.c);
            i += d.len;
        }
        return sum;
    }
    if (method == .NoZwj) {
        var sum: u64 = 0;
        var p: u64 = at;
        while (p < end) {
            var pe: u64 = p;
            while (pe < end) {
                const d = decodeBounded(text, pe, end);
                if (d.len == 0 or d.c == 0x200D) break;
                pe += d.len;
            }
            if (pe > p) sum +|= clusterWidthJoined(text, p, pe, false);
            if (pe < end) {
                const dz = decodeBounded(text, pe, end);
                if (dz.len == 0) break;
                p = pe + dz.len;
            } else {
                p = end;
            }
        }
        return sum;
    }
    return clusterWidthJoined(text, at, end, method == .UnicodeWide);
}

/// Cell width of `text[from..to]` under `method`, with each tab counting as `tab_width`
/// cells. Saturates at `std.math.maxInt(u64)`.
pub fn strWidthRangeWith(text: []const u8, from: u64, to: u64, method: WidthMethod, tab_width: u64) u64 {
    const n: u64 = @intCast(text.len);
    if (from >= to or from >= n) return 0;
    const lim = if (to > n) n else to;
    var i: u64 = from;
    var total: u64 = 0;
    while (i < lim) {
        const b = byteAt(text, i);
        if (b == '\t') {
            total +|= tab_width;
            i += 1;
            continue;
        }
        const ce = clusterEnd(text, i, lim);
        if (ce <= i) break;
        total +|= clusterWidthWith(text, i, ce, method);
        i = ce;
    }
    return total;
}

/// Cell width of `text` under `method`, with each tab counting as one cell
/// (tabs render as a single space).
pub fn strWidthWith(text: []const u8, method: WidthMethod) u64 {
    return strWidthRangeWith(text, 0, @intCast(text.len), method, 1);
}

/// Cell width of `text` under `WidthMethod.Unicode`.
pub fn strWidth(text: []const u8) u64 {
    return strWidthWith(text, .Unicode);
}

/// Cell width of `text` under `WidthMethod.Unicode` (alias used by markdown/ui).
pub fn displayWidth(text: []const u8) u64 {
    return strWidthWith(text, .Unicode);
}

/// Byte length of the first grapheme cluster of `bytes`, or 1 for an empty string
/// (matching `haha.markdown.first_grapheme_len`).
pub fn firstGraphemeLen(bytes: []const u8) u64 {
    if (bytes.len == 0) return 1;
    const end = clusterEnd(bytes, 0, bytes.len);
    return if (end == 0) 1 else end;
}

/// Largest UTF-8 code-point boundary at or before `idx`, clamped to `bytes.len`.
pub fn floorCharBoundary(bytes: []const u8, idx: u64) u64 {
    const n: u64 = @intCast(bytes.len);
    var i = if (idx > n) n else idx;
    while (i > 0 and i < n and (byteAt(bytes, i) & 0xC0) == 0x80) : (i -= 1) {}
    return i;
}

/// Offset of the first invalid UTF-8 byte/sequence start, or `null` when `bytes` is valid.
pub fn utf8ErrorOffset(bytes: []const u8) ?usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const b0 = bytes[i];
        if (b0 < 0x80) {
            i += 1;
            continue;
        }
        var need: usize = 0;
        var cp: u32 = 0;
        var min_cp: u32 = 0;
        if (b0 >= 0xC2 and b0 <= 0xDF) {
            need = 2;
            cp = b0 & 0x1F;
            min_cp = 0x80;
        } else if (b0 >= 0xE0 and b0 <= 0xEF) {
            need = 3;
            cp = b0 & 0x0F;
            min_cp = 0x800;
        } else if (b0 >= 0xF0 and b0 <= 0xF4) {
            need = 4;
            cp = b0 & 0x07;
            min_cp = 0x10000;
        } else {
            return i;
        }
        if (i + need > bytes.len) return i;
        var k: usize = 1;
        while (k < need) : (k += 1) {
            const bk = bytes[i + k];
            if ((bk & 0xC0) != 0x80) return i;
            cp = (cp << 6) | (bk & 0x3F);
        }
        if (cp < min_cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF)) return i;
        i += need;
    }
    return null;
}

/// Whether `bytes` is well-formed UTF-8.
pub fn isValidUtf8(bytes: []const u8) bool {
    return utf8ErrorOffset(bytes) == null;
}

fn isStandaloneSpace(s: []const u8, at: u64, limit_raw: u64) bool {
    const limit = clampLen(s, limit_raw);
    if (at >= limit) return false;
    if (byteAt(s, at) != ' ') return false;
    return clusterEnd(s, at, limit) == at + 1;
}

fn isStandaloneSpaceEnd(s: []const u8, at: u64, cluster_end: u64) bool {
    const n: u64 = @intCast(s.len);
    return at < n and cluster_end > at and cluster_end - at == 1 and byteAt(s, at) == ' ';
}

fn spacesEnd(s: []const u8, from: u64, limit_raw: u64) u64 {
    const limit = clampLen(s, limit_raw);
    var i = from;
    while (i < limit and isStandaloneSpace(s, i, limit)) : (i += 1) {}
    return i;
}

fn spacesEndCapped(s: []const u8, from: u64, limit_raw: u64, cap: u64) u64 {
    const limit = clampLen(s, limit_raw);
    var i = from;
    while (i >= from and i - from <= cap and isStandaloneSpace(s, i, limit)) : (i += 1) {}
    return i;
}

fn joinsEllipsis(s: []const u8, at: u64, to: u64) bool {
    const n: u64 = @intCast(s.len);
    if (at >= to or at >= n or byteAt(s, at) < 128) return false;
    const d = decodeBounded(s, at, to);
    if (d.len == 0) return false;
    const cls = gcbOf(d.c);
    return cls == .extend or cls == .zwj or cls == .spacing_mark;
}

fn clusterJoinsFollowingEllipsis(s: []const u8, from: u64, end_raw: u64) bool {
    const end = clampLen(s, end_raw);
    if (from >= end or byteAt(s, end - 1) < 128) return false;
    var lead = end - 1;
    while (lead > from and (byteAt(s, lead) & 0xC0) == 0x80) : (lead -= 1) {}
    const d = decodeBounded(s, lead, end);
    if (d.len == 0 or lead + d.len < end) return false;
    return gcbOf(d.c) == .prepend;
}

fn trimFront(s: []const u8, at: u64, to: u64) u64 {
    var b = at;
    while (true) {
        if (isStandaloneSpace(s, b, to)) {
            b += 1;
        } else if (joinsEllipsis(s, b, to)) {
            const c = clusterEnd(s, b, to);
            if (c <= b) break;
            b = c;
        } else {
            break;
        }
    }
    return b;
}

fn headEndTrimmed(s: []const u8, from: u64, to_raw: u64, cols: u64, method: WidthMethod) u64 {
    const end = clampLen(s, to_raw);
    var i = from;
    var w: u64 = 0;
    var keep = from;
    while (i < end) {
        const c = clusterEnd(s, i, end);
        if (c <= i) break;
        const cw = clusterWidthWith(s, i, c, method);
        if (cw > cols - w) break;
        const drop = isStandaloneSpaceEnd(s, i, c) or clusterJoinsFollowingEllipsis(s, i, c);
        w += cw;
        if (!drop) keep = c;
        i = c;
    }
    return keep;
}

fn tailStart(s: []const u8, from: u64, to_raw: u64, total: u64, cols: u64, method: WidthMethod) u64 {
    const end = clampLen(s, to_raw);
    var i = from;
    var w = total;
    while (i < end and w > cols) {
        const c = clusterEnd(s, i, end);
        if (c <= i) break;
        const cw = clusterWidthWith(s, i, c, method);
        i = c;
        if (cw >= w) {
            w = 0;
        } else {
            w -= cw;
        }
    }
    return i;
}

const LineBreak = struct { end: u64, next: u64, cols: u64 };

fn atWrapEnd(s: []const u8, i: u64, limit: u64, stop_at_nl: bool) bool {
    if (i >= limit) return true;
    if (!stop_at_nl) return false;
    const b = byteAt(s, i);
    return b == '\n' or (b == '\r' and i + 1 < limit and byteAt(s, i + 1) == '\n');
}

fn wordFitsAlone(s: []const u8, from: u64, limit: u64, start_w: u64, max_cols: u64, method: WidthMethod, stop_at_nl: bool) bool {
    var p = from;
    var w = start_w;
    while (!atWrapEnd(s, p, limit, stop_at_nl)) {
        const b = byteAt(s, p);
        if (b == ' ' and isStandaloneSpace(s, p, limit)) return true;
        const c = clusterEnd(s, p, limit);
        if (c <= p) return true;
        const cw = if (c - p == 1 and b >= ' ' and b < 127) 1 else clusterWidthWith(s, p, c, method);
        if (cw > max_cols - w) return false;
        w += cw;
        p = c;
    }
    return true;
}

fn wrapBreakInner(s: []const u8, start: u64, limit_raw: u64, max_cols: u64, method: WidthMethod, stop_at_nl: bool) LineBreak {
    const limit = clampLen(s, limit_raw);
    if (start >= limit) return .{ .end = limit, .next = limit, .cols = 0 };
    if (max_cols == 0) {
        const next = clusterEnd(s, start, limit);
        return .{ .end = start, .next = next, .cols = 0 };
    }
    var i = start;
    var col: u64 = 0;
    var has_break = false;
    var break_end = start;
    var break_next = start;
    var break_col: u64 = 0;
    var indent_break = false;
    while (true) {
        if (atWrapEnd(s, i, limit, stop_at_nl)) {
            return .{ .end = i, .next = i, .cols = col };
        }
        if (byteAt(s, i) == ' ' and isStandaloneSpace(s, i, limit)) {
            const old_i = i;
            const old_col = col;
            const sp_end = if (col == 0) spacesEndCapped(s, i, limit, max_cols) else spacesEnd(s, i, limit);
            const sp_w = sp_end - old_i;
            const fits = sp_w <= max_cols - col;
            if (fits and atWrapEnd(s, sp_end, limit, stop_at_nl)) {
                i = sp_end;
                col = old_col + sp_w;
            } else if (fits and col == 0) {
                i = sp_end;
                col = sp_w;
                has_break = true;
                break_end = sp_end;
                break_next = sp_end;
                break_col = sp_w;
                indent_break = true;
            } else if (fits) {
                i = sp_end;
                col = old_col + sp_w;
                has_break = true;
                break_end = old_i;
                break_next = sp_end;
                break_col = old_col;
                indent_break = false;
            } else if (col > 0) {
                return .{ .end = old_i, .next = sp_end, .cols = old_col };
            } else {
                return .{ .end = old_i + max_cols, .next = old_i + max_cols, .cols = max_cols };
            }
        } else {
            const b = byteAt(s, i);
            const cl_end = clusterEnd(s, i, limit);
            const cw = if (cl_end - i == 1 and b >= ' ' and b < 127) 1 else clusterWidthWith(s, i, cl_end, method);
            if (cw <= max_cols - col) {
                i = cl_end;
                col += cw;
            } else if (has_break and !indent_break) {
                return .{ .end = break_end, .next = break_next, .cols = break_col };
            } else if (has_break and cw <= max_cols - (col - break_col) and
                wordFitsAlone(s, cl_end, limit, (col - break_col) + cw, max_cols, method, stop_at_nl))
            {
                return .{ .end = break_end, .next = break_next, .cols = break_col };
            } else if (col == 0) {
                const next = spacesEnd(s, cl_end, limit);
                return .{ .end = cl_end, .next = next, .cols = cw };
            } else {
                return .{ .end = i, .next = i, .cols = col };
            }
        }
    }
}

/// Steps one wrapped line of `text` starting at byte `at.*`, advancing `at.*` to the next
/// line's start (or `text.len + 1` once all lines have been yielded) and returning the line's
/// bytes (without its trailing newline; empty for blank lines).
pub fn nextWrappedLineWith(text: []const u8, maxCols: u64, at: *u64, method: WidthMethod) []const u8 {
    const n: u64 = @intCast(text.len);
    if (at.* > n) return text[text.len..];
    if (maxCols == 0) {
        const line_start = at.*;
        var para_end = line_start;
        while (para_end < n and byteAt(text, para_end) != '\n') : (para_end += 1) {}
        const content_end = if (para_end < n and para_end > line_start and byteAt(text, para_end - 1) == '\r')
            para_end - 1
        else
            para_end;
        at.* = if (para_end < n) para_end + 1 else n + 1;
        return text[@intCast(line_start)..@intCast(content_end)];
    }
    const line_start = at.*;
    const b = wrapBreakInner(text, line_start, n, maxCols, method, true);
    at.* = if (b.next >= n)
        n + 1
    else if (byteAt(text, b.next) == '\n')
        b.next + 1
    else if (byteAt(text, b.next) == '\r' and b.next + 1 < n and byteAt(text, b.next + 1) == '\n')
        b.next + 2
    else
        b.next;
    return text[@intCast(line_start)..@intCast(b.end)];
}

/// `nextWrappedLineWith` under `WidthMethod.Unicode`.
pub fn nextWrappedLine(text: []const u8, maxCols: u64, at: *u64) []const u8 {
    return nextWrappedLineWith(text, maxCols, at, .Unicode);
}

/// `text` trimmed to at most `width` cells under `method`. When the text fits it is returned
/// whole; otherwise the end (`Cut.Right`) or start (`Cut.Left`) gives way at grapheme cluster
/// boundaries, reserving one cell for the `…` callers append after the returned slice.
/// Width 0 always returns an empty slice.
pub fn fitWith(text: []const u8, width: u64, cut: Cut, method: WidthMethod) []const u8 {
    if (width == 0) return text[0..0];
    const n: u64 = @intCast(text.len);
    const total = strWidthRangeWith(text, 0, n, method, 1);
    if (total <= width) return text;
    if (cut == .Right) {
        const head = headEndTrimmed(text, 0, n, width - 1, method);
        return text[0..@intCast(head)];
    } else {
        const room = width - 1;
        const tail_raw = tailStart(text, 0, n, total, room, method);
        const tail = trimFront(text, tail_raw, n);
        return text[@intCast(tail)..];
    }
}

/// `fitWith` under `WidthMethod.Unicode`.
pub fn fit(text: []const u8, width: u64, cut: Cut) []const u8 {
    return fitWith(text, width, cut, .Unicode);
}

test "utf8 validation, error offsets, boundaries, and first grapheme" {
    const t = std.testing;
    try t.expect(isValidUtf8("hello"));
    try t.expect(isValidUtf8("héllo 世界 ⚠️ 🇺🇸"));
    try t.expect(isValidUtf8(""));
    try t.expect(!isValidUtf8("\xFF"));
    try t.expect(!isValidUtf8("a\xFFb"));
    try t.expect(!isValidUtf8("\xC0\xAF")); // overlong
    try t.expect(!isValidUtf8("\xED\xA0\x80")); // surrogate
    try t.expect(!isValidUtf8("\xE4\xB8")); // truncated

    try t.expectEqual(@as(?usize, null), utf8ErrorOffset("ok 世界"));
    try t.expectEqual(@as(?usize, 0), utf8ErrorOffset("\xFF"));
    try t.expectEqual(@as(?usize, 1), utf8ErrorOffset("a\xFFb"));
    try t.expectEqual(@as(?usize, 0), utf8ErrorOffset("\xE4\xB8"));
    try t.expectEqual(@as(?usize, 2), utf8ErrorOffset("ab\xED\xA0\x80"));

    // floorCharBoundary lands on a code-point start or the end.
    try t.expectEqual(@as(u64, 0), floorCharBoundary("éx", 1));
    try t.expectEqual(@as(u64, 2), floorCharBoundary("éx", 2));
    try t.expectEqual(@as(u64, 3), floorCharBoundary("éx", 3));
    try t.expectEqual(@as(u64, 3), floorCharBoundary("éx", 99));
    try t.expectEqual(@as(u64, 5), floorCharBoundary("a中b", 5));
    try t.expectEqual(@as(u64, 4), floorCharBoundary("a中b", 4));

    try t.expectEqual(@as(u64, 1), firstGraphemeLen(""));
    try t.expectEqual(@as(u64, 1), firstGraphemeLen("abc"));
    try t.expectEqual(@as(u64, 6), firstGraphemeLen("⚠️x"));
    try t.expectEqual(@as(u64, 2), firstGraphemeLen("éx"));
    try t.expectEqual(@as(u64, 3), firstGraphemeLen("e\u{0301}x"));
    try t.expectEqual(@as(u64, 3), firstGraphemeLen("中x"));
}

test "display width: ASCII, box, braille, CJK, combining marks, and variation selectors" {
    const t = std.testing;
    try t.expectEqual(@as(u64, 5), displayWidth("hello"));
    try t.expectEqual(@as(u64, 0), displayWidth(""));
    try t.expectEqual(@as(u64, 1), displayWidth("─"));
    try t.expectEqual(@as(u64, 2), displayWidth("│╭"));
    try t.expectEqual(@as(u64, 1), displayWidth("⠋"));
    try t.expectEqual(@as(u64, 4), displayWidth("世界"));
    try t.expectEqual(@as(u64, 6), displayWidth("ab東京"));
    try t.expectEqual(@as(u64, 1), displayWidth("e\u{0301}"));
    try t.expectEqual(@as(u64, 0), displayWidth("\u{0301}"));
    try t.expectEqual(@as(u64, 1), displayWidth("⚠"));
    try t.expectEqual(@as(u64, 2), displayWidth("⚠️"));
    try t.expectEqual(@as(u64, 1), displayWidth("❤︎"));
    try t.expectEqual(@as(u64, 2), displayWidth("❤️"));
    try t.expectEqual(@as(u64, 2), displayWidth("#\u{FE0F}"));
    try t.expectEqual(@as(u64, 0), displayWidth("\u{0301}\u{0308}"));
    try t.expectEqual(@as(u64, 0), displayWidth("\x00"));
}

test "width methods: emoji ZWJ, modifiers, flags, Devanagari, Hangul, tabs, saturation" {
    const t = std.testing;
    const u = WidthMethod.Unicode;
    const wc = WidthMethod.Wcwidth;
    const nz = WidthMethod.NoZwj;
    const uw = WidthMethod.UnicodeWide;

    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    try t.expectEqual(@as(u64, 2), strWidthWith(family, u));
    try t.expectEqual(@as(u64, 6), strWidthWith(family, wc));
    try t.expectEqual(@as(u64, 6), strWidthWith(family, nz));
    try t.expectEqual(@as(u64, 2), strWidthWith(family, uw));

    try t.expectEqual(@as(u64, 1), strWidthWith("\u{1F1FA}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{1F1FA}", wc));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F1FA}\u{1F1F8}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F1FA}\u{1F1F8}", wc));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F1FA}\u{1F1F8}", nz));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F1FA}\u{1F1F8}", uw));
    try t.expectEqual(@as(u64, 4), strWidthWith("\u{1F1FA}\u{1F1F8}\u{1F1FA}\u{1F1F8}", u));
    try t.expectEqual(@as(u64, 3), strWidthWith("\u{1F1FA}\u{1F1F8}\u{1F1FA}", u));

    try t.expectEqual(@as(u64, 1), strWidthWith("a\u{1F3FB}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{261D}\u{1F3FB}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{261D}\u{1F3FB}", uw));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F600}\u{1F3FB}", u));

    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F468}\u{200D}\u{1F469}", u));
    try t.expectEqual(@as(u64, 4), strWidthWith("\u{1F468}\u{200D}\u{1F469}", wc));
    try t.expectEqual(@as(u64, 4), strWidthWith("\u{1F468}\u{200D}\u{1F469}", nz));
    try t.expectEqual(@as(u64, 4), strWidthWith("\u{2764}\u{FE0F}\u{200D}\u{1F525}", nz));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{2764}\u{FE0F}\u{200D}\u{1F525}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F441}\u{FE0E}\u{200D}\u{1F5E8}\u{FE0E}", nz));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F441}\u{FE0E}\u{200D}\u{1F5E8}\u{FE0E}", u));
    try t.expectEqual(@as(u64, 3), strWidthWith("\u{2764}\u{FE0E}\u{200D}\u{1F525}", nz));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{2764}\u{FE0E}\u{200D}\u{1F525}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1F468}\u{200D}", nz));

    try t.expectEqual(@as(u64, 2), strWidthWith("\u{2764}\u{FE0F}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{2764}\u{FE0E}", u));

    // Devanagari / Vedic / Hangul cases from the Blood corpus.
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{0915}\u{094D}\u{0924}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{091C}\u{094D}\u{091E}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{0915}\u{094D}\u{200D}\u{0937}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1CF5}\u{0915}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{0915}\u{094D}\u{0930}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{0915}\u{094D}\u{0930}", uw));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{094D}\u{0915}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{094D}\u{0915}", uw));
    try t.expectEqual(@as(u64, 1), clusterWidthWith("\u{094D}\u{0915}", 0, 6, u));
    try t.expectEqual(@as(u64, 2), clusterWidthWith("\u{094D}\u{0915}", 0, 6, uw));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{094D}\u{0308}\u{0915}", uw));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{094D}\u{0308}\u{0915}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{0301}\u{093E}", uw));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{0301}\u{093E}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{0600}\u{1CF5}", uw));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{0600}\u{1CF5}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{094D}\u{0930}", uw));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{094D}\u{0915}\u{094D}\u{0924}", uw));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{094D}\u{0915}\u{094D}\u{0930}", uw));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{094D}\u{0915}\u{094D}\u{0930}", u));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{1161}\u{1160}", u));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1161}\u{1160}", uw));
    try t.expectEqual(@as(u64, 0), strWidthWith("\u{0301}\u{0308}", uw));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1100}\u{1160}", uw));
    try t.expectEqual(@as(u64, 2), strWidthWith("\u{1100}\u{1160}", u));
    try t.expectEqual(@as(u64, 3), strWidthWith("a\u{1160}b", u));
    try t.expectEqual(@as(u64, 3), strWidthWith("a\u{1160}b", nz));
    try t.expectEqual(@as(u64, 3), strWidthWith("a\u{1160}b", uw));
    try t.expectEqual(@as(u64, 1), strWidthWith("\u{0600} ", u));

    // Tab width and saturation.
    try t.expectEqual(@as(u64, 6), strWidthRangeWith("a\tb", 0, 3, u, 4));
    try t.expectEqual(@as(u64, 3), strWidthWith("a\tb", u));
    const max = std.math.maxInt(u64);
    try t.expectEqual(max, strWidthRangeWith("\t", 0, 1, u, max));
    try t.expectEqual(max, strWidthRangeWith("\ta", 0, 2, u, max));
    try t.expectEqual(max, strWidthRangeWith("\t\t", 0, 2, u, max));
    try t.expectEqual(max, strWidthRangeWith("\t\u{1F600}", 0, 5, u, max));
    try t.expectEqual(max, strWidthRangeWith("a\tb", 0, 3, u, max - 1));

    // Ranges clamp and reversed ranges are empty.
    try t.expectEqual(@as(u64, 0), strWidthRangeWith("abc", 5, 2, u, 0));
    try t.expectEqual(@as(u64, 3), strWidthRangeWith("abc", 0, 99, u, 0));
}

test "clusterWidthWith handles truncated prefixes and matches range widths" {
    const t = std.testing;
    const u = WidthMethod.Unicode;
    const uw = WidthMethod.UnicodeWide;
    const nz = WidthMethod.NoZwj;
    const wc = WidthMethod.Wcwidth;

    try t.expectEqual(@as(u64, 1), clusterWidthWith("\u{4E2D}", 0, 1, u));
    try t.expectEqual(@as(u64, 1), clusterWidthWith("\u{4E2D}", 0, 2, u));
    try t.expectEqual(@as(u64, 2), clusterWidthWith("\u{4E2D}", 0, 3, u));
    try t.expectEqual(@as(u64, 1), clusterWidthWith("#\u{FE0F}", 0, 2, u));
    try t.expectEqual(@as(u64, 2), clusterWidthWith("#\u{FE0F}", 0, 4, u));
    try t.expectEqual(@as(u64, 1), clusterWidthWith("\u{2764}\u{FE0F}", 0, 4, u));
    try t.expectEqual(@as(u64, 2), clusterWidthWith("\u{2764}\u{FE0F}", 0, 6, u));
    try t.expectEqual(@as(u64, 1), clusterWidthWith("a", 0, 99, u));
    try t.expectEqual(@as(u64, 0), clusterWidthWith("a", 0, 0, u));

    const a = "\u{2764}\u{FE0E}\u{200D}\u{1F525}";
    try t.expectEqual(@as(u64, 1), strWidthRangeWith(a, 0, 6, u, 0));
    try t.expectEqual(@as(u64, 2), strWidthRangeWith("\u{2764}\u{FE0F}\u{200D}\u{1F525}", 0, 6, u, 0));
    try t.expectEqual(@as(u64, 1), strWidthRangeWith("e\u{0301}\u{FE0F}", 0, 3, u, 0));
    try t.expectEqual(
        strWidthRangeWith("#\u{FE0E}", 0, 3, u, 0),
        strWidthRangeWith("#\u{FE0F}", 0, 3, u, 0),
    );

    // Width methods do not change basic cluster boundaries.
    try t.expectEqual(@as(u64, 2), clusterWidthWith("\u{1F468}\u{200D}\u{1F469}", 0, 11, uw));
    try t.expectEqual(@as(u64, 4), clusterWidthWith("\u{1F468}\u{200D}\u{1F469}", 0, 11, wc));
    try t.expectEqual(@as(u64, 4), clusterWidthWith("\u{1F468}\u{200D}\u{1F469}", 0, 11, nz));
}

test "nextWrappedLineWith: CRLF paragraphs, trailing spaces, empty lines, bare CR" {
    const t = std.testing;
    const s1 = "abcd efgh\r\nij\r\n";
    var at1: u64 = 0;
    try t.expectEqualStrings("abcd", nextWrappedLine(s1, 6, &at1));
    try t.expectEqual(@as(u64, 5), at1);
    try t.expectEqualStrings("efgh", nextWrappedLine(s1, 6, &at1));
    try t.expectEqual(@as(u64, 11), at1);
    try t.expectEqualStrings("ij", nextWrappedLine(s1, 6, &at1));
    try t.expectEqual(@as(u64, 15), at1);
    try t.expectEqualStrings("", nextWrappedLine(s1, 6, &at1));
    try t.expectEqual(@as(u64, 16), at1);
    try t.expectEqualStrings("", nextWrappedLine(s1, 6, &at1));
    try t.expectEqual(@as(u64, 16), at1);

    const s2 = "ab \r\ncd";
    var at2: u64 = 0;
    try t.expectEqualStrings("ab ", nextWrappedLine(s2, 3, &at2));
    try t.expectEqual(@as(u64, 5), at2);
    try t.expectEqualStrings("cd", nextWrappedLine(s2, 3, &at2));
    try t.expectEqual(@as(u64, 8), at2);

    const s3 = "ab  \r\ncd";
    var at3: u64 = 0;
    try t.expectEqualStrings("ab", nextWrappedLine(s3, 3, &at3));
    try t.expectEqual(@as(u64, 6), at3);
    try t.expectEqualStrings("cd", nextWrappedLine(s3, 3, &at3));
    try t.expectEqual(@as(u64, 9), at3);

    const s4 = "   \r\nx";
    var at4: u64 = 0;
    try t.expectEqualStrings("  ", nextWrappedLine(s4, 2, &at4));
    try t.expectEqual(@as(u64, 2), at4);
    try t.expectEqualStrings(" ", nextWrappedLine(s4, 2, &at4));
    try t.expectEqual(@as(u64, 5), at4);
    try t.expectEqualStrings("x", nextWrappedLine(s4, 2, &at4));
    try t.expectEqual(@as(u64, 7), at4);

    const s5 = "\r\na\r\r\nb\rc";
    var at5: u64 = 0;
    try t.expectEqualStrings("", nextWrappedLine(s5, 10, &at5));
    try t.expectEqual(@as(u64, 2), at5);
    try t.expectEqualStrings("a\r", nextWrappedLine(s5, 10, &at5));
    try t.expectEqual(@as(u64, 6), at5);
    try t.expectEqualStrings("b\rc", nextWrappedLine(s5, 10, &at5));
    try t.expectEqual(@as(u64, 10), at5);

    const s6 = "ab\r\ncd\r";
    var at6: u64 = 0;
    try t.expectEqualStrings("ab", nextWrappedLine(s6, 0, &at6));
    try t.expectEqual(@as(u64, 4), at6);
    try t.expectEqualStrings("cd\r", nextWrappedLine(s6, 0, &at6));
    try t.expectEqual(@as(u64, 8), at6);
}

test "nextWrappedLineWith: word breaks, hard breaks, CJK, combining clusters, and newlines" {
    const t = std.testing;
    const u = WidthMethod.Unicode;

    // Word boundary when possible.
    var at: u64 = 0;
    const s = "one two three";
    try t.expectEqualStrings("one", nextWrappedLine(s, 5, &at));
    try t.expectEqualStrings("two", nextWrappedLine(s, 5, &at));
    try t.expectEqualStrings("three", nextWrappedLine(s, 5, &at));
    try t.expectEqual(@as(u64, @intCast(s.len)) + 1, at);

    // Hard break an unbroken run on cluster boundaries.
    at = 0;
    try t.expectEqualStrings("abc", nextWrappedLine("abcdefg", 3, &at));
    try t.expectEqualStrings("def", nextWrappedLine("abcdefg", 3, &at));
    try t.expectEqualStrings("g", nextWrappedLine("abcdefg", 3, &at));

    // Width 1 hard breaks ASCII chars.
    at = 0;
    try t.expectEqualStrings("a", nextWrappedLine("abc", 1, &at));
    try t.expectEqualStrings("b", nextWrappedLine("abc", 1, &at));
    try t.expectEqualStrings("c", nextWrappedLine("abc", 1, &at));

    // CJK width 2: one glyph takes a line even at width 1, and trailing spaces are dropped.
    at = 0;
    try t.expectEqualStrings("界", nextWrappedLine("界 ", 1, &at));
    try t.expectEqual(@as(u64, 5), at);
    at = 0;
    try t.expectEqualStrings("界", nextWrappedLine("界   x", 1, &at));
    try t.expectEqual(@as(u64, 6), at);
    try t.expectEqualStrings("x", nextWrappedLine("界   x", 1, &at));
    try t.expectEqual(@as(u64, 8), at);

    // Width 2 fits a wide glyph exactly; width 3 plus ASCII.
    at = 0;
    try t.expectEqualStrings("世界", nextWrappedLine("世界x", 4, &at));
    try t.expectEqualStrings("x", nextWrappedLine("世界x", 4, &at));
    at = 0;
    try t.expectEqualStrings("世", nextWrappedLine("世界", 3, &at));
    try t.expectEqualStrings("界", nextWrappedLine("世界", 3, &at));

    // Combining clusters never split.
    at = 0;
    const comb = "a\u{0301}b";
    try t.expectEqualStrings("a\u{0301}", nextWrappedLine(comb, 1, &at));
    try t.expectEqualStrings("b", nextWrappedLine(comb, 1, &at));

    // Wide emoji cluster stays whole.
    at = 0;
    try t.expectEqualStrings("⚠️", nextWrappedLine("⚠️x", 2, &at));
    try t.expectEqualStrings("x", nextWrappedLine("⚠️x", 2, &at));

    // Explicit newlines and blank lines.
    at = 0;
    const nl = "a\n\nb";
    try t.expectEqualStrings("a", nextWrappedLineWith(nl, 10, &at, u));
    try t.expectEqualStrings("", nextWrappedLineWith(nl, 10, &at, u));
    try t.expectEqualStrings("b", nextWrappedLineWith(nl, 10, &at, u));
    try t.expectEqual(@as(u64, 5), at);

    // Width 0 yields whole paragraphs.
    at = 0;
    try t.expectEqualStrings("a b c", nextWrappedLineWith("a b c\nd e", 0, &at, u));
    try t.expectEqualStrings("d e", nextWrappedLineWith("a b c\nd e", 0, &at, u));
}

test "nextWrappedLineWith: leading spaces and prefix-block word fits" {
    const t = std.testing;
    // Leading spaces keep as many as fit; a far too long word still hard-breaks.
    var at: u64 = 0;
    const s = "  hello";
    try t.expectEqualStrings("  ", nextWrappedLine(s, 2, &at));
    try t.expectEqualStrings("he", nextWrappedLine(s, 2, &at));
    try t.expectEqualStrings("ll", nextWrappedLine(s, 2, &at));
    try t.expectEqualStrings("o", nextWrappedLine(s, 2, &at));

    // A short word after leading spaces starts whole on the next line.
    at = 0;
    try t.expectEqualStrings("  ", nextWrappedLine("  hi", 2, &at));
    try t.expectEqualStrings("hi", nextWrappedLine("  hi", 2, &at));

    // Word too wide breaks mid-word after the last fitting cluster.
    at = 0;
    const w = "ab cdef";
    try t.expectEqualStrings("ab", nextWrappedLine(w, 4, &at));
    try t.expectEqualStrings("cdef", nextWrappedLine(w, 4, &at));

    // Space followed by combining mark is one cluster and never split.
    at = 0;
    const sc = "a \u{0301}b";
    try t.expectEqualStrings("a", nextWrappedLine(sc, 1, &at));
    try t.expectEqualStrings(" \u{0301}", nextWrappedLine(sc, 1, &at));
    try t.expectEqualStrings("b", nextWrappedLine(sc, 1, &at));
}

test "fitWith/fit: width zero, whole fits, right and left cuts" {
    const t = std.testing;
    const u = WidthMethod.Unicode;

    // Width zero is always empty, including zero-cell combining marks.
    try t.expectEqualStrings("", fitWith("toolong", 0, .Right, u));
    try t.expectEqualStrings("", fitWith("toolong", 0, .Left, u));
    try t.expectEqualStrings("", fitWith("", 0, .Right, u));
    try t.expectEqualStrings("", fitWith("\u{0301}", 0, .Right, u));
    try t.expectEqualStrings("", fitWith("\u{0301}", 0, .Left, u));

    // Whole strings fit unchanged.
    try t.expectEqualStrings("short", fit("short", 5, .Right));
    try t.expectEqualStrings("short", fit("short", 99, .Left));
    try t.expectEqualStrings("ab東京", fit("ab東京", 6, .Right));

    // Cut.Right leaves the visible head, reserving one cell for the omitted ellipsis.
    try t.expectEqualStrings("one two", fitWith("one two three", 9, .Right, u));
    try t.expectEqualStrings("", fitWith("toolong", 1, .Right, u));
    try t.expectEqualStrings("ab東", fitWith("ab東京", 5, .Right, u));
    try t.expectEqualStrings("ab", fitWith("ab東京", 4, .Right, u));
    try t.expectEqualStrings("e\u{0301}t", fitWith("e\u{0301}tude", 3, .Right, u));
    try t.expectEqualStrings("one two", fit("one two three", 9, .Right));

    // Cut.Left leaves the visible tail.
    try t.expectEqualStrings("o three", fitWith("one two three", 8, .Left, u));
    try t.expectEqualStrings("three", fitWith("one two three", 7, .Left, u));
    try t.expectEqualStrings("京", fitWith("ab東京", 4, .Left, u));
    try t.expectEqualStrings("", fitWith("toolong", 1, .Left, u));

    // Space followed by combining mark stays intact at a cut.
    const sc = "abc \u{0301}x";
    try t.expectEqualStrings(" \u{0301}x", fitWith(sc, 3, .Left, u));
    try t.expectEqualStrings(" \u{0301}x", fit(sc, 3, .Left));

    // Fitted slices are measured at no more than the requested width (and leave room for …).
    const tr = fitWith("one two three", 9, .Right, u);
    try t.expect(strWidthWith(tr, u) <= 8);
    const tl = fitWith("one two three", 7, .Left, u);
    try t.expect(strWidthWith(tl, u) <= 6);

    // Wide cluster that would straddle the edge is dropped whole.
    const tr_cjk = fitWith("ab東京", 5, .Right, u);
    try t.expectEqualStrings("ab東", tr_cjk);
    try t.expect(strWidthWith(tr_cjk, u) == 4);
}

test "wrap and fit obey selected WidthMethod" {
    const t = std.testing;
    const family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}";
    try t.expectEqualStrings(family, fitWith(family, 2, .Right, .Unicode));
    try t.expectEqualStrings("", fitWith(family, 2, .Right, .Wcwidth));
    try t.expectEqualStrings(family, fitWith(family, 6, .Right, .Wcwidth));

    var at: u64 = 0;
    const both = "hi " ++ family;
    try t.expectEqualStrings("hi " ++ family, nextWrappedLineWith(both, 6, &at, .Unicode));
    try t.expectEqual(@as(u64, both.len + 1), at);
    at = 0;
    try t.expectEqualStrings("hi", nextWrappedLineWith(both, 6, &at, .Wcwidth));
    try t.expectEqual(@as(u64, 3), at);

    var tab_at: u64 = 0;
    try t.expectEqualStrings("a\t", nextWrappedLineWith("a\tb", 2, &tab_at, .Unicode));
    try t.expectEqualStrings("b", nextWrappedLineWith("a\tb", 2, &tab_at, .Unicode));
}

fn expectWidthMatrix(s: []const u8, u_w: u64, wc_w: u64, nz_w: u64, uw_w: u64) !void {
    const t = std.testing;
    const methods = [_]WidthMethod{ .Unicode, .Wcwidth, .NoZwj, .UnicodeWide };
    const wants = [_]u64{ u_w, wc_w, nz_w, uw_w };
    for (methods, wants) |m, want| {
        try t.expectEqual(want, strWidthWith(s, m));
    }
}

test "reference width matrix: regional indicators, presentation selectors, modifiers, and joiners" {
    const t = std.testing;
    try expectWidthMatrix("", 0, 0, 0, 0);
    try expectWidthMatrix("\u{1F1FA}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{0301}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{FE0E}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{FE0F}", 2, 1, 2, 2);
    try expectWidthMatrix("\u{1F1FA}\u{200D}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{200C}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{1F3FB}", 1, 3, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{FE0E}\u{0301}\u{200D}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F1FA}\u{200D}\u{FE0F}", 2, 1, 1, 2);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}\u{0301}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}\u{FE0E}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}\u{1F3FB}", 2, 4, 2, 2);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}\u{1F1EF}", 3, 3, 3, 3);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}\u{1F1EF}\u{0301}", 3, 3, 3, 3);
    try expectWidthMatrix("\u{1F1FA}\u{1F1F8}\u{1F1EF}\u{1F1F5}", 4, 4, 4, 4);
    try expectWidthMatrix("\u{1F1FA}\u{0301}\u{1F1F8}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{1F1FA}\u{200D}\u{1F1F8}", 2, 2, 2, 2);

    try expectWidthMatrix("e\u{0301}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{6F22}\u{0301}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{2764}\u{FE0E}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{2764}\u{FE0F}", 2, 1, 2, 2);
    try expectWidthMatrix("\u{1F600}\u{FE0E}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{1F600}\u{FE0F}", 2, 2, 2, 2);
    try expectWidthMatrix("\u{1F468}\u{200D}\u{1F469}", 2, 4, 4, 2);
    try expectWidthMatrix("\u{2764}\u{200D}\u{1F525}", 2, 3, 3, 2);
    try expectWidthMatrix("a\u{200D}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{2764}\u{200D}", 1, 1, 1, 1);
    try expectWidthMatrix("\u{1F468}\u{200D}", 2, 2, 2, 2);
    try expectWidthMatrix("a\u{1F3FB}", 1, 3, 1, 1);
    try expectWidthMatrix("\u{261D}\u{1F3FB}", 2, 3, 2, 1);
    try expectWidthMatrix("\u{1F44B}\u{1F3FB}", 2, 4, 2, 2);
    try expectWidthMatrix("\u{0600}\u{6F22}", 2, 3, 2, 2);
    try expectWidthMatrix("\u{0600}\u{0930}", 1, 2, 1, 2);
    try expectWidthMatrix("\u{0600} ", 1, 2, 1, 2);
    try expectWidthMatrix("\u{0600}\u{0601}\u{4E2D}", 2, 4, 2, 2);

    // Printable ASCII, controls, and plain_w1 scalars across all methods.
    for (32..127) |b| {
        const ch = [_]u8{@intCast(b)};
        try expectWidthMatrix(&ch, 1, 1, 1, 1);
        try t.expectEqual(@as(u64, 1), clusterWidthWith(&ch, 0, 99, .Unicode));
    }
    for ([_][]const u8{ "\x00", "\n", "\r", "\x1f", "\x7f" }) |ctrl| {
        try expectWidthMatrix(ctrl, 0, 0, 0, 0);
    }
    try expectWidthMatrix("\t", 1, 1, 1, 1);
    for ([_]WidthMethod{ .Unicode, .Wcwidth, .NoZwj, .UnicodeWide }) |m| {
        try t.expectEqual(@as(u64, 1), clusterWidthWith("\t", 0, 99, m));
    }
    try expectWidthMatrix(" \u{FE0F}", 2, 1, 2, 2);
    try expectWidthMatrix("1\u{FE0F}\u{20E3}", 2, 1, 2, 2);
    try t.expectEqual(@as(u64, 2), clusterWidthWith("1\u{FE0F}\u{20E3}", 0, 7, .Unicode));

    try t.expectEqual(@as(u64, 25), strWidthWith("–—‘’“”•…‹›⋯✓✗⠀⠿⣿─│┃▀█·éΩЯ", .Unicode));
}

test "reference fit and wrap edges: Prepend clusters, soft hyphens, and leading spaces" {
    const t = std.testing;
    const u = WidthMethod.Unicode;

    // Soft hyphen + variation selector: the visible slice is empty; the ellipsis stands alone.
    try t.expectEqualStrings("", fitWith("x\u{AD}\u{FE0F}", 1, .Right, u));
    try t.expectEqualStrings("", fitWith("x\u{AD}\u{FE0F}", 1, .Left, u));
    try t.expectEqualStrings("x\u{AD}\u{FE0F}", fitWith("x\u{AD}\u{FE0F}", 2, .Left, u));
    try t.expectEqualStrings("y", fitWith("x\u{AD}\u{FE0F}y", 2, .Left, u));
    try t.expectEqualStrings("y", fitWith("x\u{AD}\u{0301}y", 2, .Left, u));
    try t.expectEqualStrings("\u{1F680}", fitWith("x\u{AD}\u{200D}\u{1F680}", 3, .Left, u));
    try t.expectEqualStrings(" \u{0301}y", fitWith("x\u{AD} \u{0301}y", 3, .Left, u));

    // Prepend cluster handling and trailing-space dropping.
    try t.expectEqualStrings("", fitWith("\u{0600}\u{00AD}x", 2, .Right, u));
    try t.expectEqualStrings("\u{0600}a", fitWith("\u{0600}a", 2, .Right, u));
    try t.expectEqualStrings("\u{0600}a", fitWith("\u{0600}abc", 2, .Right, u));
    try t.expectEqualStrings("\u{0600}\u{00AD}", fitWith("\u{0600}\u{00AD}xx", 3, .Right, u));
    try t.expectEqualStrings("a", fitWith("a\u{0600}\u{00AD}x", 3, .Right, u));
    try t.expectEqualStrings("a", fitWith("a \u{0600}\u{00AD}x", 4, .Right, u));
    try t.expectEqualStrings("· baz", fitWith("foo · bar · baz", 7, .Left, u));

    // Leading spaces: first line keeps spaces alone unless the following word does not fit.
    var at: u64 = 0;
    try t.expectEqualStrings("    ", nextWrappedLine("    hello", 8, &at));
    try t.expectEqualStrings("hello", nextWrappedLine("    hello", 8, &at));
    at = 0;
    try t.expectEqualStrings("    very", nextWrappedLine("    verylongword", 8, &at));
    try t.expectEqualStrings("longword", nextWrappedLine("    verylongword", 8, &at));
    at = 0;
    try t.expectEqualStrings("    a", nextWrappedLine("    a bcde", 8, &at));
    try t.expectEqualStrings("bcde", nextWrappedLine("    a bcde", 8, &at));

    // Width method controls wrapping.
    const couple = "\u{1F468}\u{200D}\u{1F469}";
    at = 0;
    try t.expectEqualStrings(couple, nextWrappedLineWith(couple, 3, &at, .Wcwidth));
    try t.expectEqual(@as(u64, 12), at);
    at = 0;
    try t.expectEqualStrings(couple, nextWrappedLineWith(couple, 3, &at, .Unicode));
    try t.expectEqual(@as(u64, 12), at);

    const with_a = couple ++ " a";
    at = 0;
    try t.expectEqualStrings(couple, nextWrappedLineWith(with_a, 3, &at, .Unicode));
    try t.expectEqual(@as(u64, 12), at);
    try t.expectEqualStrings("a", nextWrappedLineWith(with_a, 3, &at, .Unicode));
    try t.expectEqual(@as(u64, 14), at);

    const para = "    hello\nworld";
    at = 0;
    try t.expectEqualStrings("    ", nextWrappedLineWith(para, 8, &at, u));
    try t.expectEqual(@as(u64, 4), at);
    try t.expectEqualStrings("hello", nextWrappedLineWith(para, 8, &at, u));
    try t.expectEqual(@as(u64, 10), at);
    try t.expectEqualStrings("world", nextWrappedLineWith(para, 8, &at, u));
    try t.expectEqual(@as(u64, 16), at);

    // maxCols 0 edge cases from the reference corpus.
    at = 0;
    try t.expectEqualStrings("", nextWrappedLine("", 0, &at));
    try t.expectEqual(@as(u64, 1), at);
    try t.expectEqualStrings("", nextWrappedLine("", 0, &at));
    try t.expectEqual(@as(u64, 1), at);
    at = 0;
    try t.expectEqualStrings("hello", nextWrappedLine("hello", 0, &at));
    try t.expectEqual(@as(u64, 6), at);
    at = 0;
    try t.expectEqualStrings("a", nextWrappedLine("a\n", 0, &at));
    try t.expectEqual(@as(u64, 2), at);
    try t.expectEqualStrings("", nextWrappedLine("a\n", 0, &at));
    try t.expectEqual(@as(u64, 3), at);
}

// ============================================================================
// Terminal sanitization
// ============================================================================

/// True for control/hazard scalars that must not reach the terminal: C0/C1
/// controls, BiDi controls, line/paragraph separators and format controls.
pub fn isHazardScalar(cp: u32) bool {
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

test "sanitize strips CSI and preserves newline and tab" {
    const a = std.testing.allocator;
    const got = try sanitize(a, "x\x1b[31my\nz");
    defer a.free(got);
    try std.testing.expectEqualStrings("xy\nz", got);

    const b = try sanitize(a, "\x1b[1;2Hhi\x1b[0m");
    defer a.free(b);
    try std.testing.expectEqualStrings("hi", b);

    const c = try sanitize(a, "a\tb\nc\r");
    defer a.free(c);
    try std.testing.expectEqualStrings("a\tb\nc", c);
}

test "sanitize strips OSC, DCS, APC, two-byte ESC and lone controls" {
    const a = std.testing.allocator;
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
        try std.testing.expectEqualStrings(case[1], got);
    }
    // Invalid UTF-8 becomes U+FFFD.
    const inv = try sanitize(a, "a\xffb");
    defer a.free(inv);
    try std.testing.expectEqualStrings("a\xef\xbf\xbdb", inv);
}
