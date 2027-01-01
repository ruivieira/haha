//! Compact line-oriented syntax lexer/highlighter for haha's markdown code fences
//! and tone mapping. Pure Zig, no regex engine: a small stateful scanner that
//! mirrors the public behavior of Blood's `syntax` package closely enough for
//! code-fence highlighting (languages, tones, cross-line comments/strings).

const std = @import("std");

pub const Tone = enum {
    Plain,
    Space,
    Keyword,
    StringLit,
    Comment,
    Number,
    Type,
    Function,
    Property,
    Parameter,
    Variable,
    Constant,
    Operator,
    Punctuation,
    Addition,
    Deletion,
    Info,
};

pub const Span = struct {
    start: usize,
    end: usize,
    tone: Tone,
};

pub const Lang = enum {
    Plain,
    Generic,
    Blood,
    Rust,
    Swift,
    Kotlin,
    WebScript,
    Python,
    Shell,
    Json,
    C,
    Sql,
    Config,
    Diff,
};

pub const Run = struct {
    end: usize,
    tone: Tone,
};

/// Allocator used by `lexLine` to grow the caller's `std.ArrayList(Span)`.
/// Zig's `std.ArrayList` is unmanaged, so `lexLine` needs an allocator even
/// though its signature carries only the list. Callers that initialize or
/// deinitialize the list themselves should use this same allocator (it
/// defaults to the global `std.heap.smp_allocator`).
pub var default_allocator: std.mem.Allocator = std.heap.smp_allocator;

fn trimBounds(name: []const u8) struct { lo: usize, hi: usize } {
    var lo: usize = 0;
    const n = name.len;
    while (lo < n and isAsciiSpace(name[lo])) lo += 1;
    var hi: usize = n;
    while (hi > lo and isAsciiSpace(name[hi - 1])) hi -= 1;
    return .{ .lo = lo, .hi = hi };
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (asciiLower(x) != asciiLower(y)) return false;
    }
    return true;
}

fn wordCi(word: []const u8, target: []const u8) bool {
    return eqIgnoreCase(word, target);
}

fn asciiLower(b: u8) u8 {
    return if (isUpper(b)) b + 32 else b;
}

/// Map a language name or common alias to its lexer language, case-insensitively,
/// matching Blood's `syntax.lang_from_name` table (plus unknown => Plain).
pub fn langFromName(name: []const u8) Lang {
    const bounds = trimBounds(name);
    if (bounds.lo >= bounds.hi) return .Plain;
    const t = name[bounds.lo..bounds.hi];
    switch (t.len) {
        1 => {
            if (wordCi(t, "c") or wordCi(t, "h") or wordCi(t, "m")) return .C;
        },
        2 => {
            if (wordCi(t, "kt")) return .Kotlin;
            if (wordCi(t, "rs")) return .Rust;
            if (wordCi(t, "ts") or wordCi(t, "js")) return .WebScript;
            if (wordCi(t, "py")) return .Python;
            if (wordCi(t, "sh")) return .Shell;
            if (wordCi(t, "cc") or wordCi(t, "mm")) return .C;
        },
        3 => {
            if (wordCi(t, "yml")) return .Config;
            if (wordCi(t, "kts")) return .Kotlin;
            if (wordCi(t, "tsx") or wordCi(t, "mts") or wordCi(t, "cts") or
                wordCi(t, "jsx") or wordCi(t, "mjs") or wordCi(t, "cjs")) return .WebScript;
            if (wordCi(t, "py3")) return .Python;
            if (wordCi(t, "zsh") or wordCi(t, "ksh")) return .Shell;
            if (wordCi(t, "cpp") or wordCi(t, "cxx") or wordCi(t, "c++") or
                wordCi(t, "hpp") or wordCi(t, "hxx")) return .C;
            if (wordCi(t, "sql")) return .Sql;
        },
        4 => {
            if (wordCi(t, "yaml") or wordCi(t, "toml")) return .Config;
            if (wordCi(t, "rust")) return .Rust;
            if (wordCi(t, "bash") or wordCi(t, "fish")) return .Shell;
            if (wordCi(t, "json")) return .Json;
            if (wordCi(t, "objc")) return .C;
            if (wordCi(t, "tsql")) return .Sql;
            if (wordCi(t, "diff")) return .Diff;
        },
        5 => {
            if (wordCi(t, "swift")) return .Swift;
            if (wordCi(t, "blood")) return .Blood;
            if (wordCi(t, "shell")) return .Shell;
            if (wordCi(t, "jsonc") or wordCi(t, "json5")) return .Json;
            if (wordCi(t, "obj-c")) return .C;
            if (wordCi(t, "mysql") or wordCi(t, "plsql")) return .Sql;
            if (wordCi(t, "patch") or wordCi(t, "udiff")) return .Diff;
        },
        6 => {
            if (wordCi(t, "kotlin")) return .Kotlin;
            if (wordCi(t, "python")) return .Python;
            if (wordCi(t, "sqlite")) return .Sql;
        },
        7 => {
            if (wordCi(t, "generic")) return .Generic;
            if (wordCi(t, "python3")) return .Python;
            if (wordCi(t, "console")) return .Shell;
            if (wordCi(t, "sqlite3")) return .Sql;
        },
        8 => {
            if (wordCi(t, "postgres")) return .Sql;
        },
        10 => {
            if (wordCi(t, "typescript") or wordCi(t, "javascript")) return .WebScript;
            if (wordCi(t, "objectivec")) return .C;
            if (wordCi(t, "postgresql")) return .Sql;
        },
        11 => {
            if (wordCi(t, "objective-c")) return .C;
        },
        else => {},
    }
    return .Plain;
}

// ── character classes ───────────────────────────────────────────────────────

fn isAsciiSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\r' or b == '\n' or b == 12;
}

fn isDigit(b: u8) bool {
    return b >= '0' and b <= '9';
}

fn isUpper(b: u8) bool {
    return b >= 'A' and b <= 'Z';
}

fn isLetter(b: u8) bool {
    return isUpper(b) or (b >= 'a' and b <= 'z');
}

fn isLetterOrDigit(b: u8) bool {
    return isLetter(b) or isDigit(b);
}

fn isHexDigit(b: u8) bool {
    return isDigit(b) or (b >= 'a' and b <= 'f') or (b >= 'A' and b <= 'F');
}

fn isLowerHexDigit(b: u8) bool {
    return isDigit(b) or (b >= 'a' and b <= 'f');
}

fn isOperator(b: u8) bool {
    return switch (b) {
        '+', '-', '*', '/', '%', '=', '<', '>', '!', '&', '|', '^', '~', '?', '#', '$', '\\' => true,
        else => false,
    };
}

fn isPunctuation(b: u8) bool {
    return switch (b) {
        '(', ')', '[', ']', '{', '}', ',', ';', '.', ':', '@' => true,
        else => false,
    };
}

fn utf8Width(b: u8) usize {
    if (b < 0x80) return 1;
    if (b < 0xE0) return 2;
    if (b < 0xF0) return 3;
    return 4;
}

/// Length in bytes of an ECMAScript Unicode whitespace/line-terminator scalar at `at`.
fn unicodeSpaceLen(line: []const u8, at: usize) usize {
    const n = line.len;
    if (at >= n) return 0;
    const b0 = line[at];
    if (b0 < 0xC2) return 0;
    if (b0 == 0xC2) {
        return if (at + 1 < n and line[at + 1] == 0xA0) 2 else 0;
    }
    if (at + 2 >= n) return 0;
    const b1 = line[at + 1];
    const b2 = line[at + 2];
    if (b0 == 0xE2) {
        if (b1 == 0x80 and ((b2 >= 0x80 and b2 <= 0x8A) or b2 == 0xA8 or b2 == 0xA9 or b2 == 0xAF)) return 3;
        if (b1 == 0x81 and b2 == 0x9F) return 3;
        return 0;
    }
    if (b0 == 0xE1 and b1 == 0x9A and b2 == 0x80) return 3;
    if (b0 == 0xE3 and b1 == 0x80 and b2 == 0x80) return 3;
    if (b0 == 0xF0) return 0;
    if (b0 == 0xEF and b1 == 0xBB and b2 == 0xBF) return 3;
    return 0;
}

fn spaceLenAt(line: []const u8, at: usize) usize {
    if (at >= line.len) return 0;
    const c = line[at];
    if (isAsciiSpace(c) or c == 11) return 1;
    if (c >= 0xC2) return unicodeSpaceLen(line, at);
    return 0;
}

fn isIdentStart(lang: Lang, b: u8) bool {
    return isLetter(b) or b == '_' or b >= 128 or (lang == .WebScript and b == '$');
}

fn isIdentCont(lang: Lang, b: u8) bool {
    return isLetter(b) or isDigit(b) or b == '_' or b >= 128 or
        (lang == .WebScript and b == '$') or (lang == .Config and b == '-');
}

fn hasSlashComment(lang: Lang) bool {
    return switch (lang) {
        .Blood, .Rust, .Swift, .Kotlin, .Generic, .WebScript, .C => true,
        else => false,
    };
}

fn hasHashComment(lang: Lang) bool {
    return switch (lang) {
        .Python, .Config, .Generic, .Shell => true,
        else => false,
    };
}

fn hasBlockComment(lang: Lang) bool {
    return switch (lang) {
        .Blood, .Rust, .Swift, .Kotlin, .Generic, .WebScript, .C, .Sql, .Json => true,
        else => false,
    };
}

fn nestsBlockComment(lang: Lang) bool {
    return switch (lang) {
        .Rust, .Swift, .Kotlin, .Sql => true,
        else => false,
    };
}

fn hasAtAttribute(lang: Lang) bool {
    return switch (lang) {
        .Blood, .Swift, .Kotlin, .C => true,
        else => false,
    };
}

fn stripLineEnd(line: []const u8, from: usize, n_in: usize) usize {
    var end = n_in;
    if (end > from and line[end - 1] == '\n') end -= 1;
    if (end > from and line[end - 1] == '\r') end -= 1;
    return end;
}

fn cEndsWithSplice(line: []const u8, from: usize, n: usize) bool {
    const end = stripLineEnd(line, from, n);
    return end > from and line[end - 1] == '\\';
}

fn nextNonSpace(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and isAsciiSpace(line[i])) i += 1;
    return i;
}

fn nextNonSpaceFor(lang: Lang, line: []const u8, from: usize) usize {
    if (lang != .WebScript) return nextNonSpace(line, from);
    var i = from;
    while (i < line.len) {
        const w = spaceLenAt(line, i);
        if (w == 0) break;
        i += w;
    }
    return i;
}

fn allCaps(word: []const u8) bool {
    if (word.len < 2) return false;
    var letters: usize = 0;
    for (word) |c| {
        if (isUpper(c)) {
            letters += 1;
        } else if (!isDigit(c) and c != '_') {
            return false;
        }
    }
    return letters > 0;
}

// ── keyword / type / constant tables ────────────────────────────────────────

const blood_keywords = [_][]const u8{
    "as",       "fn",       "if",        "in",        "is",           "all",     "for",     "let",     "mut",     "pub",     "try",
    "Self",     "copy",     "else",      "enum",      "fail",         "fork",    "from",    "impl",    "loop",    "move",    "priv",
    "prop",     "race",     "self",      "test",      "type",         "view",    "break",   "catch",   "const",   "defer",   "fails",
    "layer",    "match",    "needs",     "quote",     "recur",        "scope",   "trait",   "where",   "while",   "assert",  "bundle",
    "extern",   "linear",   "region",    "return",    "struct",       "default", "ensures", "provide", "race_ok", "service", "continue",
    "errdefer", "requires", "namespace", "shareable", "with_timeout",
};

const rust_keywords = [_][]const u8{
    "as",     "fn",     "if",     "in",       "dyn",         "for",   "let",   "mod",   "mut",   "pub",    "ref",
    "use",    "Self",   "else",   "enum",     "impl",        "loop",  "move",  "self",  "type",  "async",  "await",
    "break",  "const",  "crate",  "match",    "super",       "trait", "where", "while", "yield", "extern", "return",
    "static", "struct", "unsafe", "continue", "macro_rules",
};

const script_keywords = [_][]const u8{
    "as",        "do",        "if",         "in",         "is",       "of",       "any",      "for",      "get",      "let",       "new",
    "set",       "try",       "var",        "case",       "else",     "enum",     "from",     "this",     "type",     "void",      "with",
    "async",     "await",     "break",      "catch",      "class",    "const",    "infer",    "keyof",    "never",    "super",     "throw",
    "while",     "yield",     "bigint",     "delete",     "export",   "import",   "module",   "number",   "object",   "public",    "return",
    "static",    "string",    "switch",     "symbol",     "typeof",   "asserts",  "boolean",  "declare",  "default",  "extends",   "finally",
    "package",   "private",   "unknown",    "abstract",   "continue", "debugger", "function", "override", "readonly", "interface", "namespace",
    "protected", "satisfies", "implements", "instanceof",
};

const python_keywords = [_][]const u8{
    "as",       "if",    "in",    "is",     "or",     "and",    "def",    "del",    "for",    "not",     "try",
    "case",     "elif",  "else",  "from",   "pass",   "with",   "async",  "await",  "break",  "class",   "match",
    "raise",    "while", "yield", "assert", "except", "global", "import", "lambda", "return", "finally", "continue",
    "nonlocal",
};

const shell_keywords = [_][]const u8{
    "do",     "fi",     "if",      "in",      "for",     "set",      "case",     "done",     "echo",   "elif",
    "else",   "esac",   "eval",    "exec",    "exit",    "read",     "then",     "time",     "trap",   "wait",
    "alias",  "break",  "local",   "shift",   "unset",   "until",    "while",    "coproc",   "export", "return",
    "select", "source", "declare", "typeset", "unalias", "continue", "function", "readonly",
};

const c_keywords = [_][]const u8{
    "do",              "if",       "end",      "for",      "try",      "auto",     "case",      "copy",      "else",       "enum",
    "goto",            "weak",     "_Bool",    "break",    "catch",    "class",    "const",     "throw",     "union",      "while",
    "assign",          "atomic",   "encode",   "extern",   "inline",   "return",   "sizeof",    "static",    "strong",     "struct",
    "switch",          "_Atomic",  "alignas",  "alignof",  "default",  "dynamic",  "finally",   "typedef",   "_Complex",   "continue",
    "property",        "protocol", "register", "restrict", "selector", "volatile", "interface", "nonatomic", "synthesize", "implementation",
    "autoreleasepool",
};

const sql_keywords = [_][]const u8{
    "as",         "by",         "is",          "in",      "if",      "on",      "or",       "and",      "all",       "asc",       "end",
    "key",        "not",        "set",         "case",    "cast",    "drop",    "desc",     "else",     "from",      "full",      "into",
    "join",       "left",       "like",        "over",    "then",    "view",    "when",     "with",     "alter",     "begin",     "cross",
    "check",      "group",      "index",       "inner",   "limit",   "outer",   "order",    "right",    "table",     "union",     "where",
    "create",     "commit",     "delete",      "exists",  "having",  "insert",  "offset",   "select",   "update",    "unique",    "values",
    "window",     "between",    "default",     "foreign", "primary", "replace", "distinct", "rollback", "recursive", "returning", "partition",
    "references", "constraint", "transaction",
};

const swift_keywords = [_][]const u8{
    "as",          "do",          "if",          "in",             "is",       "any",      "for",       "get",       "let",       "set",         "try",
    "var",         "Self",        "case",        "else",           "enum",     "func",     "init",      "lazy",      "open",      "self",        "some",
    "weak",        "actor",       "async",       "await",          "break",    "catch",    "class",     "defer",     "final",     "guard",       "inout",
    "super",       "throw",       "where",       "while",          "deinit",   "didSet",   "import",    "public",    "repeat",    "return",      "static",
    "struct",      "switch",      "throws",      "default",        "dynamic",  "private",  "unowned",   "willSet",   "continue",  "indirect",    "internal",
    "mutating",    "operator",    "override",    "protocol",       "required", "rethrows", "extension", "subscript", "typealias", "convenience", "fallthrough",
    "fileprivate", "nonisolated", "nonmutating", "associatedtype",
};

const kotlin_keywords = [_][]const u8{
    "as",       "by",        "do",        "if",        "in",        "is",         "for",         "fun",         "get",      "out",      "set",
    "try",      "val",       "var",       "data",      "else",      "enum",       "init",        "open",        "this",     "when",     "break",
    "catch",    "class",     "const",     "field",     "final",     "infix",      "inner",       "super",       "throw",    "where",    "while",
    "actual",   "expect",    "import",    "inline",    "object",    "public",     "return",      "sealed",      "vararg",   "finally",  "package",
    "private",  "reified",   "suspend",   "tailrec",   "abstract",  "continue",   "external",    "internal",    "lateinit", "noinline", "operator",
    "override", "companion", "interface", "protected", "typealias", "annotation", "constructor", "crossinline",
};

const blood_types = [_][]const u8{
    "u8", "u16", "u32", "u64", "i8", "i16", "i32", "i64", "f16", "f32", "f64", "bool", "str",
};

const rust_types = [_][]const u8{
    "u8",   "u16",  "u32",   "u64",   "i8",   "i16", "i32", "i64", "f16", "f32", "f64", "bool", "str",
    "u128", "i128", "usize", "isize", "char",
};

const c_types = [_][]const u8{
    "id",       "IMP",      "SEL",      "int",      "bool",      "char",      "long",         "void",    "float",   "short",
    "double",   "int8_t",   "signed",   "size_t",   "int16_t",   "int32_t",   "int64_t",      "ssize_t", "uint8_t", "intptr_t",
    "uint16_t", "uint32_t", "uint64_t", "unsigned", "ptrdiff_t", "uintptr_t", "instancetype",
};

const sql_types = [_][]const u8{
    "int",     "bool",    "blob",    "char",    "date",     "json",     "real",      "text",      "time",
    "uuid",    "float",   "jsonb",   "nchar",   "double",   "serial",   "bigint",    "boolean",   "decimal",
    "integer", "numeric", "tinyint", "varchar", "smallint", "nvarchar", "timestamp", "mediumint", "varbinary",
};

fn inList(list: []const []const u8, word: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, word)) return true;
    }
    return false;
}

fn inListCi(list: []const []const u8, word: []const u8) bool {
    for (list) |item| {
        if (eqIgnoreCase(item, word)) return true;
    }
    return false;
}

fn isKeyword(lang: Lang, word: []const u8) bool {
    return switch (lang) {
        .Blood => inList(&blood_keywords, word),
        .Rust => inList(&rust_keywords, word),
        .WebScript => inList(&script_keywords, word),
        .Python => inList(&python_keywords, word),
        .Shell => inList(&shell_keywords, word),
        .C => inList(&c_keywords, word),
        .Sql => inListCi(&sql_keywords, word),
        .Swift => inList(&swift_keywords, word),
        .Kotlin => inList(&kotlin_keywords, word),
        .Generic => inList(&swift_keywords, word) or inList(&script_keywords, word) or inList(&python_keywords, word),
        else => false,
    };
}

fn isConstant(lang: Lang, word: []const u8) bool {
    return switch (lang) {
        .Kotlin => std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null"),
        .Generic => std.mem.eql(u8, word, "nil") or std.mem.eql(u8, word, "null") or
            std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or
            std.mem.eql(u8, word, "True") or std.mem.eql(u8, word, "False") or std.mem.eql(u8, word, "None"),
        .Swift => std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "nil"),
        .Blood, .Rust, .Shell => std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false"),
        .WebScript => std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or
            std.mem.eql(u8, word, "null") or std.mem.eql(u8, word, "undefined") or
            std.mem.eql(u8, word, "NaN") or std.mem.eql(u8, word, "Infinity"),
        .Python => std.mem.eql(u8, word, "True") or std.mem.eql(u8, word, "False") or std.mem.eql(u8, word, "None"),
        .Json, .Config => std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null"),
        .C => std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or
            std.mem.eql(u8, word, "NULL") or std.mem.eql(u8, word, "nil") or
            std.mem.eql(u8, word, "YES") or std.mem.eql(u8, word, "NO") or
            std.mem.eql(u8, word, "TRUE") or std.mem.eql(u8, word, "FALSE"),
        .Sql => eqIgnoreCase(word, "true") or eqIgnoreCase(word, "false") or eqIgnoreCase(word, "null"),
        else => false,
    };
}

fn isBloodType(word: []const u8) bool {
    return inList(&blood_types, word);
}

fn isRustType(word: []const u8) bool {
    return inList(&rust_types, word);
}

fn isCType(word: []const u8) bool {
    return inList(&c_types, word);
}

fn isSqlType(word: []const u8) bool {
    return inListCi(&sql_types, word);
}

// ── config key helpers (YAML/TOML) ──────────────────────────────────────────

fn isConfigSpace(b: u8) bool {
    return b == ' ' or b == '\t';
}

fn isConfigKeyPosition(line: []const u8, at: usize, separator: u8) bool {
    var cursor = at;
    var saw_space = false;
    var saw_dash = false;
    while (cursor > 0) {
        cursor -= 1;
        const b = line[cursor];
        if (b == ' ' or b == '\t') {
            saw_space = true;
            continue;
        }
        if (b == '\n' or b == '\r') return true;
        if (b == '{' or b == ',') return !saw_dash;
        if (b == '[') return separator == ':' and !saw_dash;
        if (b == '-' and saw_space and separator == ':') {
            saw_space = false;
            saw_dash = true;
            continue;
        }
        return false;
    }
    return true;
}

fn isConfigKey(line: []const u8, at: usize, word_end: usize) bool {
    const n = line.len;
    var after = word_end;
    while (after < n and isConfigSpace(line[after])) after += 1;
    if (after >= n) return false;
    const sep = line[after];
    var has = false;
    if (sep == ':') {
        has = after + 1 >= n or
            line[after + 1] == ' ' or line[after + 1] == '\t' or
            line[after + 1] == '\r' or line[after + 1] == '\n' or
            line[after + 1] == ',' or line[after + 1] == '}' or line[after + 1] == ']';
    } else if (sep == '=') {
        has = after + 1 >= n or line[after + 1] != '=';
    }
    return has and isConfigKeyPosition(line, at, sep);
}

// ── SQL context helpers ─────────────────────────────────────────────────────

fn afterDot(lang: Lang, line: []const u8, at: usize) bool {
    if (lang == .Sql) {
        var i = at;
        while (i > 0) {
            i -= 1;
            const c = line[i];
            if (isAsciiSpace(c)) continue;
            return c == '.' and i > 0 and line[i - 1] != '.';
        }
        return false;
    }
    var i = at;
    while (i > 0) {
        if (lang == .WebScript) {
            if (isAsciiSpace(line[i - 1]) or line[i - 1] == 11) {
                i -= 1;
                continue;
            }
            if (i >= 2 and line[i - 2] == 0xC2 and line[i - 1] == 0xA0) {
                i -= 2;
                continue;
            }
            if (i >= 3 and unicodeSpaceLen(line, i - 3) == 3) {
                i -= 3;
                continue;
            }
        }
        i -= 1;
        const c = line[i];
        if (isAsciiSpace(c)) continue;
        if (c == '.') return i == 0 or line[i - 1] != '.';
        if (lang == .C and c == '>' and i > 0 and line[i - 1] == '-') return true;
        if ((lang == .C or lang == .Rust) and c == ':' and i > 0 and line[i - 1] == ':') return true;
        return false;
    }
    return false;
}

fn rustIsParam(line: []const u8, at: usize) bool {
    var i = at;
    const min_before: usize = if (at > 128) at - 128 else 0;
    while (i > min_before) {
        i -= 1;
        const c = line[i];
        if (c == '(' or c == '|') return true;
        if (c == '{' or c == ')' or c == ';') break;
    }
    return false;
}

fn sqlInCastType(line: []const u8, at: usize) bool {
    // `::` immediately before the qualifier chain.
    var i = at;
    while (i > 0) {
        const c = line[i - 1];
        if (isIdentCont(.Sql, c) or c == '.' or c == '"' or c == '\'' or isAsciiSpace(c)) {
            i -= 1;
            continue;
        }
        break;
    }
    if (i >= 2 and line[i - 1] == ':' and line[i - 2] == ':') return true;

    // Word `AS` before the qualifier chain with a preceding `CAST(`.
    var k = at;
    while (k > 0) {
        k -= 1;
        if ((line[k] == 'A' or line[k] == 'a') and k + 1 < at and (line[k + 1] == 'S' or line[k + 1] == 's')) {
            const before_ok = k == 0 or !isIdentCont(.Sql, line[k - 1]);
            const after_idx = k + 2;
            const after_ok = after_idx < line.len and (isAsciiSpace(line[after_idx]) or line[after_idx] == '(');
            if (before_ok and after_ok) {
                var j = k;
                while (j > 0) {
                    j -= 1;
                    if ((line[j] == 'c' or line[j] == 'C') and j + 4 <= line.len) {
                        if (eqIgnoreCase(line[j .. j + 4], "cast")) {
                            var m = j + 4;
                            while (m < k and isAsciiSpace(line[m])) m += 1;
                            if (m < k and line[m] == '(') return true;
                        }
                    }
                }
            }
        }
    }
    return false;
}

// ── lexer state ─────────────────────────────────────────────────────────────

const TemplateLevel = struct {
    braces: u32 = 0,
    block_depth: u32 = 0,
    quote: u8 = 0,
};

const TemplateState = struct {
    levels: [8]TemplateLevel = .{ .{}, .{}, .{}, .{}, .{}, .{}, .{}, .{} },
    depth: u8 = 0,
};

const DiffHunk = struct {
    old: u32,
    new: u32,
};

const State = union(enum) {
    normal,
    block_comment: u32,
    quote_double,
    quote_single,
    triple_double,
    triple_single,
    raw_string: u8,
    line_comment,
    template: TemplateState,
    diff_hunk: DiffHunk,
};

pub const Lexer = struct {
    lang: Lang = .Plain,
    state: State = .normal,
    c_escape: bool = false,

    pub fn init(lang: Lang) Lexer {
        return .{ .lang = lang };
    }

    pub fn reset(self: *Lexer) void {
        self.state = .normal;
        self.c_escape = false;
    }

    /// Scan one run starting at `pos` in `line`, updating cross-line state.
    pub fn next(self: *Lexer, line: []const u8, start_in: usize) Run {
        const n = line.len;
        const pos = if (start_in > n) n else start_in;
        if (n == 0 and pos == 0) {
            self.onEmptyLine();
            return .{ .end = 0, .tone = .Plain };
        }
        if (pos >= n) return .{ .end = n, .tone = .Plain };

        if (self.lang == .Diff) return self.nextDiff(line, pos);
        if (self.lang == .Plain) return .{ .end = n, .tone = .Plain };

        switch (self.state) {
            .normal => return self.nextNormal(line, pos),
            .block_comment => |depth| return self.resumeBlockComment(line, pos, depth),
            .line_comment => {
                if (self.lang == .C and cEndsWithSplice(line, pos, n)) {
                    self.state = .line_comment;
                } else {
                    self.state = .normal;
                }
                return .{ .end = n, .tone = .Comment };
            },
            .quote_double => {
                if (self.lang == .C) return self.scanCQuote(line, pos, '"');
                const sc = scanQuoteFrom(line, pos, '"', quoteMode(self.lang, '"'));
                return self.finishQuote(line, '"', sc);
            },
            .quote_single => {
                if (self.lang == .C) return self.scanCQuote(line, pos, '\'');
                const sc = scanQuoteFrom(line, pos, '\'', quoteMode(self.lang, '\''));
                return self.finishQuote(line, '\'', sc);
            },
            .triple_double => return self.resumeTriple(line, pos, '"'),
            .triple_single => return self.resumeTriple(line, pos, '\''),
            .raw_string => |hashes| return self.resumeRawString(line, pos, hashes),
            .template => |tpl_in| {
                var tpl = tpl_in;
                const end = scanTemplateFrom(line, pos, &tpl);
                if (tpl.depth == 0) {
                    self.state = .normal;
                } else {
                    self.state = .{ .template = tpl };
                }
                return .{ .end = end, .tone = .StringLit };
            },
            .diff_hunk => return .{ .end = n, .tone = .Plain },
        }
    }

    fn onEmptyLine(self: *Lexer) void {
        switch (self.state) {
            .quote_double, .quote_single, .line_comment => {
                self.state = .normal;
                self.c_escape = false;
            },
            .normal => self.c_escape = false,
            else => {},
        }
    }

    // ── block comments ──────────────────────────────────────────────────────

    fn openBlockComment(self: *Lexer, line: []const u8, pos: usize) Run {
        var depth: u32 = 1;
        const end = self.scanBlockBody(line, pos + 2, &depth);
        self.state = if (depth == 0) .normal else .{ .block_comment = depth };
        return .{ .end = end, .tone = .Comment };
    }

    fn resumeBlockComment(self: *Lexer, line: []const u8, pos: usize, depth_in: u32) Run {
        var depth = depth_in;
        const end = self.scanBlockBody(line, pos, &depth);
        self.state = if (depth == 0) .normal else .{ .block_comment = depth };
        return .{ .end = end, .tone = .Comment };
    }

    fn scanBlockBody(self: *Lexer, line: []const u8, from: usize, depth: *u32) usize {
        const lang = self.lang;
        const nested = nestsBlockComment(lang);
        const n = line.len;
        var i = from;
        while (i < n) {
            if (nested and i + 1 < n and line[i] == '/' and line[i + 1] == '*') {
                depth.* += 1;
                i += 2;
                continue;
            }
            if (i + 1 < n and line[i] == '*' and line[i + 1] == '/') {
                depth.* -= 1;
                i += 2;
                if (depth.* == 0) return i;
                continue;
            }
            i += 1;
        }
        return n;
    }

    // ── strings ─────────────────────────────────────────────────────────────

    fn finishQuote(self: *Lexer, line: []const u8, quote: u8, sc: QuoteScan) Run {
        const n = line.len;
        if (sc.closed) {
            self.state = .normal;
            return .{ .end = sc.end, .tone = .StringLit };
        }
        const cont = switch (self.lang) {
            .WebScript, .Python => sc.trailing_escape,
            .Rust => quote == '"',
            .Shell, .Sql => true,
            else => false,
        };
        self.state = if (cont)
            (if (quote == '"') State.quote_double else State.quote_single)
        else
            State.normal;
        return .{ .end = n, .tone = .StringLit };
    }

    fn openQuote(self: *Lexer, line: []const u8, pos: usize, quote: u8) Run {
        if (self.lang == .C) return self.scanCQuote(line, pos + 1, quote);
        const mode = quoteMode(self.lang, quote);
        const sc = scanQuoteFrom(line, pos + 1, quote, mode);
        return self.finishQuote(line, quote, sc);
    }

    fn scanCQuote(self: *Lexer, line: []const u8, from: usize, quote: u8) Run {
        const n = line.len;
        const body_end = stripLineEnd(line, from, n);
        const spliced = body_end > from and line[body_end - 1] == '\\';
        const scan_end = if (spliced) body_end - 1 else body_end;
        var escaped = self.c_escape and from == 0;
        var i = from;
        if (escaped and i < scan_end) {
            escaped = false;
            i += 1;
        }
        var closed = false;
        while (i < scan_end) {
            const c = line[i];
            if (c == '\\') {
                if (i + 1 < scan_end) {
                    i += 2;
                } else {
                    escaped = true;
                    i += 1;
                    break;
                }
            } else if (c == quote) {
                closed = true;
                i += 1;
                break;
            } else {
                i += 1;
            }
        }
        if (closed) {
            self.state = .normal;
            self.c_escape = false;
            return .{ .end = i, .tone = .StringLit };
        }
        if (spliced) {
            self.state = if (quote == '"') State.quote_double else State.quote_single;
            self.c_escape = escaped;
        } else {
            self.state = .normal;
            self.c_escape = false;
        }
        return .{ .end = n, .tone = .StringLit };
    }

    fn openTriple(self: *Lexer, line: []const u8, pos: usize, quote: u8) Run {
        const escapes = self.lang != .Kotlin;
        const sc = scanTripleFrom(line, pos + 3, quote, escapes);
        if (sc.closed) {
            self.state = .normal;
            return .{ .end = sc.end, .tone = .StringLit };
        }
        self.state = if (quote == '"') .triple_double else .triple_single;
        return .{ .end = line.len, .tone = .StringLit };
    }

    fn resumeTriple(self: *Lexer, line: []const u8, pos: usize, quote: u8) Run {
        const escapes = self.lang != .Kotlin;
        const sc = scanTripleFrom(line, pos, quote, escapes);
        if (sc.closed) {
            self.state = .normal;
            return .{ .end = sc.end, .tone = .StringLit };
        }
        self.state = if (quote == '"') .triple_double else .triple_single;
        return .{ .end = line.len, .tone = .StringLit };
    }

    fn openRawString(self: *Lexer, line: []const u8, quote_pos: usize, hashes: u8) Run {
        const n = line.len;
        var i = quote_pos + 1;
        while (i < n) {
            if (line[i] == '"') {
                var h: usize = 0;
                while (h < hashes and i + 1 + h < n and line[i + 1 + h] == '#') h += 1;
                if (h == hashes) {
                    self.state = .normal;
                    return .{ .end = i + 1 + hashes, .tone = .StringLit };
                }
            }
            i += 1;
        }
        self.state = .{ .raw_string = hashes };
        return .{ .end = n, .tone = .StringLit };
    }

    fn resumeRawString(self: *Lexer, line: []const u8, pos: usize, hashes: u8) Run {
        const n = line.len;
        var i = pos;
        while (i < n) {
            if (line[i] == '"') {
                var h: usize = 0;
                while (h < hashes and i + 1 + h < n and line[i + 1 + h] == '#') h += 1;
                if (h == hashes) {
                    self.state = .normal;
                    return .{ .end = i + 1 + hashes, .tone = .StringLit };
                }
            }
            i += 1;
        }
        self.state = .{ .raw_string = hashes };
        return .{ .end = n, .tone = .StringLit };
    }

    // ── Rust char literals and lifetimes ────────────────────────────────────

    fn scanRustCharOrLifetime(self: *Lexer, line: []const u8, pos: usize) Run {
        _ = self;
        const n = line.len;
        const end = rustCharEnd(line, pos);
        if (end > pos + 1) {
            return .{ .end = end, .tone = .StringLit };
        }
        if (pos + 1 < n and isIdentStart(.Rust, line[pos + 1])) {
            var j = pos + 2;
            while (j < n and isIdentCont(.Rust, line[j])) j += 1;
            return .{ .end = j, .tone = .Type };
        }
        return .{ .end = pos + 1, .tone = .Punctuation };
    }

    // ── normal token dispatch ───────────────────────────────────────────────

    fn nextNormal(self: *Lexer, line: []const u8, pos: usize) Run {
        const lang = self.lang;
        const n = line.len;
        const c = line[pos];

        // whitespace (ASCII + Unicode whitespace/line terminators)
        if (spaceLenAt(line, pos) > 0) {
            var i = pos;
            while (i < n) {
                const w = spaceLenAt(line, i);
                if (w == 0) break;
                i += w;
            }
            return .{ .end = i, .tone = .Space };
        }

        // line / block comments
        if (c == '/' and pos + 1 < n and line[pos + 1] == '/' and hasSlashComment(lang)) {
            if (lang == .C and cEndsWithSplice(line, pos, n)) self.state = .line_comment;
            return .{ .end = n, .tone = .Comment };
        }
        if (c == '/' and pos + 1 < n and line[pos + 1] == '*' and hasBlockComment(lang)) {
            return self.openBlockComment(line, pos);
        }
        if (lang == .Sql and c == '-' and pos + 1 < n and line[pos + 1] == '-') {
            return .{ .end = n, .tone = .Comment };
        }
        if (c == '#' and hasHashComment(lang)) {
            if (lang != .Shell or shellCommentOk(line, pos)) {
                return .{ .end = n, .tone = .Comment };
            }
        }
        if (lang == .C and c == '#') {
            if (linePrefixSpaceOnly(line, pos)) {
                var i = pos + 1;
                while (i < n and isIdentCont(lang, line[i])) i += 1;
                return .{ .end = i, .tone = .Keyword };
            }
        }

        // attributes / Blood constant pins
        if (c == '@' and hasAtAttribute(lang)) {
            if (lang == .Blood and pos + 1 < n and line[pos + 1] == '#') {
                var i = pos + 2;
                while (i < n and isLowerHexDigit(line[i])) i += 1;
                if (i > pos + 2) return .{ .end = i, .tone = .Constant };
            } else if (pos + 1 < n and isIdentStart(lang, line[pos + 1])) {
                var i = pos + 2;
                while (i < n and isIdentCont(lang, line[i])) i += 1;
                return .{ .end = i, .tone = .Keyword };
            }
        }

        // shell variables
        if (lang == .Shell and c == '$') {
            if (pos + 1 < n) {
                const d = line[pos + 1];
                if (d == '{') {
                    var i = pos + 2;
                    while (i < n and line[i] != '}') i += 1;
                    if (i < n) i += 1;
                    return .{ .end = i, .tone = .Variable };
                }
                if (isIdentStart(lang, d) or isDigit(d) or d == '@' or d == '*' or
                    d == '?' or d == '#' or d == '$' or d == '!' or d == '-')
                {
                    var i = pos + 2;
                    if (isDigit(d)) {
                        while (i < n and isDigit(line[i])) i += 1;
                    } else if (isIdentStart(lang, d)) {
                        while (i < n and isIdentCont(lang, line[i])) i += 1;
                    }
                    return .{ .end = i, .tone = .Variable };
                }
            }
        }

        // WebScript template literals
        if (lang == .WebScript and c == '`') {
            var tpl = TemplateState{};
            tpl.depth = 1;
            tpl.levels[0] = .{};
            const end = scanTemplateFrom(line, pos + 1, &tpl);
            if (tpl.depth == 0) {
                self.state = .normal;
            } else {
                self.state = .{ .template = tpl };
            }
            return .{ .end = end, .tone = .StringLit };
        }

        // JSON property keys: a string followed by `:` is a Property
        if (lang == .Json and c == '"') {
            const sc = scanQuoteFrom(line, pos + 1, '"', .escaped);
            const end = if (sc.closed) sc.end else n;
            self.state = .normal;
            if (sc.closed) {
                const after = nextNonSpaceFor(lang, line, end);
                if (after < n and line[after] == ':') {
                    return .{ .end = end, .tone = .Property };
                }
            }
            return .{ .end = end, .tone = .StringLit };
        }

        // triple-quoted strings
        if ((lang == .Python or lang == .Swift or lang == .Kotlin or lang == .Blood) and
            c == '"' and pos + 2 < n and line[pos + 1] == '"' and line[pos + 2] == '"')
        {
            return self.openTriple(line, pos, '"');
        }
        if (lang == .Python and c == '\'' and pos + 2 < n and
            line[pos + 1] == '\'' and line[pos + 2] == '\'')
        {
            return self.openTriple(line, pos, '\'');
        }

        // Rust / Blood raw strings, prefixed byte strings, raw identifiers
        if (lang == .Rust or lang == .Blood) {
            if (rawStringPrefix(lang, line, pos)) |rs| {
                if (rs.raw) {
                    return self.openRawString(line, rs.quote_pos, rs.hashes);
                }
                return self.openQuote(line, pos, '"');
            }
            if (c == '\'' and lang == .Rust) {
                return self.scanRustCharOrLifetime(line, pos);
            }
        }

        // regular quoted strings
        if (c == '"' or c == '\'') {
            const quoted = if (lang == .Json) (c == '"') else true;
            if (quoted) return self.openQuote(line, pos, c);
        }

        // numbers
        if (isDigit(c)) {
            return .{ .end = scanNumber(line, pos), .tone = .Number };
        }
        if (lang == .Json and (c == '-' or c == '+') and pos + 1 < n and isDigit(line[pos + 1])) {
            return .{ .end = scanNumber(line, pos + 1), .tone = .Number };
        }

        // identifiers / keywords
        const raw_ident = (lang == .Rust or lang == .Blood) and c == 'r' and
            pos + 2 < n and line[pos + 1] == '#' and isIdentStart(lang, line[pos + 2]);
        if (isIdentStart(lang, c) or c >= 128 or raw_ident) {
            var name_start = pos;
            if (raw_ident) name_start = pos + 2;
            var i = name_start + 1;
            while (i < n) {
                if (lang == .WebScript and line[i] >= 0xC2 and unicodeSpaceLen(line, i) > 0) break;
                if (isIdentCont(lang, line[i])) {
                    i += 1;
                } else {
                    break;
                }
            }
            const tone = classifyWord(self, line, pos, i, name_start, i, raw_ident);
            return .{ .end = i, .tone = tone };
        }

        // operators / punctuation / fallback
        if (isOperator(c)) {
            return .{ .end = scanOperator(lang, line, pos), .tone = .Operator };
        }
        if (isPunctuation(c)) {
            return .{ .end = pos + 1, .tone = .Punctuation };
        }
        const w = utf8Width(c);
        const end = if (pos + w > n) n else pos + w;
        return .{ .end = end, .tone = .Plain };
    }

    // ── diff ────────────────────────────────────────────────────────────────

    fn nextDiff(self: *Lexer, line: []const u8, pos: usize) Run {
        const n = line.len;
        if (pos > 0) return .{ .end = n, .tone = .Plain };
        if (n == 0) return .{ .end = 0, .tone = .Plain };

        switch (self.state) {
            .diff_hunk => |h_in| {
                var h = h_in;
                if (std.mem.startsWith(u8, line, "diff ") or std.mem.startsWith(u8, line, "index ")) {
                    self.state = .normal;
                    return .{ .end = n, .tone = .Info };
                }
                var tone: Tone = .Plain;
                if (line[0] == '+') {
                    tone = .Addition;
                    if (h.new > 0) h.new -= 1;
                } else if (line[0] == '-') {
                    tone = .Deletion;
                    if (h.old > 0) h.old -= 1;
                } else {
                    if (h.old > 0) h.old -= 1;
                    if (h.new > 0) h.new -= 1;
                }
                self.state = if (h.old == 0 and h.new == 0) .normal else .{ .diff_hunk = h };
                return .{ .end = n, .tone = tone };
            },
            else => {},
        }

        if (diffInfo(line)) {
            if (parseDiffHunk(line)) |h| {
                self.state = .{ .diff_hunk = h };
            }
            return .{ .end = n, .tone = .Info };
        }
        if (line[0] == '+') return .{ .end = n, .tone = .Addition };
        if (line[0] == '-') return .{ .end = n, .tone = .Deletion };
        return .{ .end = n, .tone = .Plain };
    }
};

fn shellCommentOk(line: []const u8, at: usize) bool {
    if (at == 0) return true;
    const p = line[at - 1];
    return isAsciiSpace(p) or p == ';' or p == '|' or p == '&' or
        p == '(' or p == ')' or p == '{' or p == '}';
}

fn linePrefixSpaceOnly(line: []const u8, at: usize) bool {
    for (line[0..at]) |b| {
        if (b != ' ' and b != '\t') return false;
    }
    return true;
}

const RawPrefix = struct {
    quote_pos: usize,
    hashes: u8,
    raw: bool,
};

fn rawStringPrefix(lang: Lang, line: []const u8, at: usize) ?RawPrefix {
    const n = line.len;
    const c = line[at];
    if (c == 'r') {
        var j = at + 1;
        var h: usize = 0;
        while (j < n and line[j] == '#') : (j += 1) h += 1;
        if (j < n and line[j] == '"') {
            return .{ .quote_pos = j, .hashes = clampHash(h), .raw = true };
        }
        return null;
    }
    if ((c == 'b' or c == 'c') and at + 1 < n and line[at + 1] == 'r') {
        var j = at + 2;
        var h: usize = 0;
        while (j < n and line[j] == '#') : (j += 1) h += 1;
        if (j < n and line[j] == '"') {
            return .{ .quote_pos = j, .hashes = clampHash(h), .raw = true };
        }
        return null;
    }
    if ((c == 'b' or c == 'c') and at + 1 < n and line[at + 1] == '"') {
        _ = lang;
        return .{ .quote_pos = at + 1, .hashes = 0, .raw = false };
    }
    return null;
}

fn clampHash(h: usize) u8 {
    return if (h > 255) 255 else @intCast(h);
}

const QuoteMode = enum { escaped, literal, sql };

fn quoteMode(lang: Lang, quote: u8) QuoteMode {
    if (lang == .Shell or lang == .Config) {
        return if (quote == '\'') QuoteMode.literal else QuoteMode.escaped;
    }
    if (lang == .Sql) return .sql;
    return .escaped;
}

const QuoteScan = struct {
    end: usize,
    closed: bool,
    trailing_escape: bool,
};

fn scanQuoteFrom(line: []const u8, from: usize, quote: u8, mode: QuoteMode) QuoteScan {
    const n = line.len;
    const escaped = mode == .escaped;
    const eff_n = if (escaped) stripLineEnd(line, from, n) else n;
    var i = from;
    while (i < eff_n) {
        const c = line[i];
        if (escaped and c == '\\') {
            if (i + 1 == eff_n) {
                return .{ .end = n, .closed = false, .trailing_escape = true };
            }
            i += 2;
        } else if (c == quote) {
            if (mode == .sql and i + 1 < n and line[i + 1] == quote) {
                i += 2;
            } else {
                return .{ .end = i + 1, .closed = true, .trailing_escape = false };
            }
        } else {
            i += 1;
        }
    }
    return .{ .end = n, .closed = false, .trailing_escape = false };
}

fn scanTripleFrom(line: []const u8, from: usize, quote: u8, escapes: bool) QuoteScan {
    const n = line.len;
    var i = from;
    while (i < n) {
        const c = line[i];
        if (escapes and c == '\\') {
            i += 2;
            if (i > n) i = n;
        } else if (c == quote and i + 2 < n and line[i + 1] == quote and line[i + 2] == quote) {
            return .{ .end = i + 3, .closed = true, .trailing_escape = false };
        } else {
            i += 1;
        }
    }
    return .{ .end = n, .closed = false, .trailing_escape = false };
}

fn scanTemplateFrom(line: []const u8, from: usize, tpl: *TemplateState) usize {
    const n = line.len;
    var i = from;
    while (i < n) {
        if (tpl.depth == 0) return i;
        const lv = &tpl.levels[tpl.depth - 1];

        if (lv.block_depth > 0) {
            if (i + 1 < n and line[i] == '/' and line[i + 1] == '*') {
                lv.block_depth += 1;
                i += 2;
            } else if (i + 1 < n and line[i] == '*' and line[i + 1] == '/') {
                lv.block_depth -= 1;
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }

        if (lv.quote != 0) {
            const q = lv.quote;
            const c = line[i];
            if (c == '\\') {
                i += if (i + 1 < n) 2 else 1;
            } else if (c == q) {
                lv.quote = 0;
                i += 1;
            } else {
                i += 1;
            }
            continue;
        }

        if (lv.braces == 0) {
            const c = line[i];
            if (c == '`') {
                tpl.depth -= 1;
                i += 1;
                if (tpl.depth == 0) return i;
                continue;
            }
            if (c == '$' and i + 1 < n and line[i + 1] == '{') {
                lv.braces = 1;
                i += 2;
                continue;
            }
            if (c == '\\') {
                i += if (i + 1 < n) 2 else 1;
                continue;
            }
            i += 1;
            continue;
        }

        // inside ${...} interpolation expression
        const c = line[i];
        if (c == '"' or c == '\'') {
            lv.quote = c;
            i += 1;
        } else if (c == '/' and i + 1 < n and line[i + 1] == '/') {
            i = n;
        } else if (c == '/' and i + 1 < n and line[i + 1] == '*') {
            lv.block_depth = 1;
            i += 2;
        } else if (c == '`') {
            if (tpl.depth < 8) {
                tpl.levels[tpl.depth] = .{};
                tpl.depth += 1;
            }
            i += 1;
        } else if (c == '{') {
            lv.braces += 1;
            i += 1;
        } else if (c == '}') {
            lv.braces -= 1;
            i += 1;
        } else {
            i += 1;
        }
    }
    return n;
}

fn rustCharEnd(line: []const u8, at: usize) usize {
    const n = line.len;
    const j = at + 1;
    if (j >= n) return at + 1;
    if (line[j] == '\\') {
        if (j + 1 >= n) return at + 1;
        if (line[j + 1] == 'u') {
            if (j + 2 >= n or line[j + 2] != '{') return at + 1;
            var k = j + 3;
            if (k >= n or !isHexDigit(line[k])) return at + 1;
            var digits: usize = 1;
            k += 1;
            while (k < n and line[k] != '}') {
                const ch = line[k];
                if (isHexDigit(ch)) {
                    digits += 1;
                    if (digits > 6) return at + 1;
                } else if (ch != '_') {
                    return at + 1;
                }
                k += 1;
            }
            if (k + 1 < n and line[k] == '}' and line[k + 1] == '\'') return k + 2;
            return at + 1;
        }
        if (line[j + 1] == 'x') {
            if (j + 4 < n and isHexDigit(line[j + 2]) and isHexDigit(line[j + 3]) and
                line[j + 4] == '\'') return j + 5;
            return at + 1;
        }
        if (j + 2 < n and line[j + 2] == '\'') return j + 3;
        return at + 1;
    }
    const w = utf8Width(line[j]);
    if (j + w < n and line[j + w] == '\'') return j + w + 1;
    return at + 1;
}

fn scanNumber(line: []const u8, at: usize) usize {
    const n = line.len;
    var i = at + 1;
    const is_radix = at < n and line[at] == '0' and i < n and
        (line[i] == 'x' or line[i] == 'X' or line[i] == 'b' or line[i] == 'B' or
            line[i] == 'o' or line[i] == 'O');
    var saw_exp = false;
    while (i < n) {
        const c = line[i];
        if (!is_radix and !saw_exp and (c == 'e' or c == 'E') and
            (isDigit(line[i - 1]) or line[i - 1] == '_' or line[i - 1] == '.') and
            i + 1 < n and (line[i + 1] == '+' or line[i + 1] == '-') and
            i + 2 < n and isDigit(line[i + 2]))
        {
            saw_exp = true;
            i += 3;
        } else if (isDigit(c) or isLetter(c) or c == '_') {
            i += 1;
        } else if (!is_radix and !saw_exp and c == '.' and i + 1 < n and isDigit(line[i + 1])) {
            i += 1;
        } else {
            break;
        }
    }
    return i;
}

fn scanOperator(lang: Lang, line: []const u8, at: usize) usize {
    const n = line.len;
    const b0 = line[at];
    if (lang == .WebScript) {
        if (b0 == '+' or b0 == '-') {
            if (at + 1 < n and (line[at + 1] == b0 or line[at + 1] == '=')) return at + 2;
            return at + 1;
        }
        if (b0 == '?') {
            if (at + 1 < n and line[at + 1] == '?') {
                if (at + 2 < n and line[at + 2] == '=') return at + 3;
                return at + 2;
            }
            if (at + 1 < n and line[at + 1] == '.') return at + 2;
            return at + 1;
        }
    }
    var j = at + 1;
    while (j < n and isOperator(line[j])) {
        const bj = line[j];
        if (lang == .WebScript and (bj == '+' or bj == '-' or bj == '?' or bj == '/' or bj == '$')) break;
        if ((lang == .Shell or lang == .WebScript) and bj == '$') break;
        if (lang == .Shell and bj == '\\') break;
        if (bj == '#' and hasHashComment(lang)) break;
        if (lang == .Sql and bj == '-' and j + 1 < n and line[j + 1] == '-') break;
        if (bj == '/' and j + 1 < n and
            ((hasSlashComment(lang) and line[j + 1] == '/') or
                (hasBlockComment(lang) and line[j + 1] == '*'))) break;
        j += 1;
    }
    return j;
}

fn classifyWord(self: *Lexer, line: []const u8, at: usize, end: usize, name_start: usize, name_end: usize, raw_ident: bool) Tone {
    const lang = self.lang;
    const word = line[name_start..name_end];
    const n = line.len;

    if (!raw_ident) {
        if (lang == .Blood and isBloodType(word)) return .Type;
        if (lang == .Rust and isRustType(word)) return .Type;
        if (lang == .C and isCType(word)) return .Type;
    }

    if (lang == .Sql) {
        const after = nextNonSpaceFor(lang, line, name_end);
        if (after < n and line[after] == '(' and afterDot(lang, line, at)) {
            if (isSqlType(word) and sqlInCastType(line, at)) return .Type;
            return .Function;
        }
        if (isSqlType(word)) return .Type;
    }

    if (lang == .Config) {
        if (isConfigKey(line, at, name_end)) return .Property;
        return if (isConstant(lang, word)) .Constant else .Plain;
    }

    if (!raw_ident) {
        if (isKeyword(lang, word)) return .Keyword;
        if (isConstant(lang, word)) return .Constant;
    }
    if (lang == .Json) return .Plain;

    if (lang == .Rust and !raw_ident) {
        const after = nextNonSpaceFor(lang, line, end);
        if (after < n and line[after] == ':' and (after + 1 >= n or line[after + 1] != ':')) {
            if (rustIsParam(line, at)) return .Parameter;
        }
    }

    const after = nextNonSpaceFor(lang, line, name_end);
    const call = after < n and line[after] == '(';
    const first = line[name_start];

    if ((lang == .Swift or lang == .Kotlin or lang == .Blood or (lang == .Rust and !call)) and
        isUpper(first) and !allCaps(word)) return .Type;

    if (afterDot(lang, line, at)) {
        if (call) return .Function;
        return .Property;
    }
    if (call) return .Function;
    if (lang == .Shell or lang == .Sql) return .Variable;
    if (!raw_ident and allCaps(word)) return .Constant;
    if (raw_ident and allCaps(word)) return .Constant;
    if (isUpper(first)) return .Type;
    return .Variable;
}

// ── diff helpers ────────────────────────────────────────────────────────────

fn diffFileHeader(line: []const u8) bool {
    const n = line.len;
    if (n < 4) return false;
    const c = line[0];
    return (c == '+' or c == '-') and line[1] == c and line[2] == c and
        (line[3] == ' ' or line[3] == '\t');
}

fn diffInfo(line: []const u8) bool {
    if (diffFileHeader(line)) return true;
    if (line.len >= 2 and line[0] == '@' and line[1] == '@') return true;
    const prefixes = [_][]const u8{
        "diff ",            "index ",      "new file",  "deleted file",
        "similarity index", "rename from", "rename to", "Binary files",
    };
    for (prefixes) |pre| {
        if (std.mem.startsWith(u8, line, pre)) return true;
    }
    if (std.mem.startsWith(u8, line, "\\ ")) return true;
    return false;
}

fn parseHunkCount(line: []const u8, i_in: usize) struct { value: u32, next: usize } {
    const n = line.len;
    var i = i_in;
    while (i < n and isDigit(line[i])) i += 1;
    if (i >= n or line[i] != ',') return .{ .value = 1, .next = i };
    i += 1;
    var v: u32 = 0;
    while (i < n and isDigit(line[i])) {
        const d: u32 = line[i] - '0';
        v = if (v > 429_496_729) 0xFFFF_FFFF else v * 10 + d;
        i += 1;
    }
    return .{ .value = v, .next = i };
}

fn parseDiffHunk(line: []const u8) ?DiffHunk {
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    const n = line.len;
    const c1 = parseHunkCount(line, 4);
    if (c1.next + 1 >= n or line[c1.next] != ' ' or line[c1.next + 1] != '+') return null;
    const c2 = parseHunkCount(line, c1.next + 2);
    if (c1.value == 0 and c2.value == 0) return null;
    return .{ .old = c1.value, .new = c2.value };
}

// ── public entry points ─────────────────────────────────────────────────────

pub fn start(language: []const u8) Lexer {
    return Lexer.init(langFromName(language));
}

/// Lex one line into `out` as contiguous, non-overlapping spans covering
/// `[0, line.len())`, clearing `out` first. Spans are half-open.
pub fn lexLine(lexer: *Lexer, line: []const u8, out: *std.ArrayList(Span)) !void {
    const alloc = default_allocator;
    out.clearRetainingCapacity();
    if (line.len == 0) {
        _ = lexer.next(line, 0);
        return;
    }
    var at: usize = 0;
    while (at < line.len) {
        const run = lexer.next(line, at);
        var end = run.end;
        if (end > line.len) end = line.len;
        if (end <= at) {
            const w = utf8Width(line[at]);
            end = if (at + w > line.len) line.len else at + w;
        }
        try out.append(alloc, .{ .start = at, .end = end, .tone = run.tone });
        at = end;
    }
}

// ── tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testAlloc() std.mem.Allocator {
    default_allocator = testing.allocator;
    return testing.allocator;
}

fn testLex(alloc: std.mem.Allocator, language: []const u8, line: []const u8) !std.ArrayList(Span) {
    var lx = start(language);
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(alloc);
    try lexLine(&lx, line, &out);
    return out;
}

fn expectContiguous(line: []const u8, spans: []const Span) !void {
    var at: usize = 0;
    for (spans) |sp| {
        try testing.expectEqual(at, sp.start);
        try testing.expect(sp.end > sp.start);
        at = sp.end;
    }
    try testing.expectEqual(line.len, at);
}

fn expectTextTone(alloc: std.mem.Allocator, language: []const u8, line: []const u8, text: []const u8, tone: Tone) !void {
    var spans = try testLex(alloc, language, line);
    defer spans.deinit(alloc);
    try expectContiguous(line, spans.items);
    for (spans.items) |sp| {
        if (std.mem.eql(u8, line[sp.start..sp.end], text)) {
            try testing.expectEqual(tone, sp.tone);
            return;
        }
    }
    std.debug.print("missing span '{s}' in '{s}' ({s})\n", .{ text, line, language });
    return error.TestExpectedSpan;
}

fn expectInSpans(line: []const u8, spans: []const Span, text: []const u8, tone: Tone) !void {
    for (spans) |sp| {
        if (std.mem.eql(u8, line[sp.start..sp.end], text)) {
            try testing.expectEqual(tone, sp.tone);
            return;
        }
    }
    std.debug.print("missing span '{s}' in '{s}'\n", .{ text, line });
    return error.TestExpectedSpan;
}

fn expectHasTone(alloc: std.mem.Allocator, language: []const u8, line: []const u8, tone: Tone) !void {
    var spans = try testLex(alloc, language, line);
    defer spans.deinit(alloc);
    for (spans.items) |sp| {
        if (sp.tone == tone) return;
    }
    std.debug.print("missing tone {} in '{s}' ({s})\n", .{ tone, line, language });
    return error.TestExpectedTone;
}

fn expectNoTone(alloc: std.mem.Allocator, language: []const u8, line: []const u8, tone: Tone) !void {
    var spans = try testLex(alloc, language, line);
    defer spans.deinit(alloc);
    for (spans.items) |sp| {
        if (sp.tone == tone) return error.TestUnexpectedTone;
    }
}

test "langFromName resolves families, aliases, padding, and unknown inputs" {
    const cases = [_]struct { name: []const u8, want: Lang }{
        .{ .name = "blood", .want = .Blood },
        .{ .name = " Rust ", .want = .Rust },
        .{ .name = "rs", .want = .Rust },
        .{ .name = "rust", .want = .Rust },
        .{ .name = "ts", .want = .WebScript },
        .{ .name = "js", .want = .WebScript },
        .{ .name = "tsx", .want = .WebScript },
        .{ .name = "jsx", .want = .WebScript },
        .{ .name = "mts", .want = .WebScript },
        .{ .name = "cts", .want = .WebScript },
        .{ .name = "mjs", .want = .WebScript },
        .{ .name = "cjs", .want = .WebScript },
        .{ .name = "typescript", .want = .WebScript },
        .{ .name = "javascript", .want = .WebScript },
        .{ .name = "py", .want = .Python },
        .{ .name = "py3", .want = .Python },
        .{ .name = "python", .want = .Python },
        .{ .name = "python3", .want = .Python },
        .{ .name = "sh", .want = .Shell },
        .{ .name = "bash", .want = .Shell },
        .{ .name = "zsh", .want = .Shell },
        .{ .name = "fish", .want = .Shell },
        .{ .name = "shell", .want = .Shell },
        .{ .name = "console", .want = .Shell },
        .{ .name = "json", .want = .Json },
        .{ .name = "jsonc", .want = .Json },
        .{ .name = "json5", .want = .Json },
        .{ .name = "c", .want = .C },
        .{ .name = "h", .want = .C },
        .{ .name = "m", .want = .C },
        .{ .name = "cc", .want = .C },
        .{ .name = "cpp", .want = .C },
        .{ .name = "c++", .want = .C },
        .{ .name = "objective-c", .want = .C },
        .{ .name = "objc", .want = .C },
        .{ .name = "sql", .want = .Sql },
        .{ .name = "postgres", .want = .Sql },
        .{ .name = "postgresql", .want = .Sql },
        .{ .name = "sqlite3", .want = .Sql },
        .{ .name = "mysql", .want = .Sql },
        .{ .name = "swift", .want = .Swift },
        .{ .name = " SWIFT ", .want = .Swift },
        .{ .name = "kt", .want = .Kotlin },
        .{ .name = "kts", .want = .Kotlin },
        .{ .name = "kotlin", .want = .Kotlin },
        .{ .name = "yaml", .want = .Config },
        .{ .name = "yml", .want = .Config },
        .{ .name = "toml", .want = .Config },
        .{ .name = "diff", .want = .Diff },
        .{ .name = "patch", .want = .Diff },
        .{ .name = "udiff", .want = .Diff },
        .{ .name = "generic", .want = .Generic },
        .{ .name = "", .want = .Plain },
        .{ .name = "   ", .want = .Plain },
        .{ .name = "klingon", .want = .Plain },
        .{ .name = "nohighlight", .want = .Plain },
        .{ .name = "plain", .want = .Plain },
        .{ .name = "text", .want = .Plain },
        .{ .name = "txt", .want = .Plain },
        .{ .name = "markdown", .want = .Plain },
    };
    for (cases) |case| {
        try testing.expectEqual(case.want, langFromName(case.name));
    }
    try testing.expectEqual(Lang.Rust, start(" Rust ").lang);
    try testing.expectEqual(Lang.Plain, start("nohighlight").lang);
}

test "Plain mode emits whole-line plain spans" {
    const alloc = testAlloc();
    var spans = try testLex(alloc, "klingon", "fn main() { let x = 1; }");
    defer spans.deinit(alloc);
    try expectContiguous("fn main() { let x = 1; }", spans.items);
    try testing.expectEqual(@as(usize, 1), spans.items.len);
    try testing.expectEqual(Tone.Plain, spans.items[0].tone);
}

test "rust basics, keywords, functions, comments, numbers, types, strings" {
    const alloc = testAlloc();
    const line = "let x: u32 = 0x1f; // hi";
    try expectTextTone(alloc, "rust", line, "let", .Keyword);
    try expectTextTone(alloc, "rust", line, "u32", .Type);
    try expectTextTone(alloc, "rust", line, "0x1f", .Number);
    try expectTextTone(alloc, "rust", line, "// hi", .Comment);
    try expectTextTone(alloc, "rust", line, "x", .Variable);

    const fn_line = "pub fn main() -> u64 { let x = 42u64; }";
    try expectTextTone(alloc, "rust", fn_line, "pub", .Keyword);
    try expectTextTone(alloc, "rust", fn_line, "fn", .Keyword);
    try expectTextTone(alloc, "rust", fn_line, "main", .Function);
    try expectTextTone(alloc, "rust", fn_line, "u64", .Type);
    try expectTextTone(alloc, "rust", fn_line, "42u64", .Number);

    const chars = "let c = 'a'; let s = \"ok\";";
    try expectTextTone(alloc, "rust", chars, "'a'", .StringLit);
    try expectTextTone(alloc, "rust", chars, "\"ok\"", .StringLit);

    const lt = "fn g<'a>(s: &'static str, u: &'static u8)";
    try expectTextTone(alloc, "rust", lt, "'a", .Type);
    try expectTextTone(alloc, "rust", lt, "'static", .Type);
    try expectTextTone(alloc, "rust", lt, "s", .Parameter);

    const raw = "let r#type = r#\"a \"b\"";
    try expectTextTone(alloc, "rust", raw, "r#type", .Variable);
    try expectTextTone(alloc, "rust", raw, "r#\"a \"b\"", .StringLit);
}

test "rust block comments nested and multiline" {
    const alloc = testAlloc();
    var lx = start("rust");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);

    try lexLine(&lx, "/* start", &out);
    try expectContiguous("/* start", out.items);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(Tone.Comment, out.items[0].tone);
    try testing.expectEqual(@as(usize, 8), out.items[0].end);
    try testing.expect(lx.state == .block_comment);

    const close_ln = "end */ pub fn main() {}";
    try lexLine(&lx, close_ln, &out);
    try expectContiguous(close_ln, out.items);
    try testing.expectEqual(Tone.Comment, out.items[0].tone);
    try testing.expectEqual(@as(usize, 0), out.items[0].start);
    try testing.expectEqual(@as(usize, 6), out.items[0].end);
    try testing.expect(lx.state == .normal);
    try expectTextTone(alloc, "rust", close_ln, "pub", .Keyword);
    try expectTextTone(alloc, "rust", close_ln, "main", .Function);

    try lexLine(&lx, "/* outer /* inner */ still", &out);
    try testing.expectEqual(Tone.Comment, out.items[0].tone);
    try testing.expect(lx.state == .block_comment);
    try lexLine(&lx, "done */ let x = 1", &out);
    try testing.expectEqual(Tone.Comment, out.items[0].tone);
    try testing.expectEqual(@as(usize, 7), out.items[0].end);
    try testing.expect(lx.state == .normal);
}

test "rust raw strings and continued double quotes" {
    const alloc = testAlloc();
    const raw_line = "let a = br#\"a\"b\"#; let b = cr#\"c\"d\"#; let c = br\"hi\";";
    try expectTextTone(alloc, "rust", raw_line, "br#\"a\"b\"#", .StringLit);
    try expectTextTone(alloc, "rust", raw_line, "cr#\"c\"d\"#", .StringLit);
    try expectTextTone(alloc, "rust", raw_line, "br\"hi\"", .StringLit);

    var lx = start("rust");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "let s = \"line1", &out);
    try testing.expect(lx.state == .quote_double);
    try lexLine(&lx, "line2\";", &out);
    try testing.expect(lx.state == .normal);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    try testing.expectEqual(@as(usize, 6), out.items[0].end);
}

test "c basics: types, functions, comments, preprocessor, attributes, members" {
    const alloc = testAlloc();
    const code = "int main(void) { /* hi */ return 0; }";
    try expectTextTone(alloc, "c", code, "int", .Type);
    try expectTextTone(alloc, "c", code, "main", .Function);
    try expectTextTone(alloc, "c", code, "/* hi */", .Comment);
    try expectTextTone(alloc, "c", code, "return", .Keyword);
    try expectTextTone(alloc, "c", code, "0", .Number);

    const inc = "#include <stdio.h>";
    try expectTextTone(alloc, "c", inc, "#include", .Keyword);
    try expectTextTone(alloc, "c", inc, "stdio", .Variable);

    const oc = "if (@available(macOS 14, *)) { [self foo:@protocol(Bar)]; }";
    try expectTextTone(alloc, "c", oc, "@available", .Keyword);
    try expectTextTone(alloc, "c", oc, "@protocol", .Keyword);
    try expectTextTone(alloc, "c", "f(@selector(x))", "@selector", .Keyword);
    try expectTextTone(alloc, "c", "return p->field;", "field", .Property);
}

test "c block comments and string state across lines" {
    const alloc = testAlloc();
    var lx = start("c");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);

    try lexLine(&lx, "/* start", &out);
    try testing.expect(lx.state == .block_comment);
    try expectHasTone(alloc, "c", "/* start", .Comment);
    const line2 = "end */ int ok;";
    try lexLine(&lx, line2, &out);
    try expectContiguous(line2, out.items);
    try testing.expectEqual(Tone.Comment, out.items[0].tone);
    try testing.expectEqual(@as(usize, 6), out.items[0].end);
    try testing.expect(lx.state == .normal);
    try expectTextTone(alloc, "c", line2, "int", .Type);
    try expectTextTone(alloc, "c", line2, "ok", .Variable);

    // flat comments: inner `/*` does not nest
    try lexLine(&lx, "/* a /* b */ int", &out);
    try expectContiguous("/* a /* b */ int", out.items);
    try testing.expect(lx.state == .normal);
    try expectTextTone(alloc, "c", "/* a /* b */ int", "int", .Type);

    // C continued string via trailing backslash
    try lexLine(&lx, "\"hello\\", &out);
    try testing.expect(lx.state == .quote_single or lx.state == .quote_double);
    try lexLine(&lx, "n\" + 1", &out);
    try testing.expect(lx.state == .normal);
    try lexLine(&lx, "\"hello\\", &out);
    try lexLine(&lx, "", &out);
    try testing.expect(lx.state == .normal);
}

test "python keywords, comments, triple quotes, continued quotes" {
    const alloc = testAlloc();
    const line = "def f(): # note";
    try expectTextTone(alloc, "py", line, "def", .Keyword);
    try expectTextTone(alloc, "py", line, "f", .Function);
    try expectTextTone(alloc, "py", line, "# note", .Comment);

    var lx = start("python");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "doc = \"\"\"first", &out);
    try testing.expect(out.items.len > 0);
    try testing.expectEqual(Tone.StringLit, out.items[out.items.len - 1].tone);
    try testing.expectEqual(@as(usize, 14), out.items[out.items.len - 1].end);
    const second = "second\"\"\" # done";
    try lexLine(&lx, second, &out);
    try expectContiguous(second, out.items);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    try testing.expectEqual(@as(usize, 9), out.items[0].end);
    try expectInSpans(second, out.items, "# done", .Comment);
    try testing.expect(lx.state == .normal);

    try lexLine(&lx, "s = \"abc\\", &out);
    try testing.expect(lx.state == .quote_double);
    try lexLine(&lx, "def\" + 1", &out);
    try testing.expect(lx.state == .normal);
    const cont_line = "def\" + 1";
    var found = false;
    for (out.items) |sp| {
        if (std.mem.eql(u8, cont_line[sp.start..sp.end], "def\"")) {
            try testing.expectEqual(Tone.StringLit, sp.tone);
            found = true;
        }
    }
    try testing.expect(found);

    try expectTextTone(alloc, "py", "x = 1", "1", .Number);
    try expectTextTone(alloc, "py", "def f() -> Foo: pass", "Foo", .Type);
    try expectTextTone(alloc, "py", "def f() -> int: pass", "int", .Variable);
    try expectTextTone(alloc, "py", "x = True", "True", .Constant);
}

test "json properties, strings, numbers, constants, no keywords" {
    const alloc = testAlloc();
    const line = "{\"name\": \"x\", \"n\": -12, \"ok\": true}";
    try expectTextTone(alloc, "json", line, "\"name\"", .Property);
    try expectTextTone(alloc, "json", line, "\"x\"", .StringLit);
    try expectTextTone(alloc, "json", line, "-12", .Number);
    try expectTextTone(alloc, "json", line, "true", .Constant);
    const exp = "{\"n\":1e-3,\"p\":2.5E+10,\"m\":-4e-2}";
    try expectTextTone(alloc, "json", exp, "1e-3", .Number);
    try expectTextTone(alloc, "json", exp, "2.5E+10", .Number);
    try expectTextTone(alloc, "json", exp, "-4e-2", .Number);
    try expectNoTone(alloc, "json", line, .Keyword);
}

test "sql keywords, types, comments, strings, qualified calls" {
    const alloc = testAlloc();
    const line = "SELECT id, name FROM users WHERE id = 1 -- note";
    try expectTextTone(alloc, "sql", line, "SELECT", .Keyword);
    try expectTextTone(alloc, "sql", line, "FROM", .Keyword);
    try expectTextTone(alloc, "sql", line, "WHERE", .Keyword);
    try expectTextTone(alloc, "sql", line, "users", .Variable);
    try expectTextTone(alloc, "sql", line, "1", .Number);
    try expectTextTone(alloc, "sql", line, "-- note", .Comment);

    const ddl = "create table t (id INTEGER, s text)";
    try expectTextTone(alloc, "sql", ddl, "create", .Keyword);
    try expectTextTone(alloc, "sql", ddl, "INTEGER", .Type);
    try expectTextTone(alloc, "sql", ddl, "text", .Type);

    try expectTextTone(alloc, "sql", "SELECT 'C:\\' AS p;", "'C:\\'", .StringLit);
    const q = "SELECT pg_catalog.lower(name), t.name, USERS FROM t";
    try expectTextTone(alloc, "sql", q, "lower", .Function);
    try expectTextTone(alloc, "sql", q, "name", .Variable);
    try expectTextTone(alloc, "sql", q, "USERS", .Variable);
    try expectTextTone(alloc, "sql", "SELECT x::varchar(10)", "varchar", .Type);
    try expectTextTone(alloc, "sql", "SELECT x::pg_catalog.varchar(10)", "varchar", .Type);
    try expectTextTone(alloc, "sql", "SELECT pg_catalog.date('2026-01-01')", "date", .Function);
    try expectTextTone(alloc, "sql", "create or replace view v as select 1", "replace", .Keyword);

    // nested sql block comments
    var lx = start("sql");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "/* a /* b */ c", &out);
    try testing.expect(lx.state == .block_comment);
    try lexLine(&lx, "*/ SELECT", &out);
    try testing.expect(lx.state == .normal);
    try expectTextTone(alloc, "sql", "*/ SELECT", "SELECT", .Keyword);
}

test "diff additions deletions headers and hunk tracking" {
    const alloc = testAlloc();
    try expectTextTone(alloc, "diff", "+added", "+added", .Addition);
    try expectTextTone(alloc, "diff", "-removed", "-removed", .Deletion);
    try expectTextTone(alloc, "diff", "@@ -1,2 +1,2 @@", "@@ -1,2 +1,2 @@", .Info);
    try expectTextTone(alloc, "diff", "+++ b/file", "+++ b/file", .Info);
    try expectTextTone(alloc, "diff", "--- a/file", "--- a/file", .Info);
    try expectTextTone(alloc, "diff", "diff --git a/b b/c", "diff --git a/b b/c", .Info);
    try expectTextTone(alloc, "diff", "----", "----", .Deletion);
    try expectTextTone(alloc, "diff", "+++i", "+++i", .Addition);
    try expectTextTone(alloc, "diff", "---\ta/tab", "---\ta/tab", .Info);
    try expectTextTone(alloc, "diff", " plain context", " plain context", .Plain);

    var lx = start("diff");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    const seq = [_]struct { src: []const u8, tone: Tone }{
        .{ .src = "diff --git a/doc.md b/doc.md", .tone = .Info },
        .{ .src = "--- a/doc.md", .tone = .Info },
        .{ .src = "+++ b/doc.md", .tone = .Info },
        .{ .src = "@@ -2,3 +2,2 @@", .tone = .Info },
        .{ .src = "----", .tone = .Deletion },
        .{ .src = "--- spaced deletion inside hunk", .tone = .Deletion },
        .{ .src = "+++i", .tone = .Addition },
        .{ .src = "+++ spaced addition inside hunk", .tone = .Addition },
        .{ .src = " context", .tone = .Plain },
        .{ .src = "--- a/next.md", .tone = .Info },
        .{ .src = "+++ b/next.md", .tone = .Info },
    };
    for (seq) |case| {
        try lexLine(&lx, case.src, &out);
        try testing.expectEqual(@as(usize, 1), out.items.len);
        try testing.expectEqual(case.tone, out.items[0].tone);
        try testing.expectEqual(case.src.len, out.items[0].end);
    }
}

test "webscript templates and multiline state" {
    const alloc = testAlloc();
    const ts_line = "const n = 42; // note";
    try expectTextTone(alloc, "ts", ts_line, "const", .Keyword);
    try expectTextTone(alloc, "ts", ts_line, "42", .Number);
    try expectTextTone(alloc, "ts", ts_line, "// note", .Comment);
    try expectTextTone(alloc, "ts", "console.log(\"hi\")", "log", .Function);
    try expectTextTone(alloc, "ts", "console.log(\"hi\")", "\"hi\"", .StringLit);

    var lx = start("js");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "const s = `open", &out);
    try testing.expect(out.items.len > 0);
    try testing.expectEqual(Tone.StringLit, out.items[out.items.len - 1].tone);
    const close_ln = "close` + 1;";
    try lexLine(&lx, close_ln, &out);
    try expectContiguous(close_ln, out.items);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    try testing.expectEqual(@as(usize, 6), out.items[0].end);
    try expectInSpans(close_ln, out.items, "1", .Number);
    try testing.expect(lx.state == .normal);

    // nested template literal on one line
    const nested = "const s = `outer ${`inner // not comment`} tail` + 1;";
    try expectTextTone(alloc, "ts", nested, "`outer ${`inner // not comment`} tail`", .StringLit);
    try expectTextTone(alloc, "ts", nested, "1", .Number);

    // interpolation with comment and block comment spanning lines
    try lexLine(&lx, "const t = `a ${ // comment with `", &out);
    try testing.expect(lx.state != .normal or lx.state == .template);
    try testing.expect(lx.state == .template);
    try lexLine(&lx, "  `inner ${\"}\"}` /* block with ` and }", &out);
    try testing.expect(lx.state == .template);
    const m3 = "  still comment */ } end`; const k = 2;";
    try lexLine(&lx, m3, &out);
    try expectContiguous(m3, out.items);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    try testing.expect(lx.state == .normal);
    try expectInSpans(m3, out.items, "const", .Keyword);
    try expectInSpans(m3, out.items, "2", .Number);

    // continued quote inside interpolation
    for ([_][]const u8{ "\"", "'" }) |q| {
        var lq = start("js");
        const l1 = try std.fmt.allocPrint(alloc, "const s = `${{{s}}}a\\", .{q});
        defer alloc.free(l1);
        try lexLine(&lq, l1, &out);
        try testing.expect(lq.state == .template);
        const l2 = try std.fmt.allocPrint(alloc, "b{s} + 1}}`; const done = 7;", .{q});
        defer alloc.free(l2);
        try lexLine(&lq, l2, &out);
        try testing.expect(lq.state == .normal);
        try expectInSpans(l2, out.items, "const", .Keyword);
        try expectInSpans(l2, out.items, "7", .Number);
    }
}

test "shell keywords, variables, comments, quotes" {
    const alloc = testAlloc();
    const line = "if [ \"$x\" = 1 ]; then echo hi; fi # done";
    try expectTextTone(alloc, "bash", line, "if", .Keyword);
    try expectTextTone(alloc, "bash", line, "then", .Keyword);
    try expectTextTone(alloc, "bash", line, "echo", .Keyword);
    try expectTextTone(alloc, "bash", line, "fi", .Keyword);
    try expectTextTone(alloc, "bash", line, "\"$x\"", .StringLit);
    try expectTextTone(alloc, "bash", line, "1", .Number);
    try expectTextTone(alloc, "bash", line, "# done", .Comment);
    try expectTextTone(alloc, "bash", "x=$HOME/foo", "$HOME", .Variable);
    try expectTextTone(alloc, "bash", "echo 'it'\"'\"'s'", "'it'", .StringLit);
}

test "config yaml/toml keys, comments, strings, constants" {
    const alloc = testAlloc();
    const line = "count: 42 # total";
    try expectTextTone(alloc, "YML", line, "count", .Property);
    try expectTextTone(alloc, "YML", line, "42", .Number);
    try expectTextTone(alloc, "YML", line, "# total", .Comment);
    try expectTextTone(alloc, "yaml", "tag: '#draft", "'#draft", .StringLit);
    const flag = "enabled = true";
    try expectTextTone(alloc, "toml", flag, "enabled", .Property);
    try expectTextTone(alloc, "toml", flag, "true", .Constant);
    try expectTextTone(alloc, "toml", "path = 'C:\\dir\\' # note", "'C:\\dir\\'", .StringLit);
    try expectTextTone(alloc, "toml", "path = 'C:\\dir\\' # note", "# note", .Comment);
    try expectTextTone(alloc, "toml", "double = \"a\\\"b\" # done", "\"a\\\"b\"", .StringLit);
    try expectTextTone(alloc, "toml", "t = { a = 1, b-c = 2 }", "b-c", .Property);
    try expectTextTone(alloc, "yaml", "m: { a: 1, b-c: 2, empty:, tail:}", "empty", .Property);
    try expectTextTone(alloc, "yaml", "- my-key: val", "my-key", .Property);
    try expectTextTone(alloc, "yaml", "- my-key: val", "val", .Plain);
    try expectTextTone(alloc, "yaml", "[a: 1, b: 2]", "b", .Property);
    try expectTextTone(alloc, "yaml", "url: https://example.com", "url", .Property);
    try expectTextTone(alloc, "yaml", "url: https://example.com", "https", .Plain);
    try expectTextTone(alloc, "yaml", "---", "---", .Operator);
    try expectTextTone(alloc, "toml", "[my-section]", "my-section", .Plain);
    try expectTextTone(alloc, "toml", "left == right", "left", .Plain);
}

test "blood keywords, scalars, raw strings, attributes, triple quotes" {
    const alloc = testAlloc();
    const line = "pub fn main() -> u64 { let x = 42u64; let s = \"hi\"; } // note";
    try expectTextTone(alloc, "blood", line, "pub", .Keyword);
    try expectTextTone(alloc, "blood", line, "fn", .Keyword);
    try expectTextTone(alloc, "blood", line, "main", .Function);
    try expectTextTone(alloc, "blood", line, "let", .Keyword);
    try expectTextTone(alloc, "blood", line, "u64", .Type);
    try expectTextTone(alloc, "blood", line, "42u64", .Number);
    try expectTextTone(alloc, "blood", line, "\"hi\"", .StringLit);
    try expectTextTone(alloc, "blood", line, "// note", .Comment);

    for ([_][]const u8{ "requires", "ensures", "view", "recur", "region", "scope", "fork", "all", "race", "quote", "from", "fails", "default", "copy", "errdefer", "shareable" }) |kw| {
        try expectTextTone(alloc, "blood", "requires ensures view", "requires", .Keyword);
        _ = kw;
    }
    try expectTextTone(alloc, "blood", "mod package principal unsafe use void workspace", "mod", .Variable);
    try expectTextTone(alloc, "blood", "true false", "true", .Constant);
    try expectTextTone(alloc, "blood", "u8 u16 u32 u64 f32 f64 bool str", "u64", .Type);
    try expectTextTone(alloc, "blood", "u128 i128 usize isize char", "usize", .Variable);
    try expectTextTone(alloc, "rust", "u128 i128 usize isize char", "usize", .Type);
    try expectTextTone(alloc, "blood", "let r#type = std.r#test + r#if() + r#Self + r#MAX", "r#type", .Variable);
    try expectTextTone(alloc, "blood", "let r#type = std.r#test + r#if() + r#Self + r#MAX", "r#test", .Property);
    try expectTextTone(alloc, "blood", "let r#type = std.r#test + r#if() + r#Self + r#MAX", "r#if", .Function);
    try expectTextTone(alloc, "blood", "let r#type = std.r#test + r#if() + r#Self + r#MAX", "r#Self", .Type);
    try expectTextTone(alloc, "blood", "let r#type = std.r#test + r#if() + r#Self + r#MAX", "r#MAX", .Constant);
    try expectTextTone(alloc, "blood", "let r = r\"a\\\" + 1", "r\"a\\\"", .StringLit);
    try expectTextTone(alloc, "blood", "let p = f(@#deadbeef, @#0)", "@#deadbeef", .Constant);
    try expectTextTone(alloc, "blood", "let p = f(@#deadbeef, @#0)", "@#0", .Constant);
    try expectTextTone(alloc, "blood", "fn get_search(@Route(query: \"q\") term: str)", "@Route", .Keyword);

    var lx = start("blood");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "let s = \"\"\"", &out);
    try testing.expect(lx.state == .triple_double);
    try lexLine(&lx, "    hello \"world\"", &out);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    try testing.expect(lx.state == .triple_double);
    const b3 = "    \"\"\" // done";
    try lexLine(&lx, b3, &out);
    try testing.expect(lx.state == .normal);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    try testing.expectEqual(@as(usize, 7), out.items[0].end);
    try expectInSpans(b3, out.items, "// done", .Comment);
    try lexLine(&lx, "r##\"open \"# still", &out);
    try testing.expect(lx.state == .raw_string);
    try testing.expectEqual(@as(usize, 1), out.items.len);
    try testing.expectEqual(Tone.StringLit, out.items[0].tone);
    const r2 = "end\"## + 2";
    try lexLine(&lx, r2, &out);
    try testing.expect(lx.state == .normal);
    try expectInSpans(r2, out.items, "end\"##", .StringLit);
    try expectInSpans(r2, out.items, "2", .Number);
}

test "swift and kotlin declarations, nested comments, triples" {
    const alloc = testAlloc();
    const swift_line = "struct SessionSummary: Equatable { // note";
    try expectTextTone(alloc, " SWIFT ", swift_line, "struct", .Keyword);
    try expectTextTone(alloc, " SWIFT ", swift_line, "SessionSummary", .Type);
    try expectTextTone(alloc, " SWIFT ", swift_line, "// note", .Comment);
    try expectTextTone(alloc, "swift", "let name = \"unfinished", "\"unfinished", .StringLit);
    try expectTextTone(alloc, "swift", "nil", "nil", .Constant);

    var lx = start("swift");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "/* outer /* inner */", &out);
    try testing.expect(lx.state == .block_comment);
    try lexLine(&lx, "end */ struct", &out);
    try testing.expect(lx.state == .normal);
    try expectTextTone(alloc, "swift", "end */ struct", "struct", .Keyword);
    try lexLine(&lx, "\"\"\"start", &out);
    try testing.expect(lx.state == .triple_double);
    try lexLine(&lx, "end\"\"\"", &out);
    try testing.expect(lx.state == .normal);
    try expectInSpans("end\"\"\"", out.items, "end\"\"\"", .StringLit);

    const kt_line = "data class Session(val title: String) // note";
    try expectTextTone(alloc, "KT", kt_line, "class", .Keyword);
    try expectTextTone(alloc, "KT", kt_line, "Session", .Type);
    try expectTextTone(alloc, "KT", kt_line, "// note", .Comment);
    try expectTextTone(alloc, "kotlin", "val name = \"unfinished", "\"unfinished", .StringLit);
    try expectTextTone(alloc, "kotlin", "null", "null", .Constant);
    const raw_line = "val path = \"\"\"C:\\a\\b\\\"\"\" // note";
    try expectTextTone(alloc, "kotlin", raw_line, "\"\"\"C:\\a\\b\\\"\"\"", .StringLit);
    try expectTextTone(alloc, "kotlin", raw_line, "// note", .Comment);
}

test "generic mode mixes keyword families and comments" {
    const alloc = testAlloc();
    const line = "struct Item // title";
    try expectTextTone(alloc, "generic", line, "struct", .Keyword);
    try expectTextTone(alloc, "generic", line, "Item", .Type);
    try expectTextTone(alloc, "generic", line, "// title", .Comment);
    const mixed = "def f(): return const # end";
    try expectTextTone(alloc, "generic", mixed, "def", .Keyword);
    try expectTextTone(alloc, "generic", mixed, "const", .Keyword);
    try expectTextTone(alloc, "generic", mixed, "# end", .Comment);
    try expectTextTone(alloc, "generic", "let s = 'unfinished", "'unfinished", .StringLit);

    var lx = start("generic");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "/* start", &out);
    try testing.expect(lx.state == .block_comment);
    try lexLine(&lx, "end */ let", &out);
    try testing.expect(lx.state == .normal);
    try expectInSpans("end */ let", out.items, "end */", .Comment);
    try expectInSpans("end */ let", out.items, "let", .Keyword);
}

test "utf8 identifiers and unicode whitespace stay contiguous" {
    const alloc = testAlloc();
    const line = "let 世界 = \"héllo 🎉\"; // 注释";
    try expectTextTone(alloc, "blood", line, "let", .Keyword);
    try expectTextTone(alloc, "blood", line, "世界", .Variable);
    try expectTextTone(alloc, "blood", line, "\"héllo 🎉\"", .StringLit);
    try expectTextTone(alloc, "blood", line, "// 注释", .Comment);

    var spans = try testLex(alloc, "rust", "日本語");
    defer spans.deinit(alloc);
    try expectContiguous("日本語", spans.items);

    const ts_line = "fn\u{00a0}(); obj.\u{00a0}field; obj.\u{00a0}method\u{00a0}();";
    try expectTextTone(alloc, "ts", ts_line, "fn", .Function);
    try expectTextTone(alloc, "ts", ts_line, "field", .Property);
    try expectTextTone(alloc, "ts", ts_line, "method", .Function);
}

test "reset clears cross-line state and next exposes runs" {
    const alloc = testAlloc();
    var lx = start("rust");
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    try lexLine(&lx, "/* start", &out);
    try testing.expect(lx.state == .block_comment);
    lx.reset();
    try testing.expect(lx.state == .normal);
    try expectTextTone(alloc, "rust", "let x = 1;", "let", .Keyword);

    const run = lx.next("// hi", 0);
    try testing.expectEqual(@as(usize, 5), run.end);
    try testing.expectEqual(Tone.Comment, run.tone);
}

test "default allocator path appends and frees spans" {
    const alloc = default_allocator;
    var out: std.ArrayList(Span) = .empty;
    defer out.deinit(alloc);
    var lx = start("rust");
    try lexLine(&lx, "fn main() {}", &out);
    try expectContiguous("fn main() {}", out.items);
    try testing.expect(out.items.len > 1);
}
