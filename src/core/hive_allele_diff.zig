//! Strict Pure-Zig canonical git unified-diff parser, validator, and deterministic in-memory applier.
const std = @import("std");
const screen = @import("hive_pckg_screen.zig");
const Allocator = std.mem.Allocator;

pub const max_diff_bytes: usize = 64 * 1024;
pub const max_hunks: usize = 64;
pub const max_path_bytes: usize = 256;
pub const max_materialized_bytes: usize = screen.max_source_bytes;

pub const DiffError = Allocator.Error || screen.ScreenError || error{
    EmptyDiff,
    DiffTooLarge,
    InvalidHeader,
    InvalidPath,
    PathMismatch,
    BinaryPatchForbidden,
    SymlinkForbidden,
    InvalidHunkHeader,
    TooManyHunks,
    UnsortedOrOverlappingHunks,
    HunkOverflow,
    HunkLineCountMismatch,
    ContextMismatch,
    TrailingGarbage,
    EmptyMaterialized,
    MaterializedTooLarge,
    InvalidAncestorId,
    InvalidCodeSha,
    CodeHashMismatch,
};

pub const Hunk = struct {
    old_start: usize, // 1-based (0 allowed only when old_count == 0)
    old_count: usize,
    new_start: usize,
    new_count: usize,
    body_start: usize, // index into lines slice
    body_len: usize,

    pub fn oldStart0(self: Hunk) usize {
        return if (self.old_count == 0) self.old_start else self.old_start - 1;
    }

    pub fn oldEnd0(self: Hunk) usize {
        return self.oldStart0() + self.old_count;
    }
};

pub const ParsedDiff = struct {
    rel_path: []const u8,
    lines: [][]const u8,
    hunks: []Hunk,

    pub fn deinit(self: *ParsedDiff, a: Allocator) void {
        a.free(self.lines);
        a.free(self.hunks);
        self.* = undefined;
    }
};

pub const AlleleSubmission = struct {
    ancestor_id: []const u8,
    entry: []const u8,
    code_sha256: []const u8,
    git_diff: []const u8,
};

pub fn validAncestorId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-')) return false;
    return true;
}

pub fn validRelPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes) return false;
    if (path[0] == '/' or path[path.len - 1] == '/') return false;
    for (path) |c| {
        if (c <= 0x20 or c >= 0x7f or c == '\\' or c == ':') return false;
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn checkDiffBytes(diff: []const u8) DiffError!void {
    if (diff.len == 0) return error.EmptyDiff;
    if (diff.len > max_diff_bytes) return error.DiffTooLarge;
    for (diff) |c| {
        if (c == 0) return error.NulByte;
        if (c >= 0x80) return error.NonAscii;
        if (c == '\r' or c == 0x7f or (c < 0x20 and c != '\n' and c != '\t')) return error.ControlByte;
    }
}

fn splitLines(a: Allocator, text: []const u8) Allocator.Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(a);
    if (text.len == 0) return list.toOwnedSlice(a);
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '\n') {
            try list.append(a, text[start..i]);
            start = i + 1;
        }
    }
    if (start < text.len) try list.append(a, text[start..]);
    return list.toOwnedSlice(a);
}

fn parseDec(text: []const u8) DiffError!usize {
    if (text.len == 0 or text.len > 10) return error.InvalidHunkHeader;
    var val: usize = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidHunkHeader;
        val = std.math.mul(usize, val, 10) catch return error.HunkOverflow;
        val = std.math.add(usize, val, c - '0') catch return error.HunkOverflow;
    }
    return val;
}

fn parseRange(spec: []const u8, prefix: u8) DiffError!struct { start: usize, count: usize } {
    if (spec.len < 2 or spec[0] != prefix) return error.InvalidHunkHeader;
    const body = spec[1..];
    if (std.mem.indexOfScalar(u8, body, ',')) |comma| {
        const start = try parseDec(body[0..comma]);
        const count = try parseDec(body[comma + 1 ..]);
        if (start == 0 and count != 0) return error.InvalidHunkHeader;
        _ = std.math.add(usize, start, count) catch return error.HunkOverflow;
        return .{ .start = start, .count = count };
    }
    const start = try parseDec(body);
    if (start == 0) return error.InvalidHunkHeader;
    return .{ .start = start, .count = 1 };
}

fn parseHunkHeader(line: []const u8) DiffError!Hunk {
    if (!std.mem.startsWith(u8, line, "@@ ")) return error.InvalidHunkHeader;
    const rest = line[3..];
    const close = std.mem.indexOf(u8, rest, " @@") orelse return error.InvalidHunkHeader;
    const header = rest[0..close];
    const sp = std.mem.indexOfScalar(u8, header, ' ') orelse return error.InvalidHunkHeader;
    if (std.mem.indexOfScalar(u8, header[sp + 1 ..], ' ') != null) return error.InvalidHunkHeader;
    const old_r = try parseRange(header[0..sp], '-');
    const new_r = try parseRange(header[sp + 1 ..], '+');
    return .{
        .old_start = old_r.start,
        .old_count = old_r.count,
        .new_start = new_r.start,
        .new_count = new_r.count,
        .body_start = 0,
        .body_len = 0,
    };
}

fn checkForbiddenHeaderLine(line: []const u8) DiffError!void {
    if (std.mem.eql(u8, line, "GIT binary patch") or std.mem.startsWith(u8, line, "Binary files "))
        return error.BinaryPatchForbidden;
    if (std.mem.indexOf(u8, line, "120000") != null) return error.SymlinkForbidden;
    if (std.mem.startsWith(u8, line, "deleted file mode") or
        std.mem.startsWith(u8, line, "rename from ") or
        std.mem.startsWith(u8, line, "rename to ") or
        std.mem.startsWith(u8, line, "copy from ") or
        std.mem.startsWith(u8, line, "copy to "))
        return error.InvalidHeader;
}

/// Strictly parses and validates a canonical single-file unified diff without applying it.
pub fn parseUnifiedDiff(a: Allocator, diff: []const u8) DiffError!ParsedDiff {
    try checkDiffBytes(diff);
    const lines = try splitLines(a, diff);
    errdefer a.free(lines);
    var idx: usize = 0;
    var git_path: ?[]const u8 = null;

    while (idx < lines.len) : (idx += 1) {
        const line = lines[idx];
        try checkForbiddenHeaderLine(line);
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (git_path != null) return error.InvalidHeader;
            const pair = line["diff --git ".len..];
            const sp = std.mem.indexOfScalar(u8, pair, ' ') orelse return error.InvalidHeader;
            const left = pair[0..sp];
            const right = pair[sp + 1 ..];
            if (!std.mem.startsWith(u8, left, "a/") or !std.mem.startsWith(u8, right, "b/")) return error.InvalidHeader;
            const p_a = left[2..];
            const p_b = right[2..];
            if (!validRelPath(p_a) or !validRelPath(p_b)) return error.InvalidPath;
            if (!std.mem.eql(u8, p_a, p_b)) return error.PathMismatch;
            git_path = p_a;
            continue;
        }
        if (std.mem.startsWith(u8, line, "index ")) {
            const rest = line["index ".len..];
            if (std.mem.indexOfScalar(u8, rest, ' ')) |sp| {
                const mode = rest[sp + 1 ..];
                if (std.mem.eql(u8, mode, "120000")) return error.SymlinkForbidden;
                if (!std.mem.eql(u8, mode, "100644")) return error.InvalidHeader;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "old mode ") or std.mem.startsWith(u8, line, "new mode ") or
            std.mem.startsWith(u8, line, "new file mode "))
        {
            const mode = line[std.mem.lastIndexOfScalar(u8, line, ' ').? + 1 ..];
            if (std.mem.eql(u8, mode, "120000")) return error.SymlinkForbidden;
            if (!std.mem.eql(u8, mode, "100644")) return error.InvalidHeader;
            continue;
        }
        if (std.mem.startsWith(u8, line, "--- ")) break;
        return error.InvalidHeader;
    }

    if (idx + 1 >= lines.len) return error.InvalidHeader;
    const old_hdr = lines[idx];
    const new_hdr = lines[idx + 1];
    if (!std.mem.startsWith(u8, old_hdr, "--- a/") or !std.mem.startsWith(u8, new_hdr, "+++ b/")) return error.InvalidHeader;
    const old_path = old_hdr["--- a/".len..];
    const new_path = new_hdr["+++ b/".len..];
    if (!validRelPath(old_path) or !validRelPath(new_path)) return error.InvalidPath;
    if (!std.mem.eql(u8, old_path, new_path)) return error.PathMismatch;
    if (git_path) |gp| if (!std.mem.eql(u8, gp, old_path)) return error.PathMismatch;
    idx += 2;

    var hunks: std.ArrayList(Hunk) = .empty;
    errdefer hunks.deinit(a);
    var prev_old_end: usize = 0;
    var running_delta: i64 = 0;

    while (idx < lines.len) {
        const hdr_line = lines[idx];
        try checkForbiddenHeaderLine(hdr_line);
        if (std.mem.startsWith(u8, hdr_line, "diff --git ") or std.mem.startsWith(u8, hdr_line, "--- "))
            return error.InvalidHeader;
        var h = try parseHunkHeader(hdr_line);
        if (hunks.items.len >= max_hunks) return error.TooManyHunks;
        const old_start0 = h.oldStart0();
        if (hunks.items.len > 0 and old_start0 < prev_old_end) return error.UnsortedOrOverlappingHunks;
        const expected_new0: i64 = @as(i64, @intCast(old_start0)) + running_delta;
        const actual_new0: i64 = if (h.new_count == 0) @intCast(h.new_start) else @intCast(h.new_start - 1);
        if (expected_new0 != actual_new0) return error.InvalidHunkHeader;

        idx += 1;
        h.body_start = idx;
        var seen_old: usize = 0;
        var seen_new: usize = 0;
        while (idx < lines.len and (seen_old < h.old_count or seen_new < h.new_count)) : (idx += 1) {
            const bl = lines[idx];
            if (bl.len == 0) return error.HunkLineCountMismatch;
            switch (bl[0]) {
                ' ' => {
                    seen_old += 1;
                    seen_new += 1;
                },
                '-' => seen_old += 1,
                '+' => seen_new += 1,
                else => return error.TrailingGarbage,
            }
            if (seen_old > h.old_count or seen_new > h.new_count) return error.HunkLineCountMismatch;
        }
        if (seen_old != h.old_count or seen_new != h.new_count) return error.HunkLineCountMismatch;
        h.body_len = idx - h.body_start;
        prev_old_end = std.math.add(usize, old_start0, h.old_count) catch return error.HunkOverflow;
        running_delta += @as(i64, @intCast(h.new_count)) - @as(i64, @intCast(h.old_count));
        try hunks.append(a, h);
    }

    if (hunks.items.len == 0) return error.InvalidHeader;
    return .{ .rel_path = old_path, .lines = lines, .hunks = try hunks.toOwnedSlice(a) };
}

pub const OwnedHunk = struct {
    old_start0: usize,
    old_count: usize,
    body_lines: []const []const u8,
};

fn appendLine(a: Allocator, out: *std.ArrayList(u8), line: []const u8) DiffError!void {
    if (out.items.len + line.len + 1 > max_materialized_bytes) return error.MaterializedTooLarge;
    try out.appendSlice(a, line);
    try out.append(a, '\n');
}

/// Deterministically applies sorted, non-overlapping hunks against `ancestor_src`.
pub fn applySortedHunks(a: Allocator, ancestor_src: []const u8, hunks: []const OwnedHunk) DiffError![]u8 {
    const base_lines = try splitLines(a, ancestor_src);
    defer a.free(base_lines);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var cursor: usize = 0;

    for (hunks) |h| {
        if (h.old_start0 < cursor) return error.UnsortedOrOverlappingHunks;
        const end = std.math.add(usize, h.old_start0, h.old_count) catch return error.HunkOverflow;
        if (end > base_lines.len) return error.ContextMismatch;
        while (cursor < h.old_start0) : (cursor += 1) {
            try appendLine(a, &out, base_lines[cursor]);
        }
        for (h.body_lines) |bl| {
            if (bl.len == 0) return error.HunkLineCountMismatch;
            const content = bl[1..];
            switch (bl[0]) {
                ' ' => {
                    if (cursor >= base_lines.len or !std.mem.eql(u8, base_lines[cursor], content))
                        return error.ContextMismatch;
                    try appendLine(a, &out, content);
                    cursor += 1;
                },
                '-' => {
                    if (cursor >= base_lines.len or !std.mem.eql(u8, base_lines[cursor], content))
                        return error.ContextMismatch;
                    cursor += 1;
                },
                '+' => try appendLine(a, &out, content),
                else => return error.TrailingGarbage,
            }
        }
        if (cursor != end) return error.HunkLineCountMismatch;
    }

    while (cursor < base_lines.len) : (cursor += 1) {
        try appendLine(a, &out, base_lines[cursor]);
    }
    if (out.items.len == 0) return error.EmptyMaterialized;
    return out.toOwnedSlice(a);
}

/// Strictly parses, validates, and deterministically applies a canonical unified diff in memory.
pub fn applyUnifiedDiff(a: Allocator, ancestor_src: []const u8, diff: []const u8) DiffError![]u8 {
    var parsed = try parseUnifiedDiff(a, diff);
    defer parsed.deinit(a);
    const owned = try a.alloc(OwnedHunk, parsed.hunks.len);
    defer a.free(owned);
    for (parsed.hunks, owned) |h, *oh| {
        oh.* = .{
            .old_start0 = h.oldStart0(),
            .old_count = h.old_count,
            .body_lines = parsed.lines[h.body_start..][0..h.body_len],
        };
    }
    return applySortedHunks(a, ancestor_src, owned);
}

fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn validLowerHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    return true;
}

/// Applies diff to `ancestor_src`, verifies `SHA-256(materialized) == code_sha256`, and runs `screenKernelSource`.
pub fn materializeAndVerify(a: Allocator, ancestor_src: []const u8, sub: AlleleSubmission) DiffError![]u8 {
    if (!validAncestorId(sub.ancestor_id)) return error.InvalidAncestorId;
    if (!validLowerHex64(sub.code_sha256)) return error.InvalidCodeSha;
    const materialized = try applyUnifiedDiff(a, ancestor_src, sub.git_diff);
    errdefer a.free(materialized);
    const got = sha256Hex(materialized);
    if (!std.crypto.timing_safe.eql([64]u8, got, sub.code_sha256[0..64].*)) return error.CodeHashMismatch;
    try screen.screenKernelSource(materialized, sub.entry);
    return materialized;
}
