// basalt 自己的外壳的入口：`lsp`（不写时是它）或 `mcp`，都在标准输入输出上。编译器的 C 接口按 BASALT_LIB 或者系统的规矩找。
// `tokens <file.bsl>` / `ast <file.bsl>`：用 basalt 写的词法 / 语法分析一遍，写法同 `basalt dump tokens` / `dump ast`（不要编译器的库）；
// `check <file.bsl>`：用 basalt 写的检查器查一遍，打出诊断、还没移植完的函数（查自举的对照用）
import std.core.io;
import std.core.io.process;
import std.core.mem;
import std.core.log;
import std.core.collections.{List};
import std.lsp;
import std.mcp;
import .capi;
import .lsp_server;
import .mcp_server;
import .syntax.lexer;
import .syntax.ast;
import .syntax.parser;
import .sema.cases;

pub fn main() void {
    const code = serve();
    if (code != 0) process.exit(code); // 没收到 shutdown 就 exit：退出码 1（LSP 的规矩）；用法不对是 2
}

// 跑到客户端说 exit / 输入关掉，给退出码（资源都在这里收尾）
fn serve() u8 {
    const a = mem.c_allocator();
    var args = process.args(a) catch return 1;
    defer args.deinit(a);
    const what: []const u8 = if (args.list.len > 1) args.list[1] else "lsp";
    if (what == "tokens" and args.list.len == 3) return tokens(a, args.list[2]);
    if (what == "ast" and args.list.len == 3) return syntax_tree(a, args.list[2]);
    if (what == "check" and args.list.len == 3) {
        cases.dump_check(a, args.list[2]) catch return 1;
        return 0;
    }
    if (what != "lsp" and what != "mcp") {
        log.err($"usage: {args.list[0]} [lsp | mcp | tokens <file.bsl> | ast <file.bsl> | check <file.bsl>]");
        return 2;
    }
    var cc = capi.Compiler.load(a) catch |e| {
        log.err($"can't load the basalt library (basalt.dll / libbasalt.so; set BASALT_LIB): {#error_name(e)}");
        return 1;
    };
    defer cc.deinit();
    if (what == "mcp") {
        var tools = mcp_server.Tools.init(io.blocking(), a, &cc) catch |e| {
            log.err($"can't open a session: {#error_name(e)}");
            return 1;
        };
        defer tools.deinit();
        var srv = mcp.Server.init(io.blocking(), a, io.stdin(), io.stdout(), .{ .name = "basalt (selfhost)", .version = cc.version() });
        defer srv.deinit();
        srv.run(&tools as mcp.Handler) catch return 1;
        return 0;
    }
    var server = lsp_server.Server.init(io.blocking(), a, &cc) catch |e| {
        log.err($"can't open a session: {#error_name(e)}");
        return 1;
    };
    defer server.deinit();
    var srv = lsp.Server.init(io.blocking(), a, io.stdin(), io.stdout());
    defer srv.deinit();
    srv.info = .{ .name = "basalt (selfhost)", .version = cc.version() };
    return server.serve(&srv) catch 1;
}

// 一行一个记号「行:列 种类 原文」，诊断写到标准错误；列按码点数（同 basalt dump tokens）。有错是 1
fn tokens(a: mem.Allocator, path: []const u8) u8 {
    const text = io.read_file(io.blocking(), a, path) catch |e| {
        log.err($"can't read {path}: {#error_name(e)}");
        return 1;
    };
    defer mem.free(a, text);
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const toks = lexer.lex(a, text, &diags) catch return 1;
    defer mem.free(a, toks);
    var at = Cursor{ .text };
    for (toks) |t| {
        at.seek(t.begin);
        if (t.end > t.begin) io.println($"{at.line}:{at.col} {t.kind} {text[t.begin..t.end]}") else io.println($"{at.line}:{at.col} {t.kind}");
    }
    var where = Cursor{ .text };
    for (diags.list.items) |d| {
        where.seek(d.begin);
        io.stderr().print($"{path}:{where.line}:{where.col}: error[{d.code}]: {d.message}\n") catch {};
    }
    return if (diags.list.items.len > 0) 1 else 0;
}

// 语法树（同 basalt dump ast），诊断写到标准错误。有错是 1
fn syntax_tree(a: mem.Allocator, path: []const u8) u8 {
    const text = io.read_file(io.blocking(), a, path) catch |e| {
        log.err($"can't read {path}: {#error_name(e)}");
        return 1;
    };
    defer mem.free(a, text);
    var arena = mem.Arena.init(a);
    defer arena.deinit();
    var diags = lexer.Diags{ .a };
    defer diags.deinit();
    const m = parser.parse(arena.allocator(), text, &diags);
    var out: List(u8) = .{};
    defer out.deinit(a);
    ast.dump(a, &out, &m) catch return 1;
    io.stdout().write(out.items) catch return 1;
    var where = Cursor{ .text };
    for (diags.list.items) |d| {
        where = Cursor{ .text };
        where.seek(d.begin);
        io.stderr().print($"{path}:{where.line}:{where.col}: error[{d.code}]: {d.message}\n") catch {};
    }
    return if (diags.list.items.len > 0) 1 else 0;
}

// 字节位置 → 行、列（都从 1 数，列只数每个码点的第一个字节）；只往后走
const Cursor = struct {
    text: []const u8,
    pos: u32 = 0,
    line: u32 = 1,
    col: u32 = 1,

    fn seek(self: *Cursor, to: u32) void {
        while (self.pos < to and self.pos < self.text.len) : (self.pos += 1) {
            const ch = self.text[self.pos];
            if (ch == '\n') {
                self.line += 1;
                self.col = 1;
            } else if ((ch & 0xC0) != 0x80) {
                self.col += 1;
            }
        }
    }
};
