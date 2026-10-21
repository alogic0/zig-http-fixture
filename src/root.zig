//! Bounded concurrent loopback HTTP fixtures. Callbacks own application policy.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
pub const transport = @import("transport.zig");
pub const compiled_mode = @import("builtin").mode;

pub const Limits = struct {
    max_connections: usize,
    max_header_bytes: usize,
    max_request_body_bytes: usize,
    max_response_bytes: usize,
};
pub const Deadlines = struct {
    handshake_ms: u32,
    request_head_ms: u32,
    request_total_ms: u32,
    write_ms: u32,
};
pub const Observations = union(enum) {
    none,
    bounded: struct { max_count: usize, max_bytes: usize },
};
pub const Options = struct {
    address: Io.net.IpAddress,
    handler: Handler,
    limits: Limits,
    deadlines: Deadlines,
    connection_policy: enum { close_after_response },
    transport_factory: transport.Factory = .{},
    observations: Observations = .none,
};
pub const Request = struct {
    method: std.http.Method,
    target: []const u8,
    head_bytes: []const u8,
    body: []const u8,
    connection_id: u64,
    sequence: u64 = 1,
    pub fn headers(self: Request) std.http.HeaderIterator {
        return .init(self.head_bytes);
    }
};
pub const Input = struct {
    io: Io,
    allocator: A,
    request: *const Request,
    response: *ResponseWriter,
};
pub const Handler = struct {
    context: *anyopaque,
    handle: *const fn (*anyopaque, Input) anyerror!void,
};
pub const Response = struct {
    body: []const u8,
    status: std.http.Status = .ok,
    headers: []const std.http.Header = &.{},
};
pub const ResponseWriter = struct {
    io: Io,
    native: *std.http.Server.Request,
    limit: usize,
    write_ms: u32,
    sent: bool = false,
    attempted: bool = false,
    failure: ?anyerror = null,
    pub fn send(self: *ResponseWriter, response: Response) !void {
        self.sendChecked(response) catch |err| {
            if (self.failure == null) self.failure = err;
            return err;
        };
    }
    fn sendChecked(self: *ResponseWriter, response: Response) !void {
        if (self.attempted) return error.ResponseAlreadySent;
        if (@backingInt(response.status) < 200) return error.UnsupportedResponseStatus;
        var size = response.body.len;
        for (response.headers) |header| {
            if (header.name.len == 0) return error.InvalidResponseHeader;
            for (header.name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", c) == null) return error.InvalidResponseHeader;
            for (header.value) |c| if (c == '\r' or c == '\n' or c == 0) return error.InvalidResponseHeader;
            for ([_][]const u8{ "content-length", "transfer-encoding", "connection" }) |reserved|
                if (std.ascii.eqlIgnoreCase(header.name, reserved)) return error.ReservedResponseHeader;
            size = std.math.add(usize, size, header.name.len) catch return error.ResponseTooLarge;
            size = std.math.add(usize, size, header.value.len) catch return error.ResponseTooLarge;
        }
        if (size > self.limit) return error.ResponseTooLarge;
        // A failed send may have published part of the response; never retry it.
        self.attempted = true;
        try within(self.io, timeout(self.write_ms), sendInner, .{ self, response });
        self.sent = true;
    }
    fn sendInner(self: *ResponseWriter, response: Response) anyerror!void {
        try self.native.respond(response.body, .{ .status = response.status, .extra_headers = response.headers, .keep_alive = false });
    }
};
pub const Snapshot = struct {
    accepted: u64 = 0,
    active: usize = 0,
    completed: u64 = 0,
    abandoned: u64 = 0,
    canceled: u64 = 0,
    failures: u64 = 0,
    first_error: ?anyerror = null,
};
pub const Observation = struct {
    connection_id: u64,
    method: std.http.Method,
    target: []const u8,
    body: []const u8,
};

pub const Server = struct {
    allocator: A,
    io: Io,
    options: Options,
    listener: ?Io.net.Server,
    bound_address: Io.net.IpAddress,
    group: Io.Group = .init,
    lock: Io.Mutex = .init,
    state: Snapshot = .{},
    records: std.ArrayList(Observation) = .empty,
    record_bytes: usize = 0,
    started: bool = false,
    stopped: bool = false,

    pub fn init(a: A, io: Io, options: Options) !Server {
        const loopback = switch (options.address) {
            .ip4 => |ip| ip.bytes[0] == 127,
            .ip6 => |ip| std.mem.eql(u8, ip.bytes[0..15], &@as([15]u8, @splat(0))) and ip.bytes[15] == 1,
        };
        if (!loopback) return error.NonLoopbackAddress;
        const l = options.limits;
        const d = options.deadlines;
        if (l.max_connections == 0 or l.max_header_bytes < 16 or l.max_response_bytes == 0 or
            d.handshake_ms == 0 or d.request_head_ms == 0 or d.request_total_ms == 0 or d.write_ms == 0) return error.InvalidOptions;
        if (options.observations == .bounded and (options.observations.bounded.max_count == 0 or options.observations.bounded.max_bytes == 0)) return error.InvalidOptions;
        const listener = try @import("listener.zig").open(io, options.address);
        return .{ .allocator = a, .io = io, .options = options, .listener = listener, .bound_address = listener.socket.address };
    }
    pub fn address(self: *const Server) Io.net.IpAddress {
        return self.bound_address;
    }
    /// Keep this object, handler context and factory context stable until join.
    pub fn start(self: *Server) !void {
        if (self.stopped) return error.ServerStopped;
        if (self.started) return error.AlreadyStarted;
        try self.group.concurrent(self.io, serve, .{self});
        self.started = true;
    }
    /// Owner-thread operation; idempotent. Cancellation propagates into callbacks.
    pub fn stopAndJoin(self: *Server) void {
        if (self.stopped) return;
        self.group.cancel(self.io);
        if (self.listener) |*listener| listener.deinit(self.io);
        self.listener = null;
        self.stopped = true;
    }
    pub fn deinit(self: *Server) void {
        self.stopAndJoin();
        for (self.records.items) |record| {
            self.allocator.free(record.target);
            self.allocator.free(record.body);
        }
        self.records.deinit(self.allocator);
        self.records = .empty;
    }
    pub fn snapshot(self: *Server) Snapshot {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.state;
    }
    /// Borrowed until deinit; inspect only after stopAndJoin.
    pub fn observations(self: *const Server) []const Observation {
        std.debug.assert(self.stopped);
        return self.records.items;
    }
    fn failure(self: *Server, err: anyerror) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.state.failures += 1;
        if (self.state.first_error == null) self.state.first_error = err;
    }
    fn serve(self: *Server) void {
        self.acceptLoop() catch |err| if (err != error.Canceled) self.failure(err);
    }
    fn acceptLoop(self: *Server) !void {
        var connections: Io.Group = .init;
        defer connections.cancel(self.io);
        while (true) {
            const stream = try self.listener.?.accept(self.io);
            const id = self.admit() catch |err| {
                stream.close(self.io);
                self.failure(err);
                if (err == error.ConnectionIdExhausted) return;
                continue;
            };
            connections.concurrent(self.io, connection, .{ self, stream, id }) catch |err| {
                stream.close(self.io);
                self.release();
                return err;
            };
        }
    }
    fn admit(self: *Server) !u64 {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.state.active >= self.options.limits.max_connections) return error.ConnectionLimitExceeded;
        if (self.state.accepted == std.math.maxInt(u64)) return error.ConnectionIdExhausted;
        self.state.accepted += 1;
        self.state.active += 1;
        return self.state.accepted;
    }
    fn release(self: *Server) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.state.active -= 1;
    }
    fn connection(self: *Server, stream: Io.net.Stream, id: u64) void {
        defer self.release();
        defer stream.close(self.io);
        self.exchange(stream, id) catch |err| {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            if (err == error.HttpConnectionClosing) {
                self.state.abandoned += 1;
            } else if (err == error.Canceled) {
                self.state.canceled += 1;
            } else {
                self.state.failures += 1;
                if (self.state.first_error == null) self.state.first_error = err;
            }
            return;
        };
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.state.completed += 1;
    }
    fn exchange(self: *Server, stream: Io.net.Stream, id: u64) !void {
        const rb = try self.allocator.alloc(u8, self.options.limits.max_header_bytes);
        defer self.allocator.free(rb);
        var wb: [4096]u8 = undefined;
        var connection_state: Connection = .{ .owner = self, .stream = stream, .id = id, .read_buffer = rb, .write_buffer = &wb };
        defer if (connection_state.adapter) |adapter| adapter.deinit(adapter.context, self.allocator);
        const deadline = timeout(self.options.deadlines.handshake_ms).toDeadline(self.io);
        try within(self.io, deadline, Connection.open, .{ &connection_state, deadline });
        try within(self.io, timeout(self.options.deadlines.request_total_ms), Connection.request, .{&connection_state});
    }
    fn observe(self: *Server, request: Request) !void {
        const limits = switch (self.options.observations) {
            .none => return,
            .bounded => |limits| limits,
        };
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const bytes = std.math.add(usize, request.target.len, request.body.len) catch return error.ObservationLimitExceeded;
        if (self.records.items.len >= limits.max_count or bytes > limits.max_bytes - self.record_bytes) return error.ObservationLimitExceeded;
        const target = try self.allocator.dupe(u8, request.target);
        errdefer self.allocator.free(target);
        const body = try self.allocator.dupe(u8, request.body);
        errdefer self.allocator.free(body);
        try self.records.append(self.allocator, .{ .connection_id = request.connection_id, .method = request.method, .target = target, .body = body });
        self.record_bytes += bytes;
    }
};

const Connection = struct {
    owner: *Server,
    stream: Io.net.Stream,
    id: u64,
    read_buffer: []u8,
    write_buffer: []u8,
    adapter: ?transport.Transport = null,
    fn open(self: *@This(), deadline: Io.Timeout) anyerror!void {
        const owner = self.owner;
        self.adapter = try owner.options.transport_factory.open(owner.options.transport_factory.context, .{
            .allocator = owner.allocator,
            .io = owner.io,
            .stream = self.stream,
            .read_buffer = self.read_buffer,
            .write_buffer = self.write_buffer,
            .deadline = deadline,
        });
        const adapter = self.adapter.?;
        try adapter.handshake(adapter.context, owner.io, deadline);
    }
    fn receive(server: *std.http.Server, destination: *?std.http.Server.Request) anyerror!void {
        destination.* = try server.receiveHead();
    }
    fn request(self: *@This()) anyerror!void {
        const owner = self.owner;
        const adapter = self.adapter.?;
        var http = std.http.Server.init(adapter.reader, adapter.writer);
        var native: ?std.http.Server.Request = null;
        try within(owner.io, timeout(owner.options.deadlines.request_head_ms), receive, .{ &http, &native });
        const req = &native.?;
        var arena = std.heap.ArenaAllocator.init(owner.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const method = req.head.method;
        const target = try a.dupe(u8, req.head.target);
        const head_bytes = try a.dupe(u8, req.head_buffer);
        if (req.head.content_length) |length| if (length > owner.options.limits.max_request_body_bytes) return error.RequestBodyTooLarge;
        const body_reader = try req.readerExpectContinue(&.{});
        const body = body_reader.allocRemaining(a, .limited(owner.options.limits.max_request_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.RequestBodyTooLarge,
            else => return err,
        };
        const input: Request = .{ .method = method, .target = target, .head_bytes = head_bytes, .body = body, .connection_id = self.id };
        try owner.observe(input);
        var response: ResponseWriter = .{ .io = owner.io, .native = req, .limit = owner.options.limits.max_response_bytes, .write_ms = owner.options.deadlines.write_ms };
        try owner.options.handler.handle(owner.options.handler.context, .{ .io = owner.io, .allocator = a, .request = &input, .response = &response });
        if (response.failure) |err| return err;
        if (!response.sent) return error.ResponseMissing;
    }
};
fn timeout(ms: u32) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}
fn within(io: Io, budget: Io.Timeout, comptime function: anytype, args: anytype) anyerror!void {
    const Result = union(enum) { operation: anyerror!void, timer: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var select: Io.Select(Result) = .init(io, &results);
    defer select.cancelDiscard();
    try select.concurrent(.operation, function, args);
    try select.concurrent(.timer, Io.Timeout.sleep, .{ budget, io });
    switch (try select.await()) {
        .operation => |result| try result,
        .timer => |result| {
            try result;
            return error.DeadlineExceeded;
        },
    }
}
