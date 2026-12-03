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

    // API 的补全和报错检查（prototypes/check.zig）：输入是整个源码目录，每次都跑
    const checker = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{ .root_source_file = b.path("prototypes/check.zig"), .target = target, .optimize = optimize }),
        .use_llvm = false,
        .use_lld = false,
    });
    const zls = b.option([]const u8, "zls", "ZLS 的路径（补全检查用）") orelse defaultZls(b);
    const completion = b.addRunArtifact(checker);
    completion.addArgs(&.{ "completion", zls });
    completion.addFileArg(b.path("prototypes/orm-dsl/completion.zig"));
    completion.addDirectoryArg(b.path("."));
    completion.has_side_effects = true;
    b.step("test-completion", "用 ZLS 检查每个公开写法都能补全").dependOn(&completion.step);
    const errors = b.addRunArtifact(checker);
    errors.addArgs(&.{ "errors", b.graph.zig_exe });
    errors.addFileArg(b.path("prototypes/orm-dsl/compile_errors.zig"));
    errors.has_side_effects = true;
    b.step("test-errors", "检查写错时的编译报错").dependOn(&errors.step);
    const all = b.step("test-all", "单元测试 + 补全 + 编译报错");
    all.dependOn(test_step);
    all.dependOn(&completion.step);
    all.dependOn(&errors.step);
}

/// 本机的 ZLS 装在 %LOCALAPPDATA%\zls\<版本>\zls.exe（和 Zig 0.17 配套的 0.17.0），没有就找 PATH 里的 zls
fn defaultZls(b: *std.Build) []const u8 {
    if (b.graph.environ_map.get("LOCALAPPDATA")) |base| return b.pathJoin(&.{ base, "zls", "0.17.0", "zls.exe" });
    return "zls";
}
