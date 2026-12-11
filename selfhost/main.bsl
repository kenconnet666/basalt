// basalt 自己的外壳的入口：`lsp`（不写时是它）或 `mcp`，都在标准输入输出上。编译器的 C 接口按 BASALT_LIB 或者系统的规矩找
import std.core.io;
import std.core.io.process;
import std.core.mem;
import std.core.log;
import std.lsp;
import std.mcp;
import .capi;
import .lsp_server;
import .mcp_server;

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
    if (what != "lsp" and what != "mcp") {
        log.err($"usage: {args.list[0]} [lsp | mcp]");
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
    return srv.run(&server as lsp.Handler) catch 1;
}
