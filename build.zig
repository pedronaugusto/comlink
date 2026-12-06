const std = @import("std");
const name = @import("src/name.zig").name;
const zon = @import("build.zig.zon");
const preflight = @import("preflight");

/// What a project that depends on comlink builds: the `comlink` module and the language server
/// program, installed under the package's name. The tests and the gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = comlinkModule(b, b, target, optimize);
    b.installArtifact(program(b, b, module, target, optimize));
}

const dependencies = [_][]const u8{ "aegis", "glint", "strand", "gantry", "conduit" };

fn comlinkModule(b: *std.Build, p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const module = b.addModule(name, .{ .root_source_file = p.path("src/comlink.zig"), .target = target, .optimize = optimize });
    addImports(module, p, target, optimize);
    return module;
}

fn addImports(module: *std.Build.Module, p: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    for (dependencies) |dependency| module.addImport(dependency, p.dependency(dependency, .{ .target = target, .optimize = optimize }).module(dependency));
    module.addImport("gantry.zig", p.dependency("gantry", .{ .target = target, .optimize = optimize }).module("gantry.zig"));
    // The gate's own resolution of the package's glint configuration, on comlink's glint and gantry.
    const glint = p.dependency("glint", .{ .target = target, .optimize = optimize }).module("glint");
    const gantry = p.dependency("gantry", .{ .target = target, .optimize = optimize }).module("gantry");
    module.addImport("lint_policy", preflight.lintPolicy(p, glint, gantry));
}

fn program(b: *std.Build, p: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Step.Compile {
    const stamped = b.addOptions();
    stamped.addOption([]const u8, "version", zon.version);
    return b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
        .root_source_file = p.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = name, .module = module },
            .{ .name = "comlink_options", .module = stamped.createModule() },
            .{ .name = "ensign", .module = p.dependency("ensign", .{ .target = target, .optimize = optimize }).module("ensign") },
            .{ .name = "reactor", .module = p.dependency("reactor", .{ .target = target, .optimize = optimize }).module("reactor") },
        },
    }) });
}

/// comlink's development: its tests, the program they drive over a pipe, and preflight's gate.
/// Run through bay.
pub fn dev(b: *std.Build, _: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const package = b.dependency(name, .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const module = package.module(name);
    const server = package.artifact(name);
    const tests_module = b.createModule(.{ .root_source_file = p.path("src/comlink.zig"), .target = target, .optimize = optimize });
    addImports(tests_module, p, target, optimize);
    // The dispatcher's schedules are explored on shakedown's simulated `Io`.
    tests_module.addImport("shakedown", b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown"));
    // The compiled roots' test builds a package with this Zig.
    const test_paths = b.addOptions();
    test_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    tests_module.addOptions("test_paths", test_paths);
    const tests = b.addTest(.{
        .name = name ++ "-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = tests_module,
    });
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // The transcripts: the program over pipes, each reply compared byte for byte.
    const transcripts = b.addExecutable(.{ .name = name ++ "-transcripts", .root_module = b.createModule(.{
        .root_source_file = p.path("test/transcripts.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = name, .module = module },
            .{ .name = "conduit", .module = p.dependency("conduit", .{ .target = target, .optimize = optimize }).module("conduit") },
        },
    }) });
    // How long one transcript may take: a Debug program lints about five times slower than an
    // optimized one (lint.lsp: 8.6 s against 1.8 s on an M-series Mac), past 20 s on a hosted
    // Linux runner, where only a stuck program should be.
    const transcript_options = b.addOptions();
    transcript_options.addOption(u64, "deadline_seconds", if (optimize == .debug) 120 else 20);
    transcripts.root_module.addOptions("transcript_options", transcript_options);
    const replay = b.addRunArtifact(transcripts);
    replay.addArtifactArg2(server, .{});
    replay.addArg(b.graph.zig_exe);
    replay.addArg(zon.version);
    replay.addDirectoryArg2(p.path("test/transcripts"), .{});
    replay.addDirectoryArg2(p.path("test/fixtures"), .{});
    test_step.dependOn(&replay.step);
    const check = b.step("check", "Compile the tests, the program and the transcripts' driver without running them");
    check.dependOn(&tests.step);
    check.dependOn(&server.step);
    check.dependOn(&transcripts.step);
    b.installArtifact(server);
    // The gate: the preflight comlink ships its lint policy from.
    preflight.addCi(b, p, .{ .tests = test_step });
}
