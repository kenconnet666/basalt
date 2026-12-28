// 带着错误退出时说清是哪个文件、哪个程序、哪个地址；处理掉的错误说的不带到后面去
// #not: wasm32（wasm 上不记）
// #release
// #exit: 1
// #output: error.not_found: 'no/such/second.txt'
// #output: no/such/first.txt
// #output: ok 7
// #output: first: code 1
// #output: other: code 2
// #output: unique: 自己附的一句，四十个字节装
// #output: 127.0.0.1:80 10.0.0.1 [::1]:8080 fe80::1 2001:db8:0:1::ff 1:0:3:4:5:6:7:8 ::
import std.core.fmt;
import std.diag;
import std.io;
import std.io.{Address};

fn quiet() void {
    _ = io.blocking().stat("no/such/first.txt") catch return;
}

fn open_it() !void {
    errdefer quiet(); // 清理里又出了一次错、处理掉了：不盖掉原来那个
    const f = try io.blocking().open("no/such/second.txt", .{});
    io.blocking().close(f);
}

fn named() !void {
    errdefer diag.error_about("自己附的一句，四十个字节装不下");
    return error.unique;
}

// return switch / if 的一支里写着的错误也是新出的：附的话跟着换，不停在上一次的
fn picked(code: u32) !u32 {
    var buf: [16]u8 = undefined;
    errdefer if (fmt.buf_print(&buf, $"code {code}")) |s| diag.error_about(s) else |_| {};
    return switch (code) {
        0 => 7,
        1 => if (buf.len == 16) error.first else error.never,
        else => error.other,
    };
}

pub fn main() !void {
    for s in [_][]const u8{
        "127.0.0.1:80", "10.0.0.1", "[::1]:8080", "fe80:0:0:0:0:0:0:1", "2001:db8:0:1:0:0:0:ff", "1:0:3:4:5:6:7:8", "::"
    } {
        io.print($"{if (s == "127.0.0.1:80") "" else " "}{Address.parse(s).!}");
    }
    io.println("");
    quiet();
    var buf: [40]u8 = undefined;
    if (io.blocking().stat("no/such/first.txt")) |_| {} else |_| io.println(diag.error_said(&buf));
    named() catch |e| io.println($"{e}: {diag.error_said(&buf)}");
    for code in [0 as u32 .. 3) {
        if (picked(code)) |v| io.println($"ok {v}") else |e| io.println($"{e}: {diag.error_said(&buf)}");
    }
    try open_it();
}
