const std = @import("std");
const F = @import("http_fixture");
const Io = std.Io;
const t = std.testing;
const get = "GET /hello HTTP/1.1\r\nHost: localhost\r\n\r\n";

const Handler = struct {
    entered: Io.Event = .unset,
    release: Io.Event = .unset,
    mode: enum { echo, fail, hold, large, gated, ignored_failure } = .echo,
    fn handle(context: *anyopaque, input: F.Input) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.entered.set(input.io);
        switch (self.mode) {
            .fail => return error.DeliberateHandlerFailure,
            .hold => try self.release.wait(input.io),
            .gated => if (std.mem.eql(u8, input.request.target, "/slow")) try self.release.wait(input.io),
            .ignored_failure => {
                input.response.send(.{ .body = "too large" }) catch {};
                return;
            },
            .large => {
                const body = try input.allocator.alloc(u8, 16 * 1024 * 1024);
                @memset(body, 'x');
                return input.response.send(.{ .body = body });
            },
            .echo => {},
        }
        try input.response.send(.{ .body = if (input.request.body.len > 0) input.request.body else input.request.target });
    }
};
fn options(handler: *Handler) F.Options {
    return .{
        .address = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } },
        .handler = .{ .context = handler, .handle = Handler.handle },
        .limits = .{ .max_connections = 4, .max_header_bytes = 1024, .max_request_body_bytes = 1024, .max_response_bytes = 1024 },
        .deadlines = .{ .handshake_ms = 1000, .request_head_ms = 1000, .request_total_ms = 2000, .write_ms = 1000 },
        .connection_policy = .close_after_response,
    };
}
fn waitState(server: *F.Server, field: enum { active, finished, failed }, wanted: u64) !void {
    for (0..2000) |_| {
        const state = server.snapshot();
        const value: u64 = switch (field) {
            .active => state.active,
            .finished => state.completed + state.abandoned + state.failures + state.canceled,
            .failed => state.failures,
        };
        if (value >= wanted) return;
        try t.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.StateWaitTimeout;
}
fn send(stream: Io.net.Stream, wire: []const u8) !void {
    var buffer: [128]u8 = undefined;
    var writer = stream.writer(t.io, &buffer);
    try writer.interface.writeAll(wire);
    try writer.interface.flush();
}
const Probe = struct {
    address: Io.net.IpAddress,
    wire: []const u8,
    output: ?[]u8 = null,
    fn run(self: *@This()) anyerror!void {
        const stream = try self.address.connect(t.io, .{ .mode = .stream });
        defer stream.close(t.io);
        try send(stream, self.wire);
        var buffer: [1024]u8 = undefined;
        var reader = stream.reader(t.io, &buffer);
        self.output = try reader.interface.allocRemaining(t.allocator, .limited(32 * 1024 * 1024));
    }
};
fn request(address: Io.net.IpAddress, wire: []const u8) ![]u8 {
    var probe: Probe = .{ .address = address, .wire = wire };
    errdefer if (probe.output) |out| t.allocator.free(out);
    const Result = union(enum) { operation: anyerror!void, timer: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: Io.Select(Result) = .init(t.io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.operation, Probe.run, .{&probe});
    try select.concurrent(.timer, Io.sleep, .{ t.io, .fromSeconds(4), .awake });
    switch (try select.await()) {
        .operation => |result| try result,
        .timer => return error.ProbeTimeout,
    }
    return probe.output.?;
}
fn rejected(server: *F.Server, wire: []const u8, expected: anyerror) !void {
    if (request(server.address(), wire)) |response| {
        defer t.allocator.free(response);
        try t.expectEqualStrings("", response);
    } else |err| if (err != error.ReadFailed) return err;
    try waitState(server, .failed, 1);
    try t.expectEqual(expected, server.snapshot().first_error.?);
}

test "P1-HTTP-01 loopback ownership explicit collision and native mode" {
    try t.expectEqual(@import("builtin").mode, F.compiled_mode);
    var handler: Handler = .{};
    var opts = options(&handler);
    opts.address.ip4.bytes = .{ 0, 0, 0, 0 };
    try t.expectError(error.NonLoopbackAddress, F.Server.init(t.allocator, t.io, opts));
    opts = options(&handler);
    var server = try F.Server.init(t.allocator, t.io, opts);
    defer server.deinit();
    try t.expect(server.address().getPort() != 0);
    opts.address = server.address();
    try t.expectError(error.AddressInUse, F.Server.init(t.allocator, t.io, opts));
    try server.start();
    const response = try request(server.address(), get);
    defer t.allocator.free(response);
    try t.expect(std.mem.endsWith(u8, response, "/hello"));
    try t.expect(std.mem.find(u8, response, "connection: close") != null);
}

test "P1-HTTP-02 idle peer does not block another request and snapshots own bytes" {
    var handler: Handler = .{};
    var opts = options(&handler);
    opts.observations = .{ .bounded = .{ .max_count = 3, .max_bytes = 100 } };
    var server = try F.Server.init(t.allocator, t.io, opts);
    defer server.deinit();
    try server.start();
    const idle = try server.address().connect(t.io, .{ .mode = .stream });
    defer idle.close(t.io);
    try send(idle, "GET /slow HTTP/1.1\r\n");
    try waitState(&server, .active, 1);
    const response = try request(server.address(), "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\na\x00bc");
    defer t.allocator.free(response);
    try t.expect(std.mem.endsWith(u8, response, "a\x00bc"));
    const other = try request(server.address(), get);
    defer t.allocator.free(other);
    server.stopAndJoin();
    try t.expectEqual(@as(usize, 0), server.snapshot().active);
    try t.expectEqual(@as(u64, 2), server.snapshot().completed);
    const records = server.observations();
    try t.expectEqual(@as(usize, 2), records.len);
    try t.expectEqualStrings("a\x00bc", records[0].body);
    try t.expectEqualStrings("/echo", records[0].target);
    try t.expect(records[0].connection_id != records[1].connection_id);
}

test "P1-HTTP-03 connection overflow closes excess peer and remains visible" {
    var handler: Handler = .{};
    var opts = options(&handler);
    opts.limits.max_connections = 1;
    var server = try F.Server.init(t.allocator, t.io, opts);
    defer server.deinit();
    try server.start();
    const idle = try server.address().connect(t.io, .{ .mode = .stream });
    defer idle.close(t.io);
    try waitState(&server, .active, 1);
    try rejected(&server, get, error.ConnectionLimitExceeded);
    try t.expectEqual(@as(usize, 1), server.snapshot().active);
}

test "P1-HTTP-03 headers bodies responses and observations reject overflow" {
    for (0..6) |case| {
        var handler: Handler = .{};
        var opts = options(&handler);
        var wire: []const u8 = get;
        const expected: anyerror = switch (case) {
            0 => blk: {
                opts.limits.max_header_bytes = 16;
                break :blk error.HttpHeadersOversize;
            },
            1 => blk: {
                opts.limits.max_request_body_bytes = 1;
                wire = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nxx";
                break :blk error.RequestBodyTooLarge;
            },
            2 => blk: {
                opts.limits.max_response_bytes = 1;
                break :blk error.ResponseTooLarge;
            },
            3 => blk: {
                opts.observations = .{ .bounded = .{ .max_count = 2, .max_bytes = 1 } };
                break :blk error.ObservationLimitExceeded;
            },
            4 => blk: {
                opts.observations = .{ .bounded = .{ .max_count = 1, .max_bytes = 100 } };
                break :blk error.ObservationLimitExceeded;
            },
            else => blk: {
                opts.limits.max_request_body_bytes = 1;
                wire = "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nxx\r\n0\r\n\r\n";
                break :blk error.RequestBodyTooLarge;
            },
        };
        var server = try F.Server.init(t.allocator, t.io, opts);
        defer server.deinit();
        try server.start();
        if (case == 4) t.allocator.free(try request(server.address(), get));
        try rejected(&server, wire, expected);
    }
}

test "P1-HTTP-04 idle accept partial head handler and blocked response join on stop" {
    for (0..4) |case| {
        var handler: Handler = .{ .mode = if (case == 2) .hold else if (case == 3) .large else .echo };
        var opts = options(&handler);
        opts.limits.max_response_bytes = 20 * 1024 * 1024;
        var server = try F.Server.init(t.allocator, t.io, opts);
        defer server.deinit();
        try server.start();
        const peer = if (case != 0) try server.address().connect(t.io, .{ .mode = .stream }) else null;
        defer if (peer) |stream| stream.close(t.io);
        if (peer) |stream| {
            try send(stream, if (case == 1) "GET / HTTP/1.1\r\n" else get);
            try waitState(&server, .active, 1);
            if (case >= 2) try handler.entered.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
            if (case == 3) try t.io.sleep(.fromMilliseconds(30), .awake);
        }
        server.stopAndJoin();
        server.stopAndJoin();
        try t.expectEqual(@as(usize, 0), server.snapshot().active);
        try t.expectEqual(@as(u64, 0), server.snapshot().completed);
        try t.expectEqual(@as(u64, 0), server.snapshot().failures);
    }
}

test "P1-HTTP-04 head total and write deadlines are finite and visible" {
    for (0..3) |case| {
        var handler: Handler = .{ .mode = if (case == 1) .hold else if (case == 2) .large else .echo };
        var opts = options(&handler);
        opts.limits.max_response_bytes = 20 * 1024 * 1024;
        if (case == 0) opts.deadlines.request_head_ms = 30;
        if (case == 1) opts.deadlines.request_total_ms = 30;
        if (case == 2) opts.deadlines.write_ms = 30;
        var server = try F.Server.init(t.allocator, t.io, opts);
        defer server.deinit();
        try server.start();
        const peer = try server.address().connect(t.io, .{ .mode = .stream });
        defer peer.close(t.io);
        try send(peer, if (case == 0) "GET / HTTP/1.1\r\n" else get);
        try waitState(&server, .failed, 1);
        try t.expectEqual(error.DeadlineExceeded, server.snapshot().first_error.?);
        server.stopAndJoin();
        try t.expectEqual(@as(usize, 0), server.snapshot().active);
    }
}

test "P1-HTTP-05 repeated start stop releases resources" {
    var address = options(undefined).address;
    for (0..8) |_| {
        var handler: Handler = .{};
        var opts = options(&handler);
        opts.address = address;
        var server = try F.Server.init(t.allocator, t.io, opts);
        address = server.address();
        try server.start();
        t.allocator.free(try request(server.address(), get));
        server.stopAndJoin();
        try t.expectEqual(@as(u64, 0), server.snapshot().failures);
        try t.expectError(error.ServerStopped, server.start());
        server.deinit();
        server.deinit();
    }
}

test "P1-HTTP-06 handler failure survives teardown and independent fixture recovers" {
    var handler: Handler = .{ .mode = .fail };
    var server = try F.Server.init(t.allocator, t.io, options(&handler));
    defer server.deinit();
    try server.start();
    try rejected(&server, get, error.DeliberateHandlerFailure);
    server.stopAndJoin();
    try t.expectEqual(error.DeliberateHandlerFailure, server.snapshot().first_error.?);
    handler.mode = .echo;
    var recovered = try F.Server.init(t.allocator, t.io, options(&handler));
    defer recovered.deinit();
    try recovered.start();
    t.allocator.free(try request(recovered.address(), get));
    recovered.stopAndJoin();
    try t.expectEqual(@as(u64, 0), recovered.snapshot().failures);
}

test "P1-HTTP-07 abandoned connections are normal partial and malformed heads fail" {
    for ([_][]const u8{ "", "GET / HTTP/1.1\r\nHost:", "not HTTP\r\n\r\n" }, 0..) |wire, index| {
        var handler: Handler = .{};
        var server = try F.Server.init(t.allocator, t.io, options(&handler));
        defer server.deinit();
        try server.start();
        {
            const peer = try server.address().connect(t.io, .{ .mode = .stream });
            defer peer.close(t.io);
            try send(peer, wire);
        }
        try waitState(&server, .finished, 1);
        server.stopAndJoin();
        const state = server.snapshot();
        if (index == 0) {
            try t.expectEqual(@as(u64, 1), state.abandoned);
            try t.expectEqual(@as(u64, 0), state.failures);
        } else try t.expectEqual(if (index == 1) error.HttpRequestTruncated else error.HttpHeadersInvalid, state.first_error.?);
    }
}

fn allocationCase(a: std.mem.Allocator) !void {
    var handler: Handler = .{};
    var opts = options(&handler);
    opts.observations = .{ .bounded = .{ .max_count = 2, .max_bytes = 128 } };
    var server = try F.Server.init(a, t.io, opts);
    defer server.deinit();
    try server.start();
    if (request(server.address(), "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\nbody")) |response| {
        t.allocator.free(response);
    } else |err| if (err != error.ReadFailed) return err;
    try waitState(&server, .finished, 1);
    server.stopAndJoin();
    if (server.snapshot().first_error) |err| return err;
}
test "P1-HTTP-05 every allocation failure releases request transport and observations" {
    try t.checkAllAllocationFailures(t.allocator, allocationCase, .{});
}
test "P1-HTTP-05 task-start failures close accepted sockets and join listener" {
    for (0..2) |limit| {
        var threaded: Io.Threaded = .init(t.allocator, .{ .concurrent_limit = .limited(limit) });
        defer threaded.deinit();
        const io = threaded.io();
        var handler: Handler = .{};
        var server = try F.Server.init(t.allocator, io, options(&handler));
        defer server.deinit();
        if (limit == 0) {
            try t.expectError(error.ConcurrencyUnavailable, server.start());
        } else {
            try server.start();
            try rejected(&server, get, error.ConcurrencyUnavailable);
            server.stopAndJoin();
            try t.expectEqual(@as(usize, 0), server.snapshot().active);
        }
    }
}

const FaultFactory = struct {
    mode: enum { open, handshake, wait, read, write, flush },
    opened: std.atomic.Value(usize) = .init(0),
    destroyed: std.atomic.Value(usize) = .init(0),
    entered: Io.Event = .unset,
    const Adapter = struct {
        factory: *FaultFactory,
        plain: F.transport.Transport,
        bad_reader: Io.Reader = .failing,
        bad_writer: Io.Writer = .failing,
        fn handshake(context: *anyopaque, io: Io, _: Io.Timeout) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.factory.entered.set(io);
            switch (self.factory.mode) {
                .handshake => return error.SyntheticHandshakeFailed,
                .wait => try io.sleep(.fromSeconds(10), .awake),
                else => {},
            }
        }
        fn deinit(context: *anyopaque, a: std.mem.Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.factory.destroyed.fetchAdd(1, .monotonic);
            self.plain.deinit(self.plain.context, a);
            a.destroy(self);
        }
        fn flush(_: *Io.Writer) Io.Writer.Error!void {
            return error.WriteFailed;
        }
    };
    fn open(context: ?*anyopaque, input: F.transport.Open) anyerror!F.transport.Transport {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        const adapter = try input.allocator.create(Adapter);
        errdefer input.allocator.destroy(adapter);
        if (self.mode == .open) return error.SyntheticOpenFailed;
        adapter.* = .{ .factory = self, .plain = try F.transport.plain(null, input) };
        _ = self.opened.fetchAdd(1, .monotonic);
        if (self.mode == .read) adapter.bad_reader.buffer = input.read_buffer;
        if (self.mode == .flush) adapter.bad_writer = .{ .vtable = &.{ .drain = Io.Writer.failingDrain, .flush = Adapter.flush }, .buffer = input.write_buffer };
        return .{
            .context = adapter,
            .reader = if (self.mode == .read) &adapter.bad_reader else adapter.plain.reader,
            .writer = if (self.mode == .write or self.mode == .flush) &adapter.bad_writer else adapter.plain.writer,
            .handshake = Adapter.handshake,
            .deinit = Adapter.deinit,
        };
    }
};
test "transport initialization handshake read write flush and timeout release adapter once" {
    for (std.enums.values(@FieldType(FaultFactory, "mode"))) |mode| {
        var fault: FaultFactory = .{ .mode = mode };
        var handler: Handler = .{};
        var opts = options(&handler);
        opts.transport_factory = .{ .context = &fault, .open = FaultFactory.open };
        opts.deadlines.handshake_ms = 30;
        var server = try F.Server.init(t.allocator, t.io, opts);
        defer server.deinit();
        try server.start();
        try rejected(&server, get, switch (mode) {
            .open => error.SyntheticOpenFailed,
            .handshake => error.SyntheticHandshakeFailed,
            .wait => error.DeadlineExceeded,
            .read => error.ReadFailed,
            .write, .flush => error.WriteFailed,
        });
        server.stopAndJoin();
        try t.expectEqual(fault.opened.load(.monotonic), fault.destroyed.load(.monotonic));
        try t.expectEqual(@as(usize, if (mode == .open) 0 else 1), fault.opened.load(.monotonic));
    }
}
test "cancellation interrupts handshake and releases adapter before socket" {
    var fault: FaultFactory = .{ .mode = .wait };
    var handler: Handler = .{};
    var opts = options(&handler);
    opts.transport_factory = .{ .context = &fault, .open = FaultFactory.open };
    var server = try F.Server.init(t.allocator, t.io, opts);
    defer server.deinit();
    try server.start();
    const peer = try server.address().connect(t.io, .{ .mode = .stream });
    defer peer.close(t.io);
    try fault.entered.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    server.stopAndJoin();
    try t.expectEqual(@as(usize, 1), fault.destroyed.load(.monotonic));
    try t.expectEqual(@as(usize, 0), server.snapshot().active);
    try t.expectEqual(@as(u64, 0), server.snapshot().failures);
}

test "P1-HTTP-02 overlapping handlers return their own bytes before slow release" {
    var handler: Handler = .{ .mode = .gated };
    var server = try F.Server.init(t.allocator, t.io, options(&handler));
    defer server.deinit();
    try server.start();
    var slow: Probe = .{ .address = server.address(), .wire = "GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n" };
    defer if (slow.output) |output| t.allocator.free(output);
    var future = try t.io.concurrent(Probe.run, .{&slow});
    defer _ = future.cancel(t.io) catch {};
    try handler.entered.waitTimeout(t.io, .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } });
    const fast = try request(server.address(), get);
    defer t.allocator.free(fast);
    try t.expect(std.mem.endsWith(u8, fast, "/hello"));
    handler.release.set(t.io);
    try future.await(t.io);
    try t.expect(std.mem.endsWith(u8, slow.output.?, "/slow"));
    server.stopAndJoin();
    try t.expectEqual(@as(u64, 2), server.snapshot().completed);
    try t.expectEqual(@as(u64, 0), server.snapshot().failures);
}
test "exact body response observation and header bounds accept without clipping" {
    var handler: Handler = .{};
    var opts = options(&handler);
    const wire = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\n\r\nbody";
    opts.limits.max_header_bytes = wire.len - 4;
    opts.limits.max_request_body_bytes = 4;
    opts.limits.max_response_bytes = 4;
    opts.observations = .{ .bounded = .{ .max_count = 1, .max_bytes = 5 } };
    var server = try F.Server.init(t.allocator, t.io, opts);
    defer server.deinit();
    try server.start();
    const response = try request(server.address(), wire);
    defer t.allocator.free(response);
    try t.expect(std.mem.endsWith(u8, response, "body"));
    server.stopAndJoin();
    try t.expectEqualStrings("body", server.observations()[0].body);
    try t.expectEqual(@as(u64, 0), server.snapshot().failures);
}
test "response errors cannot be hidden by the handler" {
    var handler: Handler = .{ .mode = .ignored_failure };
    var opts = options(&handler);
    opts.limits.max_response_bytes = 1;
    var server = try F.Server.init(t.allocator, t.io, opts);
    defer server.deinit();
    try server.start();
    try rejected(&server, get, error.ResponseTooLarge);
    server.stopAndJoin();
    try t.expectEqual(@as(u64, 0), server.snapshot().completed);
}
