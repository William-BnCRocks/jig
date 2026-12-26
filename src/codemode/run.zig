//! What one script may do, and what it did.

const std = @import("std");
const turret = @import("turret");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Call = turret.registry.Call;
const Limits = turret.engine.Limits;
const edit = @import("../edit/root.zig");

pub const Options = struct {
    /// Whether `jig.edit` may write, and `jig.check` may run any build step.
    allow_mutate: bool = false,
    limits: Limits = .{},
    max_limits: Limits = .{ .gas = 100_000_000, .memory = 16 << 20 },
    /// Most tool calls of one script.
    max_calls: u32 = 1000,
    /// Time for one script, unless it asks for less or more.
    default_ms: u32 = 300_000,
    max_ms: u32 = 1_800_000,
    /// Longest result, and longest log.
    max_result: usize = 64 * 1024,
};

/// The repo that scripts work on, and the rights they have.
pub const Host = struct {
    gpa: Allocator,
    io: Io,
    /// The root of the repo, open for iteration.
    root: Io.Dir,
    /// For the compiler. Null inherits it.
    environ: ?*const std.process.Environ.Map = null,
    /// The compiler. Null looks for it like `jig wrap` does.
    zig: ?[]const u8 = null,
    options: Options = .{},
};

/// One script, from its start or from where it was resumed to where it ended or
/// paused. The record of what it changed is kept outside of the script, so that
/// no error in there, and no limit on its output, can lose it.
pub const Run = struct {
    host: *const Host,
    arena: Allocator,
    deadline: Io.Clock.Timestamp,
    calls: u32 = 0,
    /// Edits that were written.
    edits: u32 = 0,
    diff_lines: u32 = 0,
    /// Edits that were asked for without the right to write.
    denied: u32 = 0,
    /// Edits with problems. They changed nothing, except for files in `files`.
    rejected: u32 = 0,
    /// The files that changed, with the SHA-256 of their latest text.
    files: std.array_hash_map.String([]const u8) = .empty,
    /// What the script wants to show while it is paused, as JSON.
    shown: ?[]const u8 = null,

    pub fn start(host: *const Host, arena: Allocator, ms: ?u32) Run {
        const budget = @min(ms orelse host.options.default_ms, host.options.max_ms);
        return .{ .host = host, .arena = arena, .deadline = .fromNow(host.io, .{ .raw = .fromMilliseconds(budget), .clock = .awake }) };
    }

    pub fn assertInvariants(self: *const Run) void {
        std.debug.assert(self.calls <= self.host.options.max_calls);
        std.debug.assert(self.files.count() == 0 or self.edits + self.rejected > 0);
    }

    /// Counts a call, and refuses it when the script has used up its share.
    pub fn begin(self: *Run, call: *Call) !void {
        defer self.assertInvariants();
        if (self.calls >= self.host.options.max_calls) return call.fail("one script may make {d} calls; do the rest in another one", .{self.host.options.max_calls});
        try self.checkTime(call);
        self.calls += 1;
    }

    pub fn checkTime(self: *const Run, call: *Call) !void {
        const now: Io.Clock.Timestamp = .now(self.host.io, .awake);
        if (now.compare(.gte, self.deadline)) return call.fail("the time of this script is over; do less in one script, or pass a larger `ms`", .{});
    }

    /// Writes an edit. Everything that the record needs is allocated before, so an
    /// edit that is on disk is always in the record.
    pub fn commit(self: *Run, call: *Call, prepared: *edit.Prepared) !void {
        defer self.assertInvariants();
        const files = try self.arena.alloc(edit.FileReceipt, prepared.receipt.files.len);
        for (files, prepared.receipt.files) |*to, from| {
            to.* = from;
            to.path = try self.arena.dupe(u8, from.path);
            to.sha256 = try self.arena.dupe(u8, from.sha256);
        }
        try self.files.ensureUnusedCapacity(self.arena, files.len);
        try prepared.commitTo(call.arena, self.host.io, self.host.root);
        // After a failure this is a part of the files, in the same order.
        var at: usize = 0;
        for (prepared.receipt.files) |changed| {
            while (!std.mem.eql(u8, files[at].path, changed.path)) at += 1;
            if (prepared.receipt.applied) self.files.putAssumeCapacity(files[at].path, files[at].sha256);
        }
        if (!prepared.receipt.ok) {
            self.rejected += 1;
        } else if (prepared.receipt.applied) {
            self.edits += 1;
            self.diff_lines += prepared.receipt.diff_lines;
        }
    }
};
