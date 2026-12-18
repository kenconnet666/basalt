// 日志（std.md 第 5 节）：分级、带模块名（scoped）、带字段（with：值按 JSON 写）、json 格式、按模块的级别、换输出（output）、几个线程同时写不交错
// #output: info: start 3
// #output: warn(net): slow host="a.example" ms=250
// #output: error: bad "quote"
// #output: {"level":"info","scope":"db","msg":"query \"x\"","rows":2}
// #output: {"level":"warn","msg":"tab\tend"}
// #output: debug(net): handshake
// #output: lines 400 ok
import std.io;
import std.diag.log;
import std.core.mem;
import std.core.collections.RawList;
import std.thread;

pub fn main() void {
    run() catch |e| io.println($"error {#error_name(e)}");
}

fn run() !void {
    const a = mem.c_allocator();
    var buf: RawList(u8) = .{};
    defer buf.deinit(a);
    var w = io.ListWriter{ .list = &buf, .a };
    log.output = w.writer();

    log.info($"start {1 + 2}");
    log.debug($"below the level");
    const net = log.scoped("net");
    net.with(.{ .host = "a.example", .ms = 250 as u32 }).warn($"slow");
    log.err($"bad \"quote\"");
    log.format = .json;
    log.scoped("db").with(.{ .rows = 2 as u32 }).info($"query \"x\"");
    log.warn($"tab\tend");
    log.format = .text;
    // 按模块单独设级别：net 放到 debug、db 只要 error
    log.set_scope_level("net", .debug);
    log.set_scope_level("db", .err);
    net.debug($"handshake");
    log.scoped("db").warn($"hidden");
    log.debug($"still hidden");
    io.print(buf.items);

    // 4 个线程各写 100 行：每行都完整（没有交错）
    buf.clear();
    var ts: [4]thread.Thread(void) = undefined;
    for *t, i in &ts, [0..) { t.* = try thread.spawn(a, .{}, spam, .{i}); }
    for *t in &ts { t.join(); }
    var lines: usize = 0;
    var good = true;
    var start: usize = 0;
    for c, i in buf.items, [0..) {
        if (c != '\n') continue;
        const line = buf.items[start..i];
        if (line.len != "info(t0): 0123456789012345678901234567890123456789".len) good = false;
        lines += 1;
        start = i + 1;
    }
    io.println($"lines {lines} {if (good) "ok" else "interleaved"}");
    log.output = null;
}

fn spam(i: usize) void {
    const names = [_][]const u8{ "t0", "t1", "t2", "t3" };
    const lg = log.scoped(names[i]);
    for _ in [0..100) { lg.info($"0123456789012345678901234567890123456789"); }
}
// #not: wasm32（wasm32-wasip1 没有线程；放在最后：上面的行号不变）
