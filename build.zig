const std = @import("std");
const name = @import("src/name.zig").name;
const zon = @import("build.zig.zon");
const preflight = @import("preflight");

/// What a project that depends on comlink builds: the `comlink` module and the language server
/// program, installed under the package's name. The tests and the gate are `dev`'s.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const module = comlinkModule(b, target, optimize);
    b.installArtifact(program(b, b, module, target, optimize));
}

const dependencies = [_][]const u8{ "aegis", "glint", "strand", "gantry", "conduit", "reactor", "lookout" };

/// The module a dependent imports, its name and root literals: the gate's changelog check reads
/// what a release exported from this text, at the release's tag.
fn comlinkModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const module = b.addModule("comlink", .{ .root_source_file = b.path("src/comlink.zig"), .target = target, .optimize = optimize });
    addImports(module, b, target, optimize);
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
            .{ .name = "aegis", .module = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
        },
    }) });
}

/// comlink's development: its tests, the program they drive over a pipe, and preflight's gate.
/// Run through bay.
pub fn dev(b: *std.Build, _: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Select tests by name");
    const transcripts_optimize = b.option(std.lang.Optimize, "transcripts-optimize", "The mode of the program the transcripts drive, and of their driver: the build's unless given (the ci tier's suite_args give Debug)") orelse optimize;
    const package = b.dependency(name, .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const server = package.artifact(name);
    const tests_module = b.createModule(.{ .root_source_file = p.path("src/comlink.zig"), .target = target, .optimize = optimize });
    addImports(tests_module, p, target, optimize);
    // The dispatcher's schedules are explored on shakedown's simulated `Io`.
    tests_module.addImport("shakedown", b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown"));
    // The compiled roots' test builds a package with this Zig, and this build's global cache:
    // the build runner this Zig compiles for every `zig build` is there, as this build ran it.
    const test_paths = b.addOptions();
    test_paths.addOption([]const u8, "zig", b.graph.zig_exe);
    test_paths.addOptionPathUntracked("global_cache", b.graph.path(.global_cache, "."));
    // The plugin's manifest names the package's version, which a test holds the two to.
    test_paths.addOption([]const u8, "version", zon.version);
    tests_module.addOptions("test_paths", test_paths);
    tests_module.addAnonymousImport("plugin.json", .{ .root_source_file = p.path(".claude-plugin/plugin.json") });
    const tests = b.addTest(.{
        .name = name ++ "-tests",
        .filters = if (test_filter) |filter| &.{filter} else &.{},
        .root_module = tests_module,
    });
    const test_step = b.step("test", "Run the tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    // The transcripts: the program over pipes, each reply compared byte for byte. The ci tier
    // drives it in Debug, every safety check kept for a compile that fits a cold job; the
    // release and nightly tiers drive it in their legs' modes.
    const driven = if (transcripts_optimize == optimize) package else b.dependency(name, .{ .target = target, .optimize = transcripts_optimize });
    // A driver built for another architecture than this host's runs under an emulator.
    const transcripts_options = b.addOptions();
    transcripts_options.addOption(bool, "emulated", target.result.cpu.arch != b.graph.host.result.cpu.arch);
    const transcripts = b.addExecutable(.{ .name = name ++ "-transcripts", .root_module = b.createModule(.{
        .root_source_file = p.path("test/transcripts.zig"),
        .target = target,
        .optimize = transcripts_optimize,
        .imports = &.{
            .{ .name = name, .module = driven.module(name) },
            .{ .name = "conduit", .module = driven.builder.dependency("conduit", .{ .target = target, .optimize = transcripts_optimize }).module("conduit") },
            .{ .name = "transcripts_options", .module = transcripts_options.createModule() },
        },
    }) });
    const replay = b.addRunArtifact(transcripts);
    replay.addArtifactArg2(driven.artifact(name), .{});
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
