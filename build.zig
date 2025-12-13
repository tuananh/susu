const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const susu_mod = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "susu.zig" },
        .target = target,
        .optimize = optimize,
    });
    susu_mod.link_libc = true;
    const capsudo = b.addExecutable(.{
        .name = "susu",
        .root_module = susu_mod,
    });
    b.installArtifact(capsudo);

    const susud_mod = b.createModule(.{
        .root_source_file = .{ .cwd_relative = "susud.zig" },
        .target = target,
        .optimize = optimize,
    });
    susud_mod.link_libc = true;
    const capsudod = b.addExecutable(.{
        .name = "susud",
        .root_module = susud_mod,
    });
    b.installArtifact(capsudod);
}
