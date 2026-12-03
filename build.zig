const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // 开发构建用自带后端（增量编译快）；要调试信息时 -Dllvm
    const llvm = b.option(bool, "llvm", "用 LLVM 后端（有调试信息）") orelse false;

    const test_step = b.step("test", "跑全部测试");
    const check_step = b.step("check", "只编译测试、不运行（ZLS 保存时构建用）");

    const dsl = b.createModule(.{
        .root_source_file = b.path("prototypes/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dsl_tests = b.addTest(.{ .root_module = dsl, .use_llvm = llvm, .use_lld = llvm });
    test_step.dependOn(&b.addRunArtifact(dsl_tests).step);
    check_step.dependOn(&b.addTest(.{ .root_module = dsl, .use_llvm = false, .use_lld = false }).step);
}
