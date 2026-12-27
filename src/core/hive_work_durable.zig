//! Single-writer local pilot adapter: atomic checkpoint before acknowledgement.
//! Uses private journal files. Transport, background workers, public enrollment,
//! authentication of peers and power-loss durability are outside this pilot.
//! At scale use transactional/append-only storage rather than rewriting an
//! entire checkpoint on every claim. Caller must own an exclusive private dir.
const std = @import("std");
const protocol = @import("hive_work_protocol.zig");
const jr = @import("hive_journal.zig");
const admission = @import("hive_artifact_admission.zig");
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
            return self.claimMatching(p, permit, now, ttl, null);
        }
        pub fn addSigned(self: *Self, catalog: admission.Catalog, p: protocol.Policy, payload: []const u8, pk: []const u8, signature: []const u8) !protocol.Digest {
            return self.add(try admission.admit(catalog, p, payload, pk, signature), p);
        }
        pub fn claimChecked(self: *Self, catalog: admission.Catalog, local: admission.ModelIdentity, p: protocol.Policy, permit: protocol.LocalPermit, now: u64, ttl: u64) !?protocol.Lease {
            return self.claimMatching(p, try admission.permit(catalog, local, permit), now, ttl, catalog.work);
        }
        fn claimMatching(self: *Self, p: protocol.Policy, permit: protocol.LocalPermit, now: u64, ttl: u64, allowed: ?[]const protocol.Digest) !?protocol.Lease {
            var next = self.state;
            const lease = next.claimMatching(p, permit, now, ttl, allowed) catch |err| {
                self.state.last_tick = next.last_tick;
                return err;
            };
            if (lease != null) {
                try self.commit(&next);
            } else {
                self.state.last_tick = next.last_tick;
            }
            return lease;
        }
        pub fn submit(self: *Self, lease: protocol.Lease, result: protocol.Result, now: u64) !protocol.Submission {
            var next = self.state;
            const status = next.submit(lease, result, now) catch |err| {
                self.state.last_tick = next.last_tick;
                return err;
            };
            if (status == .recorded_unverified) {
                try self.commit(&next);
            } else {
                self.state.last_tick = next.last_tick;
            }
            return status;
        }
    };
}
