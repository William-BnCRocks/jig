//! Proves the example contract in `placement.zon`.
//!
//! A recommended name or a banned std path that does not exist is a compile
//! error here. The rest is counted and printed: planted mistakes, lookalikes,
//! private names in public text, and drift of the generated text.

const std = @import("std");
const placement = @import("jig").placement;
const contract = placement.contract;
const prove = placement.prove;
const render = placement.render;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const config: contract.Config = @import("placement.zon");

/// Names of each rule that the compiler has resolved.
const compiled = prove.resolveNames(config, struct {
    pub const std = @import("std");
    pub const example_http = @import("example_http");
    pub const example_ui = @import("example_ui");
    pub const example_store = @import("example_store");
});

pub fn main(init: std.process.Init) !u8 {
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &stdout.interface;
    const is_proved = try proveAll(init.gpa, init.arena.allocator(), out);
    try out.print("prove-placement: {s}, {d} rules\n", .{ if (is_proved) "ok" else "FAILED", config.rules.len });
    try out.flush();
    return if (is_proved) 0 else 1;
}

fn proveAll(gpa: Allocator, arena: Allocator, out: *Io.Writer) !bool {
    // Validates too, and covers private names in public text.
    if (!try prove.proveConfig(gpa, &config, out)) return false;
    for (config.rules, compiled) |*rule, count| {
        try out.print("{s}: ", .{rule.id});
        try (try prove.proveRule(gpa, &config, rule, out)).write(out);
        try out.print(", {d}/{d} names compile\n", .{ count, rule.use.len });
    }
    // The detector has to work for its silence to mean anything.
    if (contract.findPrivateName(&config, "see example_store") == null or
        contract.findPrivateName(&config, "the Example Secret Project") == null)
    {
        try out.writeAll("public text: a planted private name was not found\n");
        return false;
    }
    try out.writeAll("public text: no private names\n");
    for (std.enums.values(render.Audience)) |audience| {
        if (!try proveDrift(arena, audience, out)) return false;
    }
    return true;
}

/// The block is current as written, and a change to any line of it is reported.
fn proveDrift(arena: Allocator, audience: render.Audience, out: *Io.Writer) !bool {
    var text: Io.Writer.Allocating = .init(arena);
    try render.writeBlock(&text.writer, &config, audience);
    const block = text.written();
    const state = try render.checkFile(&config, block, null);
    if (state != .current) {
        try out.print("{t} block: is {t} as written\n", .{ audience, state });
        return false;
    }
    var lines: usize = 0;
    var caught: usize = 0;
    for (block, 0..) |byte, at| {
        if (byte != '\n') continue;
        lines += 1;
        const edited = try std.mem.concat(arena, u8, &.{ block[0..at], "x", block[at..] });
        switch (try render.checkFile(&config, edited, null)) {
            .differs => |line| caught += @intFromBool(line == lines),
            else => {},
        }
    }
    try out.print("{t} block: {d}/{d} edited lines reported as drift\n", .{ audience, caught, lines });
    return lines > 0 and caught == lines;
}
