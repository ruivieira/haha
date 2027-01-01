//! Deterministic lexical retrieval: BM25F over weighted fields with a
//! character-trigram fallback for identifier and path queries.

const std = @import("std");
const model = @import("model.zig");

const MatchField = model.MatchField;
const RetrieveRequest = model.RetrieveRequest;
const SkillHit = model.SkillHit;
const SkillRecord = model.SkillRecord;
const TrustFilter = model.TrustFilter;

pub const DEFAULT_NAME_WEIGHT: f64 = 3.0;
pub const DEFAULT_TAGS_WEIGHT: f64 = 2.0;
pub const DEFAULT_DESCRIPTION_WEIGHT: f64 = 1.5;
pub const DEFAULT_BODY_WEIGHT: f64 = 0.5;
pub const DEFAULT_BM25_K1: f64 = 1.2;
pub const DEFAULT_BM25_B: f64 = 0.75;
const TRIGRAM_LEN: usize = 3;

pub const LexicalConfig = struct {
    name_weight: f64 = DEFAULT_NAME_WEIGHT,
    tags_weight: f64 = DEFAULT_TAGS_WEIGHT,
    description_weight: f64 = DEFAULT_DESCRIPTION_WEIGHT,
    body_weight: f64 = DEFAULT_BODY_WEIGHT,
    k1: f64 = DEFAULT_BM25_K1,
    b: f64 = DEFAULT_BM25_B,
    default_limit: usize = model.DEFAULT_RETRIEVE_LIMIT,
    index_body: bool = false,

    pub fn default() LexicalConfig {
        return .{};
    }

    pub fn withIndexBody(self: LexicalConfig, index_body: bool) LexicalConfig {
        var config = self;
        config.index_body = index_body;
        return config;
    }
};

fn isAlnum(cp: u21) bool {
    if (cp < 0x80) {
        return std.ascii.isAlphanumeric(@intCast(cp));
    }
    if (cp >= 0x00A1 and cp <= 0x00BF) return false;
    if (cp == 0x00D7 or cp == 0x00F7) return false;
    if (cp >= 0x2000 and cp <= 0x206F) return false;
    if (cp >= 0x2E00 and cp <= 0x2E7F) return false;
    if (cp == 0x3000) return false;
    return true;
}

fn lowerCodepoint(cp: u21) u21 {
    if (cp >= 'A' and cp <= 'Z') return cp + 32;
    if (cp >= 0x00C0 and cp <= 0x00DE and cp != 0x00D7) return cp + 32;
    if (cp >= 0x0100 and cp <= 0x0137) {
        if (cp % 2 == 0) return cp + 1;
    }
    if (cp >= 0x014A and cp <= 0x0177) {
        if (cp % 2 == 0) return cp + 1;
    }
    if (cp >= 0x0391 and cp <= 0x03A9) return cp + 32;
    if (cp >= 0x0410 and cp <= 0x042F) return cp + 32;
    return cp;
}

fn isLower(cp: u21) bool {
    return lowerCodepoint(cp) == cp and lowerCodepoint(cp) != toUpperMaybe(cp);
}

fn isUpper(cp: u21) bool {
    return lowerCodepoint(cp) != cp;
}

fn toUpperMaybe(cp: u21) u21 {
    if (cp >= 'a' and cp <= 'z') return cp - 32;
    if (cp >= 0x00E0 and cp <= 0x00FE and cp != 0x00F7) return cp - 32;
    if (cp >= 0x0101 and cp <= 0x0138) {
        if (cp % 2 == 1) return cp - 1;
    }
    if (cp >= 0x014B and cp <= 0x0178) {
        if (cp % 2 == 1) return cp - 1;
    }
    if (cp >= 0x03B1 and cp <= 0x03C9) return cp - 32;
    if (cp >= 0x0430 and cp <= 0x044F) return cp - 32;
    return cp;
}

fn decodeCodepoints(allocator: std.mem.Allocator, text: []const u8) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + n > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + n]) catch {
            i += 1;
            continue;
        };
        out.append(allocator, cp) catch return error.OutOfMemory;
        i += n;
    }
    return out.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn appendCodepoint(allocator: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return error.OutOfMemory;
    out.appendSlice(allocator, buf[0..n]) catch return error.OutOfMemory;
}

/// Deterministically tokenize text: split on non-alphanumerics and camelCase
/// boundaries, lowercase Unicode.
pub fn tokenize(allocator: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    const cps = try decodeCodepoints(allocator, text);
    var tokens: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var previous: ?u21 = null;

    for (cps, 0..) |cp, index| {
        if (!isAlnum(cp)) {
            if (current.items.len > 0) {
                const token = current.toOwnedSlice(allocator) catch return error.OutOfMemory;
                tokens.append(allocator, token) catch return error.OutOfMemory;
                current = .empty;
            }
            previous = null;
            continue;
        }
        if (previous) |prev| {
            const lower_to_upper = isLower(prev) and isUpper(cp);
            const acronym_end = isUpper(prev) and isUpper(cp) and
                index + 1 < cps.len and isLower(cps[index + 1]);
            if ((lower_to_upper or acronym_end) and current.items.len > 0) {
                const token = current.toOwnedSlice(allocator) catch return error.OutOfMemory;
                tokens.append(allocator, token) catch return error.OutOfMemory;
                current = .empty;
            }
        }
        try appendCodepoint(allocator, &current, lowerCodepoint(cp));
        previous = cp;
    }
    if (current.items.len > 0) {
        const token = current.toOwnedSlice(allocator) catch return error.OutOfMemory;
        tokens.append(allocator, token) catch return error.OutOfMemory;
    }
    return tokens.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn addTrigrams(allocator: std.mem.Allocator, map: *std.StringHashMap(void), text: []const u8) !void {
    const cps = try decodeCodepoints(allocator, text);
    var lowered: std.ArrayList(u21) = .empty;
    for (cps) |cp| lowered.append(allocator, lowerCodepoint(cp)) catch return error.OutOfMemory;
    if (lowered.items.len == 0) return;
    if (lowered.items.len < TRIGRAM_LEN) {
        var buf: std.ArrayList(u8) = .empty;
        for (lowered.items) |cp| try appendCodepoint(allocator, &buf, cp);
        const key = buf.toOwnedSlice(allocator) catch return error.OutOfMemory;
        map.put(key, {}) catch return error.OutOfMemory;
        return;
    }
    var i: usize = 0;
    while (i + TRIGRAM_LEN <= lowered.items.len) : (i += 1) {
        var buf: std.ArrayList(u8) = .empty;
        for (lowered.items[i .. i + TRIGRAM_LEN]) |cp| try appendCodepoint(allocator, &buf, cp);
        const key = buf.toOwnedSlice(allocator) catch return error.OutOfMemory;
        map.put(key, {}) catch return error.OutOfMemory;
    }
}

const FieldFreqs = struct {
    name: u32 = 0,
    description: u32 = 0,
    tags: u32 = 0,
    body: u32 = 0,

    fn total(self: FieldFreqs) u32 {
        return self.name + self.description + self.tags + self.body;
    }
};

const FieldTag = enum { name, description, tags, body };

const DocTokens = struct {
    len_name: usize = 0,
    len_description: usize = 0,
    len_tags: usize = 0,
    len_body: usize = 0,
    freqs: std.StringHashMap(FieldFreqs),

    fn addTokens(self: *DocTokens, tokens: []const []const u8, field: FieldTag) !void {
        for (tokens) |token| {
            const gop = self.freqs.getOrPut(token) catch return error.OutOfMemory;
            if (!gop.found_existing) gop.value_ptr.* = .{};
            switch (field) {
                .name => gop.value_ptr.name += 1,
                .description => gop.value_ptr.description += 1,
                .tags => gop.value_ptr.tags += 1,
                .body => gop.value_ptr.body += 1,
            }
        }
    }
};

fn buildDoc(allocator: std.mem.Allocator, record: SkillRecord, config: LexicalConfig) !DocTokens {
    const freqs = std.StringHashMap(FieldFreqs).init(allocator);
    var doc = DocTokens{ .freqs = freqs };
    const name_tokens = try tokenize(allocator, record.name);
    doc.len_name = name_tokens.len;
    try doc.addTokens(name_tokens, .name);

    const description_tokens = try tokenize(allocator, record.description);
    doc.len_description = description_tokens.len;
    try doc.addTokens(description_tokens, .description);

    var tag_tokens: std.ArrayList([]const u8) = .empty;
    for (record.tags) |tag| {
        const tokens = try tokenize(allocator, tag);
        for (tokens) |token| tag_tokens.append(allocator, token) catch return error.OutOfMemory;
    }
    doc.len_tags = tag_tokens.items.len;
    try doc.addTokens(tag_tokens.items, .tags);

    if (config.index_body) {
        if (record.body) |body| {
            const body_tokens = try tokenize(allocator, body);
            doc.len_body = body_tokens.len;
            try doc.addTokens(body_tokens, .body);
        }
    }
    return doc;
}

fn fieldNorm(len: usize, avg: f64, b: f64) f64 {
    if (avg <= 0.0) return 1.0;
    return 1.0 - b + b * (@as(f64, @floatFromInt(len)) / avg);
}

fn queryTerms(allocator: std.mem.Allocator, query: []const u8) ![]const []const u8 {
    const tokens = try tokenize(allocator, query);
    var seen = std.StringHashMap(void).init(allocator);
    var terms: std.ArrayList([]const u8) = .empty;
    for (tokens) |token| {
        if (!seen.contains(token)) {
            seen.put(token, {}) catch return error.OutOfMemory;
            terms.append(allocator, token) catch return error.OutOfMemory;
        }
    }
    return terms.toOwnedSlice(allocator) catch error.OutOfMemory;
}

fn isIdentifierLike(query: []const u8) bool {
    for (query) |ch| {
        if (ch == '_' or ch == '-' or ch == '.' or ch == '/') return true;
    }
    return false;
}

fn bm25Hits(
    outer: std.mem.Allocator,
    scratch: std.mem.Allocator,
    records: []const SkillRecord,
    config: LexicalConfig,
    query: []const u8,
) ![]const SkillHit {
    const terms = try queryTerms(scratch, query);
    if (terms.len == 0 or records.len == 0) return &.{};

    var docs: std.ArrayList(DocTokens) = .empty;
    for (records) |record| {
        const doc = try buildDoc(scratch, record, config);
        docs.append(scratch, doc) catch return error.OutOfMemory;
    }
    const count: f64 = @floatFromInt(docs.items.len);
    var sum_name: usize = 0;
    var sum_description: usize = 0;
    var sum_tags: usize = 0;
    var sum_body: usize = 0;
    for (docs.items) |doc| {
        sum_name += doc.len_name;
        sum_description += doc.len_description;
        sum_tags += doc.len_tags;
        sum_body += doc.len_body;
    }
    const avg_name = @as(f64, @floatFromInt(sum_name)) / count;
    const avg_description = @as(f64, @floatFromInt(sum_description)) / count;
    const avg_tags = @as(f64, @floatFromInt(sum_tags)) / count;
    const avg_body = @as(f64, @floatFromInt(sum_body)) / count;

    var doc_freq = std.StringHashMap(usize).init(scratch);
    for (docs.items) |doc| {
        var it = doc.freqs.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.total() > 0) {
                const gop = doc_freq.getOrPut(entry.key_ptr.*) catch return error.OutOfMemory;
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
        }
    }

    var hits: std.ArrayList(SkillHit) = .empty;
    for (records, docs.items) |record, doc| {
        var score: f64 = 0.0;
        var matched = [4]bool{ false, false, false, false };
        for (terms) |term| {
            const freqs = doc.freqs.get(term) orelse continue;
            const df = doc_freq.get(term) orelse 0;
            const df_f: f64 = @floatFromInt(df);
            const idf = @log(1.0 + (count - df_f + 0.5) / (df_f + 0.5));
            const name_tf = @as(f64, @floatFromInt(freqs.name)) * config.name_weight /
                fieldNorm(doc.len_name, avg_name, config.b);
            const description_tf = @as(f64, @floatFromInt(freqs.description)) * config.description_weight /
                fieldNorm(doc.len_description, avg_description, config.b);
            const tags_tf = @as(f64, @floatFromInt(freqs.tags)) * config.tags_weight /
                fieldNorm(doc.len_tags, avg_tags, config.b);
            const body_tf = if (config.index_body)
                @as(f64, @floatFromInt(freqs.body)) * config.body_weight /
                    fieldNorm(doc.len_body, avg_body, config.b)
            else
                0.0;
            const weighted_tf = name_tf + description_tf + tags_tf + body_tf;
            if (weighted_tf <= 0.0) continue;
            matched[0] = matched[0] or freqs.name > 0;
            matched[1] = matched[1] or freqs.description > 0;
            matched[2] = matched[2] or freqs.tags > 0;
            matched[3] = matched[3] or (freqs.body > 0 and config.index_body);
            score += idf * (weighted_tf * (config.k1 + 1.0)) / (weighted_tf + config.k1);
        }
        if (score <= 0.0 or !std.math.isFinite(score)) continue;
        var fields: std.ArrayList(MatchField) = .empty;
        const field_defs = [_]struct { bool, MatchField }{
            .{ matched[0], .name },
            .{ matched[1], .description },
            .{ matched[2], .tags },
            .{ matched[3], .body },
        };
        for (field_defs) |entry| {
            if (entry[0]) fields.append(outer, entry[1]) catch return error.OutOfMemory;
        }
        hits.append(outer, .{
            .name = record.name,
            .score = score,
            .matched_fields = fields.toOwnedSlice(outer) catch return error.OutOfMemory,
        }) catch return error.OutOfMemory;
    }
    return hits.toOwnedSlice(outer) catch error.OutOfMemory;
}

fn trigramHits(
    outer: std.mem.Allocator,
    scratch: std.mem.Allocator,
    records: []const SkillRecord,
    config: LexicalConfig,
    query: []const u8,
) ![]const SkillHit {
    var query_trigrams = std.StringHashMap(void).init(scratch);
    try addTrigrams(scratch, &query_trigrams, query);
    if (query_trigrams.count() == 0) return &.{};
    var hits: std.ArrayList(SkillHit) = .empty;
    for (records) |record| {
        var field_trigrams = std.StringHashMap(void).init(scratch);
        try addTrigrams(scratch, &field_trigrams, record.name);
        try addTrigrams(scratch, &field_trigrams, record.description);
        for (record.tags) |tag| try addTrigrams(scratch, &field_trigrams, tag);
        if (config.index_body) {
            if (record.body) |body| try addTrigrams(scratch, &field_trigrams, body);
        }
        var shared: usize = 0;
        var qit = query_trigrams.keyIterator();
        while (qit.next()) |trigram| {
            if (field_trigrams.contains(trigram.*)) shared += 1;
        }
        if (shared == 0) continue;
        const score = @as(f64, @floatFromInt(shared)) / @as(f64, @floatFromInt(query_trigrams.count()));
        if (!std.math.isFinite(score) or score <= 0.0) continue;
        const fields = outer.alloc(MatchField, 1) catch return error.OutOfMemory;
        fields[0] = .trigram;
        hits.append(outer, .{ .name = record.name, .score = score, .matched_fields = fields }) catch
            return error.OutOfMemory;
    }
    return hits.toOwnedSlice(outer) catch error.OutOfMemory;
}

fn sortAndTruncate(allocator: std.mem.Allocator, hits: []SkillHit, limit: usize) ![]const SkillHit {
    var list: std.ArrayList(SkillHit) = .empty;
    for (hits) |hit| list.append(allocator, hit) catch return error.OutOfMemory;
    std.mem.sort(SkillHit, list.items, {}, struct {
        fn lessThan(_: void, a: SkillHit, b: SkillHit) bool {
            if (a.score > b.score) return true;
            if (a.score < b.score) return false;
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);
    const n = @min(limit, list.items.len);
    return list.items[0..n];
}

/// BM25F retriever with a trigram fallback.
pub const LexicalRetriever = struct {
    config: LexicalConfig = .{},

    pub fn init(config: LexicalConfig) LexicalRetriever {
        return .{ .config = config };
    }

    pub fn retrieve(
        self: LexicalRetriever,
        allocator: std.mem.Allocator,
        records: []const SkillRecord,
        request: RetrieveRequest,
    ) ![]const SkillHit {
        const limit = request.limit orelse self.config.default_limit;
        if (limit == 0 or std.mem.trim(u8, request.query, " \t\r\n").len == 0) return &.{};
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();

        var filtered: std.ArrayList(SkillRecord) = .empty;
        for (records) |record| {
            const include = switch (request.trust) {
                .all => true,
                .trusted_only => record.trust == .trusted,
            };
            if (include) filtered.append(scratch, record) catch return error.OutOfMemory;
        }
        const bm25 = try bm25Hits(allocator, scratch, filtered.items, self.config, request.query);
        var chosen: []const SkillHit = bm25;
        if (bm25.len == 0 or isIdentifierLike(request.query)) {
            const trigram = try trigramHits(allocator, scratch, filtered.items, self.config, request.query);
            if (trigram.len != 0) chosen = trigram;
        }
        return sortAndTruncate(allocator, @constCast(chosen), limit);
    }
};

/// Retriever returning no hits, used by the `catalog` preset.
pub const NoRetrieval = struct {
    pub fn retrieve(
        _: NoRetrieval,
        _: std.mem.Allocator,
        _: []const SkillRecord,
        _: RetrieveRequest,
    ) ![]const SkillHit {
        return &.{};
    }
};

test "tokenizer splits camel case acronyms paths and unicode" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const cases = [_]struct { input: []const u8, expected: []const []const u8 }{
        .{ .input = "gitRelease", .expected = &.{ "git", "release" } },
        .{ .input = "HTTPServer", .expected = &.{ "http", "server" } },
        .{ .input = "snake_case_name", .expected = &.{ "snake", "case", "name" } },
        .{ .input = "src/foo/bar.rs", .expected = &.{ "src", "foo", "bar", "rs" } },
        .{ .input = "Café ÉCLAIR", .expected = &.{ "café", "éclair" } },
    };
    for (cases) |case| {
        const tokens = try tokenize(a, case.input);
        try std.testing.expectEqual(case.expected.len, tokens.len);
        for (case.expected, 0..) |expected, i| {
            try std.testing.expectEqualStrings(expected, tokens[i]);
        }
    }
}

fn testRecord(name: []const u8, description: []const u8, tags: []const []const u8, body: []const u8) SkillRecord {
    return .{
        .name = name,
        .description = description,
        .tags = tags,
        .body = body,
        .content_hash = model.ContentHash.of(name),
    };
}

test "bm25 field weights rank name above tags above description" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const records = [_]SkillRecord{
        testRecord("alpha", "one two", &.{ "t1", "t2" }, "body"),
        testRecord("beta", "alpha two", &.{ "t1", "t2" }, "body"),
        testRecord("gamma", "one two", &.{ "alpha", "t2" }, "body"),
    };
    const retriever = LexicalRetriever.init(.{});
    const hits = try retriever.retrieve(a, &records, RetrieveRequest.new("alpha"));
    try std.testing.expectEqual(@as(usize, 3), hits.len);
    try std.testing.expectEqualStrings("alpha", hits[0].name);
    try std.testing.expectEqualStrings("gamma", hits[1].name);
    try std.testing.expectEqualStrings("beta", hits[2].name);
    try std.testing.expect(hits[0].score > hits[1].score);
    try std.testing.expect(hits[1].score > hits[2].score);
    try std.testing.expectEqual(MatchField.name, hits[0].matched_fields[0]);
    try std.testing.expectEqual(MatchField.description, hits[2].matched_fields[0]);

    const body_hits = try retriever.retrieve(a, records[0..1], RetrieveRequest.new("body"));
    try std.testing.expect(body_hits.len == 0);
    const indexed = LexicalRetriever.init(LexicalConfig.default().withIndexBody(true));
    const indexed_hits = try indexed.retrieve(a, records[0..1], RetrieveRequest.new("body"));
    try std.testing.expectEqual(@as(usize, 1), indexed_hits.len);
    try std.testing.expectEqual(MatchField.body, indexed_hits[0].matched_fields[0]);
}

test "lexical trigram fallback trust filter limit and ties" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const records = [_]SkillRecord{
        testRecord("git-release", "Cut a tagged release", &.{ "git", "release" }, "Tag"),
        testRecord("code-review", "Review a pull request", &.{ "review", "pr" }, "Read"),
        testRecord("sql-migration", "Write a database schema migration", &.{ "sql", "database" }, "Create"),
        .{ .name = "project-skill", .description = "cut release", .trust = .untrusted, .content_hash = model.ContentHash.of("p") },
    };
    const retriever = LexicalRetriever.init(.{});
    const identifier = try retriever.retrieve(a, &records, RetrieveRequest.new("git-release"));
    try std.testing.expectEqualStrings("git-release", identifier[0].name);
    try std.testing.expectEqual(MatchField.trigram, identifier[0].matched_fields[0]);

    const distrust = try retriever.retrieve(a, &records, RetrieveRequest.new("project-skill"));
    try std.testing.expect(distrust.len > 0);
    const trusted = try retriever.retrieve(
        a,
        &records,
        RetrieveRequest.new("project-skill").withTrust(.trusted_only),
    );
    for (trusted) |hit| try std.testing.expect(!std.mem.eql(u8, hit.name, "project-skill"));

    const ties = [_]SkillRecord{
        testRecord("zeta", "same description", &.{}, "body"),
        testRecord("alpha", "same description", &.{}, "body"),
        testRecord("middle", "same description", &.{}, "body"),
    };
    const limited = try retriever.retrieve(a, &ties, RetrieveRequest.new("description").withLimit(2));
    try std.testing.expectEqual(@as(usize, 2), limited.len);
    try std.testing.expectEqualStrings("alpha", limited[0].name);
    try std.testing.expectEqualStrings("middle", limited[1].name);
    const zero = try retriever.retrieve(a, &ties, RetrieveRequest.new("description").withLimit(0));
    try std.testing.expectEqual(@as(usize, 0), zero.len);
    const empty = try retriever.retrieve(a, &ties, RetrieveRequest.new("   "));
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    const none = try (NoRetrieval{}).retrieve(a, &ties, RetrieveRequest.new("description"));
    try std.testing.expectEqual(@as(usize, 0), none.len);
}
