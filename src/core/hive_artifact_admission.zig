//! Narrow, transport-free boundary for declarative work. The trusted local
//! catalog is populated independently of peers; no file or blob upload API.
const std = @import("std");
const protocol = @import("hive_work_protocol.zig");
const crypto = @import("hive_crypto.zig");
const Digest = protocol.Digest;
const zero: Digest = @splat(0);
const domain = "myelin.hive.signed-work.v1\x00";
pub const message_bytes = domain.len + protocol.work_wire_bytes;
pub const Profile = enum { synthetic_fixture, muse_glimmer_q4k_v3 };
pub const ModelIdentity = struct {
    digest: Digest,
    bytes: u64,
    profile: Profile,
    // Digest of an independently checked, local parser/compatibility report.
    // This is not a malware-safety proof; peers may never supply this catalog.
    validation: Digest,
};
pub const Catalog = struct {
    models: []const ModelIdentity = &.{},
    work: []const Digest = &.{},
    coordinator_pins: []const Digest = &.{},
};
fn same(a: Digest, b: Digest) bool {
    return std.crypto.timing_safe.eql(Digest, a, b);
}
pub fn modelMatches(expected: ModelIdentity, locally_checked: ModelIdentity) bool {
    return expected.bytes != 0 and !same(expected.digest, zero) and !same(expected.validation, zero) and
        expected.bytes == locally_checked.bytes and expected.profile == locally_checked.profile and
        same(expected.digest, locally_checked.digest) and same(expected.validation, locally_checked.validation);
}
pub fn signingBytes(w: protocol.Work) [message_bytes]u8 {
    return domain.* ++ protocol.encodeWork(w);
}
/// Verify type, exact length, local approved job, pinned coordinator, signature.
pub fn admit(catalog: Catalog, policy: protocol.Policy, payload: []const u8, public_key: []const u8, signature: []const u8) !protocol.Work {
    if (payload.len != protocol.work_wire_bytes) return error.InvalidDescriptorLength;
    const w = try protocol.decodeWork(payload, policy);
    // Require the complete preapproved descriptor, not just a remote class label.
    if (!crypto.pinned(w.digest(), catalog.work)) return error.UnapprovedWork;
    var known = false;
    for (catalog.models) |m| {
        if (modelMatches(m, m) and same(m.digest, w.model)) known = true;
    }
    if (!known) return error.UnknownModel;
    const id = try crypto.keyIdFromB64(public_key);
    if (!crypto.pinned(id, catalog.coordinator_pins)) return error.UntrustedCoordinator;
    try crypto.verify(public_key, &signingBytes(w), signature);
    return w;
}
/// Local admission is deliberately separate from remote identity checks.
pub fn permit(catalog: Catalog, local: ModelIdentity, p: protocol.LocalPermit) !protocol.LocalPermit {
    if (!same(local.digest, p.local_model)) return error.UnknownModel;
    for (catalog.models) |expected| if (modelMatches(expected, local)) return p;
    return error.UnknownModel;
}

/// Explicit boundary for future coordinator transport. Existing local Book
/// methods remain trusted in-process APIs, never network entry points.
pub fn addSigned(comptime capacity: usize, book: *protocol.Book(capacity), catalog: Catalog, policy: protocol.Policy, payload: []const u8, public_key: []const u8, signature: []const u8) !Digest {
    return book.add(try admit(catalog, policy, payload, public_key, signature), policy);
}
pub fn claimChecked(comptime capacity: usize, book: *protocol.Book(capacity), catalog: Catalog, local: ModelIdentity, policy: protocol.Policy, p: protocol.LocalPermit, now: u64, ttl: u64) !?protocol.Lease {
    return book.claimMatching(policy, try permit(catalog, local, p), now, ttl, catalog.work);
}
