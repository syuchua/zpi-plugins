const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols from plugin binaries") orelse false;

    const protocol_mod = b.createModule(.{
        .root_source_file = b.path("shared/protocol.zig"),
        .target = target,
        .optimize = optimize,
    });

    const memory_mod = b.createModule(.{
        .root_source_file = b.path("plugins/memory/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
        },
    });
    const memory_exe = b.addExecutable(.{
        .name = "zpi-memory",
        .root_module = memory_mod,
    });
    b.installArtifact(memory_exe);

    const lsp_mod = b.createModule(.{
        .root_source_file = b.path("plugins/lsp/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
        },
    });
    const lsp_exe = b.addExecutable(.{
        .name = "zpi-lsp",
        .root_module = lsp_mod,
    });
    b.installArtifact(lsp_exe);

    const render_mod = b.createModule(.{
        .root_source_file = b.path("plugins/render/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
        },
    });
    const render_exe = b.addExecutable(.{
        .name = "zpi-render",
        .root_module = render_mod,
    });
    b.installArtifact(render_exe);

    const browser_mod = b.createModule(.{
        .root_source_file = b.path("plugins/browser/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "protocol", .module = protocol_mod },
        },
    });
    const browser_exe = b.addExecutable(.{
        .name = "zpi-browser",
        .root_module = browser_mod,
    });
    b.installArtifact(browser_exe);

    const web_mod = b.createModule(.{
        .root_source_file = b.path("plugins/web/src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const web_exe = b.addExecutable(.{
        .name = "zpi-web",
        .root_module = web_mod,
    });
    b.installArtifact(web_exe);

    const test_step = b.step("test", "Run Zig unit tests for zpi-plugins");
    const proto_tests = b.addTest(.{ .name = "protocol-tests", .root_module = protocol_mod });
    const memory_tests = b.addTest(.{ .name = "memory-tests", .root_module = memory_mod });
    const lsp_tests = b.addTest(.{ .name = "lsp-tests", .root_module = lsp_mod });
    const render_tests = b.addTest(.{ .name = "render-tests", .root_module = render_mod });
    const browser_tests = b.addTest(.{ .name = "browser-tests", .root_module = browser_mod });
    const web_tests = b.addTest(.{ .name = "web-tests", .root_module = web_mod });
    test_step.dependOn(&b.addRunArtifact(proto_tests).step);
    test_step.dependOn(&b.addRunArtifact(memory_tests).step);
    test_step.dependOn(&b.addRunArtifact(lsp_tests).step);
    test_step.dependOn(&b.addRunArtifact(render_tests).step);
    test_step.dependOn(&b.addRunArtifact(browser_tests).step);
    test_step.dependOn(&b.addRunArtifact(web_tests).step);
}
