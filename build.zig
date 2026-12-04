const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // 开发构建用自带后端（增量编译快）；要调试信息时 -Dllvm
    const llvm = b.option(bool, "llvm", "用 LLVM 后端（有调试信息）") orelse false;

    const test_step = b.step("test", "跑全部测试");
    const check_step = b.step("check", "只编译测试、不运行（ZLS 保存时构建用）");

    const dsl = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    const dsl_tests = b.addTest(.{ .root_module = dsl, .use_llvm = llvm, .use_lld = llvm });
    test_step.dependOn(&b.addRunArtifact(dsl_tests).step);

    // 代码生成的表引用（用户定：进仓库）：gen-refs 重生成，test 里核对和实体对得上
    const refgen = b.addExecutable(.{
        .name = "refgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/refgen.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "schema", .module = b.createModule(.{ .root_source_file = b.path("src/orm/schema.zig") }) }},
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    const gen_refs = b.addRunArtifact(refgen);
    gen_refs.setCwd(b.path("."));
    gen_refs.addArgs(&.{ "src/orm/refs.zig", "schema.zig" });
    gen_refs.has_side_effects = true;
    b.step("gen-refs", "按实体重生成表引用（src/orm/refs.zig）").dependOn(&gen_refs.step);
    const check_refs = b.addRunArtifact(refgen);
    check_refs.setCwd(b.path("."));
    check_refs.addArgs(&.{ "src/orm/refs.zig", "schema.zig", "--check" });
    check_refs.has_side_effects = true;
    test_step.dependOn(&check_refs.step);
    check_step.dependOn(&b.addTest(.{ .root_module = dsl, .use_llvm = false, .use_lld = false }).step);

    // API 的补全和报错检查（tools/check.zig）：输入是整个源码目录，每次都跑
    const checker = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/check.zig"), .target = target, .optimize = optimize }),
        .use_llvm = false,
        .use_lld = false,
    });
    const zls = b.option([]const u8, "zls", "ZLS 的路径（补全检查用）") orelse defaultZls(b);
    const completion = b.addRunArtifact(checker);
    completion.addArgs(&.{ "completion", zls });
    completion.addFileArg(b.path("src/orm/completion.zig"));
    completion.addDirectoryArg(b.path("."));
    completion.has_side_effects = true;
    b.step("test-completion", "用 ZLS 检查每个公开写法都能补全").dependOn(&completion.step);
    const errors = b.addRunArtifact(checker);
    errors.addArgs(&.{ "errors", b.graph.zig_exe });
    errors.addFileArg(b.path("src/orm/compile_errors.zig"));
    errors.has_side_effects = true;
    b.step("test-errors", "检查写错时的编译报错").dependOn(&errors.step);
    const all = b.step("test-all", "单元测试 + 补全 + 编译报错");
    all.dependOn(test_step);
    all.dependOn(&completion.step);
    all.dependOn(&errors.step);

    // 实库校验：单元测试再跑一遍、把渲染出的 SQL（每条 PG 和 MySQL 各一份）记到文件，再拿到两个库上 PREPARE。
    // 要先起容器（db.sh）
    const sql_log = ".zig-cache/basalt-sql.log";
    const log_run = b.addRunArtifact(dsl_tests);
    log_run.setCwd(b.path("."));
    log_run.setEnvironmentVariable("BASALT_SQL_LOG", sql_log);
    log_run.has_side_effects = true;
    const default_psql: []const []const u8 = &.{ "wsl", "-d", "Debian", "-e", "docker", "exec", "-i", "basalt-dev-postgres-1", "psql", "-X", "-q", "-U", "postgres", "-d", "basalt", "-f", "-" };
    const default_mysql: []const []const u8 = &.{ "wsl", "-d", "Debian", "-e", "docker", "exec", "-i", "basalt-dev-mysql-1", "sh", "-c", "MYSQL_PWD=\"$MYSQL_ROOT_PASSWORD\" exec mysql -uroot --force" };
    const clients = [_]struct { []const u8, []const []const u8 }{
        .{ "postgres", b.option([]const []const u8, "psql", "跑 psql 的命令（脚本从标准输入进）") orelse default_psql },
        .{ "mysql", b.option([]const []const u8, "mysql", "跑 mysql 客户端的命令（脚本从标准输入进，要带 --force）") orelse default_mysql },
    };
    const test_sql = b.step("test-sql", "单元测试里的 SQL 拿到 PostgreSQL 和 MySQL 容器里校验");
    for (clients) |c| {
        const dialect, const cmd = c;
        const sql_check = b.addRunArtifact(checker);
        sql_check.setCwd(b.path("."));
        sql_check.addArgs(&.{ "sql", dialect, sql_log });
        sql_check.addArgs(cmd);
        sql_check.has_side_effects = true;
        sql_check.step.dependOn(&log_run.step);
        test_sql.dependOn(&sql_check.step);
    }
}

/// 本机的 ZLS 装在 %LOCALAPPDATA%\zls\<版本>\zls.exe（和 Zig 0.17 配套的 0.17.0），没有就找 PATH 里的 zls
fn defaultZls(b: *std.Build) []const u8 {
    if (b.graph.environ_map.get("LOCALAPPDATA")) |base| return b.pathJoin(&.{ base, "zls", "0.17.0", "zls.exe" });
    return "zls";
}
