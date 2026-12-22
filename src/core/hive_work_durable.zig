//! Single-writer local pilot adapter: atomic checkpoint before acknowledgement.
//! Reuse existing bounded private journal file I/O. No network, no background
//! process, no public enrollment, no authentication or power-loss guarantee.
//! At scale use transactional/append-only storage rather than rewriting an
//! entire checkpoint on every claim. Caller must own an exclusive private dir.
const std = @import("std");
const protocol = @import("hive_work_protocol.zig");
const jr = @import("hive_journal.zig");
pub fn Local(comptime capacity: usize) type {
    if (capacity > 1024) @compileError("local pilot queue too large");
    return struct {
        const Self = @This();
        state: protocol.Book(capacity) = .{},
        a: std.mem.Allocator,
        io: std.Io,
        path: []const u8,
        // Must be used by a single coordinator in a private directory.
        pub fn open(a: std.mem.Allocator, io: std.Io, path: []const u8, p: protocol.Policy, min_tick: u64) !Self {
            const bytes = try jr.readPrivateCheckpoint(a, io, path);
            defer a.free(bytes);
            return .{ .state = try protocol.restore(capacity, bytes, p, min_tick), .a = a, .io = io, .path = path };
        }
        fn commit(self: *Self, next: *const protocol.Book(capacity)) !void {
            const bytes = try protocol.checkpoint(capacity, next, self.a);
            defer self.a.free(bytes);
            try jr.writePrivateCheckpoint(self.io, self.path, bytes);
            self.state = next.*;
        }
        pub fn add(self: *Self, work: protocol.Work, p: protocol.Policy) !protocol.Digest {
            var next = self.state;
            const key = try next.add(work, p);
            if (next.len != self.state.len) try self.commit(&next);
            return key;
        }
        pub fn claim(self: *Self, p: protocol.Policy, permit: protocol.LocalPermit, now: u64, ttl: u64) !?protocol.Lease {
            var next = self.state;
            const lease = try next.claim(p, permit, now, ttl);
            if (lease != null) {
                try self.commit(&next);
            } else {
                self.state.last_tick = next.last_tick;
            }
            return lease;
        }
        pub fn submit(self: *Self, lease: protocol.Lease, result: protocol.Result, now: u64) !protocol.Submission {
            var next = self.state;
            const status = try next.submit(lease, result, now);
            if (status == .recorded_unverified) {
                try self.commit(&next);
            } else {
                self.state.last_tick = next.last_tick;
            }
            return status;
        }
    };
}
