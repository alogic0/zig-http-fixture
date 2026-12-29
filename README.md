# zig-http-fixture

Test an HTTP client against a real HTTP/1.1 server on loopback. Your handler can
return a normal response, slow down a download, or close the connection early.
You set connection and byte limits, along with deadlines for handshakes,
requests, and writes.

Requires Zig **0.17.1** and uses only the standard library. Linux is the supported
platform.

## Try it

From a checkout, run the bundled example to start a server, make one request,
check the response body, and shut down. [Example source](examples/basic.zig)

```sh
zig build example
```

Run the library tests with `zig build test`. Add `-Doptimize=ReleaseSafe` to
either command to run the optimized build with safety checks.

## Add it to a test project

From the directory containing your project's `build.zig` and `build.zig.zon`,
fetch the source archive. Replace `OWNER` with the GitHub account or organization
hosting the repository and `COMMIT` with the full commit SHA you want to use.
Zig records the URL and package hash in your manifest.

```sh
zig fetch --save=http_fixture 'https://github.com/OWNER/zig-http-fixture/archive/COMMIT.tar.gz'
```

If you already have the archive, place it beside `build.zig.zon` and use its
relative filename in the same command, for example `./zig-http-fixture.tar.gz`.

In your `build.zig`, add the module to the test artifact returned by `b.addTest`
(`tests` below). Pass the same target and optimization mode you use for the tests.

```zig
const fixture = b.dependency("http_fixture", .{
    .target = target,
    .optimize = optimize,
});
tests.root_module.addImport("http_fixture", fixture.module("http_fixture"));
```

## Example test

Add this test to the module you configured in `build.zig`. The handler returns
`503 Service Unavailable`, and the test checks the status the client receives.
Port `0` lets the OS choose a free port. Use `server.address()` to connect to it.

```zig
const std = @import("std");
const fixture = @import("http_fixture");
const testing = std.testing;

fn unavailable(_: *anyopaque, input: fixture.Input) anyerror!void {
    try input.response.send(.{ .status = .service_unavailable, .body = "" });
}

test "client receives a 503" {
    var context: u8 = 0;
    var server = try fixture.Server.init(testing.allocator, testing.io, .{
        .address = .{ .ip4 = .loopback(0) },
        .handler = .{ .context = &context, .handle = unavailable },
        .connection_policy = .close_after_response,
        .limits = .{
            .max_connections = 1,
            .max_header_bytes = 4096,
            .max_request_body_bytes = 0,
            .max_response_bytes = 1024,
        },
        .deadlines = .{
            .handshake_ms = 1000,
            .request_head_ms = 1000,
            .request_total_ms = 2000,
            .write_ms = 1000,
        },
    });
    defer server.deinit();
    try server.start();

    var client: std.http.Client = .{ .allocator = testing.allocator, .io = testing.io };
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://{f}/", .{server.address()});
    const response = try client.fetch(.{ .location = .{ .url = url } });

    server.stopAndJoin();
    if (server.snapshot().first_error) |err| return err;
    try testing.expectEqual(.service_unavailable, response.status);
}
```

Keep the server and its handler context at stable addresses from `start` through
`stopAndJoin`. After joining, check `snapshot().first_error` for failures in the
server's background tasks.

## More fixture options

- Use `.persistent` with `idle_ms` and `max_requests` to test connection reuse.
  An `on_close` callback can record why each connection ended.
- Use `sendPlan` to pace a body, send chunks, delay headers, or disconnect early.
  Use `sendRaw` to write exact bytes and then close the connection.
- Request bytes are borrowed for the duration of the handler. Enable bounded
  observations to inspect request targets, bodies, connection IDs, and sequence
  numbers after `stopAndJoin` and before `deinit`.
- Plain TCP is built in. Supply a transport factory to test a client with your
  own TLS adapter.

See the [package example](tests/package) for a standalone project that imports
the library, the [design notes](DESIGN.md) for limits and ownership, and the
[changelog](CHANGELOG.md) for release history.

Licensed under the [MIT License](LICENSE).
