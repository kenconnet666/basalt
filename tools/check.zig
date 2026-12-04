//! 单元测试之外的三类检查（用户 2026-12-03 定：优先代码提示好的方案，写法要能直接补全）。
//!
//! - completion：起 ZLS，打开探针文件，在每个写了 `// complete` 的行上（光标放在注释前最后一个点后面）请求补全：
//!   `// complete: a, b` 要求补全里有列出的每一项，`// complete-exact: a, b` 要求一项不多一项不少，
//!   `// complete-none` 要求没有补全。每次只留一个探针行（别的注释掉），免得好几处半句互相干扰解析。
//! - errors：用例文件里每段以 `// case: 名字` 开头、带一行 `// error: 报错里的一段`，第一段之前的是公共开头；
//!   每段拼上开头单独写成一个文件（放在用例文件旁边，相对 @import 才解析得到），`zig test -fno-emit-bin` 编译，
//!   要求编译失败且第一条报错里有那一段。
//! - sql：读单元测试记下的某个方言的 SQL（testing.logSql），在一个临时 schema / 库里建表，每句 `PREPARE` 一次
//!   （库要解析、查表名列名，PG 还推参数类型；都不执行），脚本从标准输入交给给定的 psql / mysql 命令，按报错的行号对回语句。
//!
//! zig build test-completion（-Dzls=<zls.exe>，默认 %LOCALAPPDATA%\zls\0.17.0\zls.exe）、zig build test-errors、zig build test-sql。

const std = @import("std");

pub fn main(init: std.process.Init) !void {
    // 检查没过已经逐条打印了，不要再打栈
    run(init) catch |err| if (err == error.CheckFailed) std.process.exit(1) else return err;
}

fn run(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 5 and std.mem.eql(u8, args[1], "completion")) return completion(init.io, arena, args[2], args[3], args[4]);
    if (args.len == 4 and std.mem.eql(u8, args[1], "errors")) return compileErrors(init.io, init.gpa, arena, args[2], args[3]);
    if (args.len >= 5 and std.mem.eql(u8, args[1], "sql")) {
        const db = std.meta.stringToEnum(Db, args[2]) orelse return error.Usage;
        return sqlCheck(init.io, arena, db, args[3], args[4..]);
    }
    std.debug.print("usage: check completion <zls> <probe.zig> <root> | check errors <zig> <cases.zig> | check sql postgres|mysql <log> <client command...>\n", .{});
    return error.Usage;
}

// ───────── 补全 ─────────

/// 最小的 LSP 客户端：一行一条 JSON-RPC，带 Content-Length 头。服务端发来的请求一律回 null。
const Lsp = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    stdin: std.Io.File,
    reader: std.Io.File.Reader,
    next_id: i64 = 0,

    fn send(self: *Lsp, msg: anytype) !void {
        const body = try std.json.Stringify.valueAlloc(self.arena, msg, .{});
        var head: [64]u8 = undefined;
        try self.stdin.writeStreamingAll(self.io, try std.mem.print(&head, "Content-Length: {d}\r\n\r\n", .{body.len}));
        try self.stdin.writeStreamingAll(self.io, body);
    }

    const jsonrpc: []const u8 = "2.0";

    fn notify(self: *Lsp, method: []const u8, params: anytype) !void {
        try self.send(.{ .jsonrpc = jsonrpc, .method = method, .params = params });
    }

    fn request(self: *Lsp, method: []const u8, params: anytype) !std.json.Value {
        self.next_id += 1;
        const id = self.next_id;
        try self.send(.{ .jsonrpc = jsonrpc, .id = id, .method = method, .params = params });
        while (true) {
            const msg = try self.read();
            if (msg != .object) continue;
            if (msg.object.get("method") != null) {
                if (msg.object.get("id")) |sid| try self.send(.{ .jsonrpc = jsonrpc, .id = sid, .result = null });
                continue;
            }
            const rid = msg.object.get("id") orelse continue;
            if (rid == .integer and rid.integer == id) return msg.object.get("result") orelse .null;
        }
    }

    fn read(self: *Lsp) !std.json.Value {
        const r = &self.reader.interface;
        var len: usize = 0;
        while (true) {
            const line = std.mem.trimEnd(u8, try r.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            const key = "content-length:";
            if (line.len > key.len and std.ascii.eqlIgnoreCase(line[0..key.len], key)) {
                len = try std.fmt.parseInt(usize, std.mem.trim(u8, line[key.len..], " "), 10);
            }
        }
        const body = try r.readAllocAll(self.arena, len);
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena, body, .{});
    }
};

fn fileUri(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const slashed = try arena.dupe(u8, path);
    std.mem.replaceScalar(u8, slashed, '\\', '/');
    return arena.print("file:///{s}", .{std.mem.trimStart(u8, slashed, "/")});
}

const Expect = union(enum) { includes: []const u8, exact: []const u8, none };

fn completion(io: std.Io, arena: std.mem.Allocator, zls: []const u8, probe_arg: []const u8, root_arg: []const u8) !void {
    // 构建传来的是相对路径，URI 要绝对路径
    const probe_path = try std.Io.Dir.cwd().realPathFileAlloc(io, probe_arg, arena);
    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, root_arg, arena);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, probe_path, arena, .limited(1 << 20));
    var child = std.process.spawn(io, .{ .argv = &.{zls}, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore }) catch |err| {
        std.debug.print("cannot start zls ({s}): {t}; pass -Dzls=<path>\n", .{ zls, err });
        return err;
    };
    defer child.kill(io);
    var rbuf: [1 << 16]u8 = undefined;
    var lsp: Lsp = .{ .io = io, .arena = arena, .stdin = child.stdin.?, .reader = child.stdout.?.readerStreaming(io, &rbuf) };

    const uri = try fileUri(arena, probe_path);
    // 空的匿名字面量 .{} 是空元组，std.json 写成 []；对象要用声明的空结构体
    const empty = struct {}{};
    _ = try lsp.request("initialize", .{ .rootUri = try fileUri(arena, root), .capabilities = empty });
    try lsp.notify("initialized", empty);
    try lsp.notify("textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = 1, .text = text } });

    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(arena, std.mem.trimEnd(u8, l, "\r"));
    var probes: std.ArrayList(usize) = .empty;
    // 探针是代码后面跟的注释；整行是注释的（文件头的说明）不算
    for (lines.items, 0..) |l, i| {
        const is_comment = std.mem.startsWith(u8, std.mem.trimStart(u8, l, " "), "//");
        if (!is_comment and std.mem.find(u8, l, "// complete") != null) try probes.append(arena, i);
    }

    var failed: usize = 0;
    for (probes.items, 0..) |li, k| {
        var doc: std.Io.Writer.Allocating = .init(arena);
        for (lines.items, 0..) |l, j| {
            const other_probe = j != li and std.mem.findScalar(usize, probes.items, j) != null;
            try doc.writer.print("{s}{s}\n", .{ if (other_probe) "//" else "", l });
        }
        try lsp.notify("textDocument/didChange", .{
            .textDocument = .{ .uri = uri, .version = k + 2 },
            .contentChanges = .{.{ .text = doc.written() }},
        });
        const line = lines.items[li];
        const marker = std.mem.find(u8, line, "// complete").?;
        const dot = std.mem.findScalarLast(u8, line[0..marker], '.') orelse {
            std.debug.print("line {d}: no '.' before the probe comment\n", .{li + 1});
            failed += 1;
            continue;
        };
        // LSP 的列是 UTF-16 的个数；探针行的代码部分都在基本平面，按码点数算
        const character = try std.unicode.utf8CountCodepoints(line[0 .. dot + 1]);
        const result = try lsp.request("textDocument/completion", .{
            .textDocument = .{ .uri = uri },
            .position = .{ .line = li, .character = character },
        });
        var labels: std.ArrayList([]const u8) = .empty;
        const items = switch (result) {
            .array => |a| a.items,
            .object => |o| if (o.get("items")) |v| v.array.items else &.{},
            else => &.{},
        };
        for (items) |item| if (item.object.get("label")) |label| try labels.append(arena, label.string);

        const spec = std.mem.trim(u8, line[marker + "// complete".len ..], " ");
        const expect: Expect = if (std.mem.startsWith(u8, spec, "-exact:")) .{ .exact = spec["-exact:".len..] } else if (std.mem.startsWith(u8, spec, "-none")) .none else .{ .includes = std.mem.trimStart(u8, spec, ":") };
        const problem = try judge(arena, expect, labels.items);
        const code = std.mem.trim(u8, line[0..marker], " ");
        if (problem) |msg| {
            failed += 1;
            std.debug.print("FAIL line {d}: {s}\n     {s}\n     got: {s}\n", .{ li + 1, code, msg, try std.mem.join(arena, ", ", labels.items) });
        } else {
            std.debug.print("ok   line {d}: {s} ({d} items)\n", .{ li + 1, code, labels.items.len });
        }
    }
    std.debug.print("completion: {d} probes, {d} failed\n", .{ probes.items.len, failed });
    if (failed > 0) return error.CheckFailed;
}

/// 不合要求时返回说明。
fn judge(arena: std.mem.Allocator, expect: Expect, labels: []const []const u8) !?[]const u8 {
    const has = struct {
        fn f(list: []const []const u8, name: []const u8) bool {
            for (list) |l| if (std.mem.eql(u8, l, name)) return true;
            return false;
        }
    }.f;
    switch (expect) {
        .none => return if (labels.len == 0) null else "expected no completion",
        .includes, .exact => |list| {
            var want: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, list, ", ");
            while (it.next()) |name| try want.append(arena, name);
            var missing: std.ArrayList([]const u8) = .empty;
            for (want.items) |name| if (!has(labels, name)) try missing.append(arena, name);
            if (missing.items.len > 0) return try arena.print("missing: {s}", .{try std.mem.join(arena, ", ", missing.items)});
            if (expect == .exact) {
                var extra: std.ArrayList([]const u8) = .empty;
                for (labels) |l| if (!has(want.items, l)) try extra.append(arena, l);
                if (extra.items.len > 0) return try arena.print("unexpected: {s}", .{try std.mem.join(arena, ", ", extra.items)});
            }
            return null;
        },
    }
}

// ───────── 编译报错 ─────────

const Case = struct { name: []const u8, expect: []const u8, body: []const u8 };

fn compileErrors(io: std.Io, gpa: std.mem.Allocator, arena: std.mem.Allocator, zig: []const u8, cases_path: []const u8) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, cases_path, arena, .limited(1 << 20));
    var prelude: std.Io.Writer.Allocating = .init(arena);
    var cases: std.ArrayList(Case) = .empty;
    var body: ?*std.Io.Writer.Allocating = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "// case:")) {
            const w = try arena.create(std.Io.Writer.Allocating);
            w.* = .init(arena);
            body = w;
            try cases.append(arena, .{ .name = std.mem.trim(u8, trimmed["// case:".len..], " "), .expect = "", .body = "" });
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "// error:") and cases.items.len > 0) {
            cases.items[cases.items.len - 1].expect = std.mem.trim(u8, trimmed["// error:".len..], " ");
            continue;
        }
        try (if (body) |b| &b.writer else &prelude.writer).print("{s}\n", .{line});
        if (body) |b| cases.items[cases.items.len - 1].body = b.written();
    }

    const dir = std.Io.Dir.path.dirname(cases_path) orelse ".";
    const tmp = try std.Io.Dir.path.join(arena, &.{ dir, "_check_case.zig" });
    defer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
    var failed: usize = 0;
    for (cases.items) |c| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = try arena.print("{s}{s}", .{ prelude.written(), c.body }) });
        const res = try std.process.run(gpa, io, .{ .argv = &.{ zig, "test", "-fno-emit-bin", tmp }, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
        defer gpa.free(res.stdout);
        defer gpa.free(res.stderr);
        const compiled = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        const first_error = if (std.mem.find(u8, res.stderr, "error: ")) |at| std.mem.sliceTo(res.stderr[at..], '\n') else "";
        if (compiled) {
            failed += 1;
            std.debug.print("FAIL {s}: compiled, expected an error containing \"{s}\"\n", .{ c.name, c.expect });
        } else if (c.expect.len == 0 or std.mem.find(u8, first_error, c.expect) == null) {
            // 只看第一条报错：别的错误挡在前面时，后面恰好出现期望的那句不算过
            failed += 1;
            std.debug.print("FAIL {s}: expected \"{s}\"\n     got: {s}\n", .{ c.name, c.expect, first_error });
        } else {
            std.debug.print("ok   {s}: {s}\n", .{ c.name, first_error });
        }
    }
    std.debug.print("errors: {d} cases, {d} failed\n", .{ cases.items.len, failed });
    if (failed > 0) return error.CheckFailed;
}

// ───────── 实库校验 ─────────

const Stmt = struct { line: usize, sql: []const u8 };

const Db = enum {
    postgres,
    mysql,

    fn name(db: Db) []const u8 {
        return switch (db) {
            .postgres => "PostgreSQL",
            .mysql => "MySQL",
        };
    }

    /// 报错行 → 脚本行号和原因：PG 是 `psql:<stdin>:行号: ERROR:  …`，MySQL 是 `ERROR 1054 (42S22) at line 行号: …`
    fn parseError(db: Db, l: []const u8) ?struct { usize, []const u8 } {
        switch (db) {
            .postgres => {
                const at = std.mem.find(u8, l, ": ERROR:") orelse return null;
                const colon = std.mem.findScalarLast(u8, l[0..at], ':') orelse return null;
                const n = std.fmt.parseInt(usize, l[colon + 1 .. at], 10) catch return null;
                return .{ n, std.mem.trim(u8, l[at + ": ERROR:".len ..], " ") };
            },
            .mysql => {
                if (!std.mem.startsWith(u8, l, "ERROR ")) return null;
                const at = std.mem.find(u8, l, " at line ") orelse return null;
                const colon = std.mem.findScalarPos(u8, l, at, ':') orelse return null;
                const n = std.fmt.parseInt(usize, l[at + " at line ".len .. colon], 10) catch return null;
                return .{ n, std.mem.trim(u8, l[colon + 1 ..], " ") };
            },
        }
    }
};

fn sqlCheck(io: std.Io, arena: std.mem.Allocator, db: Db, log_path: []const u8, cmd: []const []const u8) !void {
    const log = try std.Io.Dir.cwd().readFileAlloc(io, log_path, arena, .limited(64 << 20));
    var ddl: std.ArrayList([]const u8) = .empty;
    var sqls: std.ArrayList([]const u8) = .empty;
    const ddl_kind = try arena.print("{t}-ddl", .{db});
    var it = std.mem.splitScalar(u8, log, '\n');
    while (it.next()) |line| {
        const tab = std.mem.findScalar(u8, line, '\t') orelse continue;
        const kind = line[0..tab];
        const list = if (std.mem.eql(u8, kind, ddl_kind)) &ddl else if (std.mem.eql(u8, kind, @tagName(db))) &sqls else continue;
        if (!contains(list.items, line[tab + 1 ..])) try list.append(arena, line[tab + 1 ..]);
    }

    // 每句占一行：客户端的报错带脚本行号，按行号对回语句。不用事务：一句失败会让后面全部失败
    var script: std.Io.Writer.Allocating = .init(arena);
    const w = &script.writer;
    const setup = switch (db) {
        .postgres => "SET client_min_messages = warning;\nDROP SCHEMA IF EXISTS basalt_check CASCADE;\nCREATE SCHEMA basalt_check;\nSET search_path = basalt_check;\n",
        .mysql => "DROP DATABASE IF EXISTS basalt_check;\nCREATE DATABASE basalt_check;\nUSE basalt_check;\n",
    };
    try w.writeAll(setup);
    var line_no: usize = std.mem.countScalar(u8, setup, '\n');
    var stmts: std.ArrayList(Stmt) = .empty;
    for (ddl.items) |s| {
        line_no += 1;
        try w.print("{s};\n", .{s});
        try stmts.append(arena, .{ .line = line_no, .sql = s });
    }
    for (sqls.items, 1..) |s, i| {
        line_no += 1;
        switch (db) {
            .postgres => try w.print("PREPARE s{d} AS {s};\n", .{ i, s }),
            // MySQL 的 PREPARE 收一个字符串：单引号和反斜杠要转义
            .mysql => {
                try w.print("PREPARE s{d} FROM '", .{i});
                for (s) |c| switch (c) {
                    '\'' => try w.writeAll("''"),
                    '\\' => try w.writeAll("\\\\"),
                    else => try w.writeByte(c),
                };
                try w.writeAll("';\n");
            },
        }
        try stmts.append(arena, .{ .line = line_no, .sql = s });
    }
    try w.writeAll(switch (db) {
        .postgres => "DEALLOCATE ALL;\nDROP SCHEMA basalt_check CASCADE;\n",
        .mysql => "DROP DATABASE basalt_check;\n",
    });

    const script_path = try arena.print("{s}.{t}.sql", .{ log_path, db });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = script_path, .data = script.written() });
    const input = try std.Io.Dir.cwd().openFile(io, script_path, .{});
    defer input.close(io);
    var child = std.process.spawn(io, .{ .argv = cmd, .stdin = .{ .file = input }, .stdout = .ignore, .stderr = .pipe, .create_no_window = true }) catch |err| {
        std.debug.print("cannot start {s}: {t}\n", .{ cmd[0], err });
        return err;
    };
    var rbuf: [1 << 14]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(io, &rbuf);
    const out = try reader.interface.allocRemaining(arena, .limited(16 << 20));
    const term = try child.wait(io);

    // 后面几行（PG 的 LINE / DETAIL / HINT）属于上一条报错
    var failed: usize = 0;
    var other: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trimEnd(u8, raw, "\r");
        if (l.len == 0) continue;
        const n, const why = db.parseError(l) orelse {
            if (failed > 0 and !std.mem.startsWith(u8, l, "psql:")) std.debug.print("     {s}\n", .{l}) else try other.append(arena, l);
            continue;
        };
        failed += 1;
        const sql = for (stmts.items) |s| {
            if (s.line == n) break s.sql;
        } else "(setup)";
        std.debug.print("FAIL {s}\n     {s}\n", .{ sql, why });
    }
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok or other.items.len > 0) for (other.items) |l| std.debug.print("{s}\n", .{l});
    std.debug.print("sql: {d} statements prepared on {s} ({d} tables), {d} failed\n", .{ sqls.items.len, db.name(), ddl.items.len, failed });
    if (sqls.items.len == 0) {
        std.debug.print("no {t} statements in {s}\n", .{ db, log_path });
        return error.CheckFailed;
    }
    if (failed > 0 or !ok) return error.CheckFailed;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}
