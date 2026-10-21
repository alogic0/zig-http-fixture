# zig-http-fixture

A small Zig library for bounded concurrent loopback HTTP test servers.
Requires the compiler pinned in `.zigversion` (0.17.0). No external dependencies.
The initial supported and verified platform is Linux.

```sh
zig build test example -Doptimize=Debug
zig build test example -Doptimize=ReleaseSafe
```

The [finite example](examples/basic.zig) starts a fixture, makes a real request,
checks the response and joins all server work. Import the `http_fixture` module
from a dependency configured with the consumer's target and optimization mode.
`compiled_mode` exposes the provider's actual mode for acceptance checks.

The caller supplies a loopback address (port zero is supported), handler context,
limits, deadlines and an explicit `close_after_response` policy. Call `start`
only after the server has its final address in memory. Keep the server and borrowed
contexts stable until `stopAndJoin`; call `deinit` to release observation storage.
Use `snapshot().first_error` to reject failed fixtures, including asynchronous
handler and admission failures. Shutdown does not erase earlier failures.

Handlers receive borrowed request bytes, a request-scoped allocator and a response
writer. Application routes, assets and assertions stay in the caller. Send one
complete response with `input.response.send(.{ .body = bytes })`. The bytes need
only outlive the send. Optional bounded observations copy targets and bodies;
inspect them after join, before deinit. See [ownership and limits](DESIGN.md).

The initial release closes each response. Persistent connections, streaming/raw
fault responses and TLS adapters are future capabilities. A transport factory
already separates HTTP parsing from socket protocol state; adapter conformance
is tested with synthetic failures, without claiming actual TLS integration.

## Isolated package check

From a committed checkout, create an archive and a temporary directory, then
copy only `tests/package/*` and the archive into that directory. In that directory:

```sh
zig fetch --save=http_fixture ./provider.tar.gz
zig build test -Doptimize=Debug
zig build test -Doptimize=ReleaseSafe
```

The generated manifest records the immutable content hash. CI performs this check
with a fresh global cache, outside the provider checkout. Consumer repositories
can retain the verified archive and pin its content hash without a sibling path.
