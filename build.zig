const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // 开发构建用自带后端（增量编译快）；要调试信息时 -Dllvm
    const llvm = b.option(bool, "llvm", "用 LLVM 后端（有调试信息）") orelse false;

    const test_step = b.step("test", "跑全部测试");
    const check_step = b.step("check", "只编译测试、不运行（ZLS 保存时构建用）");

    // PG 驱动（用户定：用 pg.zig 当依赖）：不开 TLS，不链接任何 C
    const pg = b.dependency("pg", .{ .target = target, .optimize = optimize }).module("pg");
    const dsl = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pg", .module = pg }},
    });
    const dsl_tests = b.addTest(.{ .root_module = dsl, .use_llvm = llvm, .use_lld = llvm });
    test_step.dependOn(&b.addRunArtifact(dsl_tests).step);

    // 给应用 import 的包（@import("basalt")）和示例应用 examples/notes
    const basalt = b.createModule(.{
        .root_source_file = b.path("src/basalt.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "pg", .module = pg }},
    });
    const notes_mod = b.createModule(.{
        .root_source_file = b.path("examples/notes/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "basalt", .module = basalt }},
    });
    const notes = b.addExecutable(.{ .name = "notes", .root_module = notes_mod, .use_llvm = llvm, .use_lld = llvm });
    const run_notes = b.addRunArtifact(notes);
    if (localEnv(b, "BASALT_PG_URL")) |url| run_notes.setEnvironmentVariable("BASALT_PG_URL", url);
    run_notes.addPassthruArgs();
    b.step("notes", "跑示例应用（zig build notes -- 端口）").dependOn(&run_notes.step);
    const notes_tests = b.addTest(.{ .root_module = notes_mod, .use_llvm = llvm, .use_lld = llvm });
    test_step.dependOn(&b.addRunArtifact(notes_tests).step);
    check_step.dependOn(&notes.step);

    // 代码生成的表引用（用户定：进仓库）：gen-refs 重生成，test 里核对和实体对得上
    const refgen = b.addExecutable(.{
        .name = "refgen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/refgen.zig"),
            .target = target,
            .optimize = optimize,
            // 实体模块经测试的根模块拿：实体用到 chain（data_scope），模块根要是 src，才 import 得到 src 下的所有文件
            .imports = &.{.{ .name = "tests", .module = dsl }},
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    // 两组实体：ORM 自己的测试实体，移植的 easy-query-ts 测试的 fixture
    const ref_sets = [_][4][]const u8{
        .{ "src/orm/refs.zig", "schema", "schema.zig", "" },
        .{ "src/port/refs.zig", "port", "fixture.zig", "../orm/" },
    };
    const gen_refs_step = b.step("gen-refs", "按实体重生成表引用（src/orm/refs.zig、src/port/refs.zig）");
    for (ref_sets) |set| {
        const gen_refs = b.addRunArtifact(refgen);
        gen_refs.setCwd(b.path("."));
        gen_refs.addArgs(&set);
        gen_refs.has_side_effects = true;
        gen_refs_step.dependOn(&gen_refs.step);
        const check_refs = b.addRunArtifact(refgen);
        check_refs.setCwd(b.path("."));
        check_refs.addArgs(&set);
        check_refs.addArg("--check");
        check_refs.has_side_effects = true;
        test_step.dependOn(&check_refs.step);
    }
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
    completion.addFileArg(b.path("src/completion.zig"));
    completion.addDirectoryArg(b.path("."));
    completion.has_side_effects = true;
    b.step("test-completion", "用 ZLS 检查每个公开写法都能补全").dependOn(&completion.step);
    const errors = b.addRunArtifact(checker);
    errors.addArgs(&.{ "errors", b.graph.zig_exe });
    errors.addFileArg(b.path("src/compile_errors.zig"));
    errors.has_side_effects = true;
    b.step("test-errors", "检查写错时的编译报错").dependOn(&errors.step);
    const all = b.step("test-all", "单元测试 + 补全 + 编译报错");
    all.dependOn(test_step);
    all.dependOn(&completion.step);
    all.dependOn(&errors.step);

    // 实库测试：单元测试再跑一遍，这次带上连接串（postgres.zig 里的实库测试真的执行、解码），
    // 并把渲染出的 SQL（每条 PG 和 MySQL 各一份）记到文件，再拿到两个库上 PREPARE。要先起容器（db.sh）
    const sql_log = ".zig-cache/basalt-sql.log";
    const log_run = b.addRunArtifact(dsl_tests);
    log_run.setCwd(b.path("."));
    log_run.setEnvironmentVariable("BASALT_SQL_LOG", sql_log);
    if (localEnv(b, "BASALT_PG_URL")) |url| log_run.setEnvironmentVariable("BASALT_PG_URL", url);
    log_run.has_side_effects = true;
    // 示例应用的集成测试：带上连接串再跑一遍（表在自己的 basalt_notes schema，和上面的 basalt_it 互不干扰）
    const notes_live = b.addRunArtifact(notes_tests);
    if (localEnv(b, "BASALT_PG_URL")) |url| notes_live.setEnvironmentVariable("BASALT_PG_URL", url);
    notes_live.has_side_effects = true;
    const default_psql: []const []const u8 = &.{ "wsl", "-d", "Debian", "-e", "docker", "exec", "-i", "basalt-dev-postgres-1", "psql", "-X", "-q", "-U", "postgres", "-d", "basalt", "-f", "-" };
    const default_mysql: []const []const u8 = &.{ "wsl", "-d", "Debian", "-e", "docker", "exec", "-i", "basalt-dev-mysql-1", "sh", "-c", "MYSQL_PWD=\"$MYSQL_ROOT_PASSWORD\" exec mysql -uroot --force" };
    const clients = [_]struct { []const u8, []const []const u8 }{
        .{ "postgres", b.option([]const []const u8, "psql", "跑 psql 的命令（脚本从标准输入进）") orelse default_psql },
        .{ "mysql", b.option([]const []const u8, "mysql", "跑 mysql 客户端的命令（脚本从标准输入进，要带 --force）") orelse default_mysql },
    };
    const test_sql = b.step("test-sql", "单元测试里的 SQL 拿到 PostgreSQL 和 MySQL 容器里校验，示例应用连库跑集成测试");
    test_sql.dependOn(&notes_live.step);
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

/// 不提交的 `.local/db.env`（db.sh 生成）里的一项；没有文件或没有这一项就是 null（实库测试跳过）
fn localEnv(b: *std.Build, key: []const u8) ?[]const u8 {
    b.dependOnFileContents(b.path(".local/db.env"));
    const text = b.root.root_dir.handle.readFileAlloc(b.graph.io, ".local/db.env", b.graph.arena, .limited(64 << 10)) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, line[0..eq], key)) return line[eq + 1 ..];
    }
    return null;
}

/// 本机的 ZLS 装在 %LOCALAPPDATA%\zls\<版本>\zls.exe（和 Zig 0.17 配套的 0.17.0），没有就找 PATH 里的 zls
fn defaultZls(b: *std.Build) []const u8 {
    if (b.graph.environ_map.get("LOCALAPPDATA")) |base| return b.pathJoin(&.{ base, "zls", "0.17.0", "zls.exe" });
    return "zls";
}
