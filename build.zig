const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = b.addModule("http_fixture", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tests/server.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "http_fixture", .module = module }} }) });
    const run_tests = b.addRunArtifact(tests);
    run_tests.has_side_effects = true;
    b.step("test", "Run real-socket ownership and failure regressions").dependOn(&run_tests.step);
    const example = b.addExecutable(.{ .name = "fixture-example", .root_module = b.createModule(.{ .root_source_file = b.path("examples/basic.zig"), .target = target, .optimize = optimize, .imports = &.{.{ .name = "http_fixture", .module = module }} }) });
    b.installArtifact(example);
    const run_example = b.addRunArtifact(example);
    run_example.has_side_effects = true;
    b.step("example", "Run a finite loopback request and clean up").dependOn(&run_example.step);

    // Keep the release tool outside the package's dependency graph.
    if (!b.isRoot()) return;
    const version_step = b.step("version", "Check and print the package version or set it with -- set X.Y.Z");
    const run_version = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "--build-file", "tools/version/build.zig" });
    if (b.graph.system_package_mode) {
        const hash = @import("tools/version/build.zig.zon").dependencies.package_version.hash;
        const ready = b.addCheckFile(b.path("tools/version/zig-pkg/" ++ hash ++ "/build.zig"), .{});
        ready.setName("Check offline release tool (run zig build version online first)");
        run_version.step.dependOn(&ready.step);
        run_version.addArgs(&.{ "--system", "tools/version/zig-pkg" });
    }
    run_version.addArg("--");
    run_version.setCwd(b.path("."));
    run_version.addPassthruArgs();
    run_version.has_side_effects = true;
    version_step.dependOn(&run_version.step);
}
