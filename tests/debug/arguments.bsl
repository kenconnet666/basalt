// 参数和退出码由 debug.py 验证。保留空参数、空白、转义和 UTF-8。
import std.io.process;
import std.thread;
import std.io;
import std.core.mem;

extern fn bs_debugger_present() bool;
extern fn bs_stop_in_debugger() void;

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len == 2 and args.list[1] == "debugging") {
        const present = bs_debugger_present();
        bs_stop_in_debugger();
        if (present) process.exit(42);
        return;
    }
    if (args.list.len == 2 and args.list[1] == "wait") {
        io.println("ready");
        try io.stdout().flush();
        for _ in [0..300) { thread.sleep(.from_ms(100)); }
        return;
    }
    if (args.list.len == 2 and args.list[1] == "echo") { // 一行一行读标准输入，读到什么说什么，读完退出码 9
        io.println("ready");
        try io.stdout().flush();
        var buf: [256]u8 = undefined;
        var lines = io.BufferedReader.init(io.stdin(), &buf);
        var line_buf: [256]u8 = undefined;
        while (try lines.read_line(&line_buf)) |line| {
            io.println($"got {line}");
            try io.stdout().flush();
        }
        io.println("end of input");
        try io.stdout().flush();
        process.exit(9);
    }
    if (args.list.len == 6 and args.list[1] == "" and args.list[2] == "a b" and args.list[3] == "x\"y" and args.list[4] == "end \\" and args.list[5] == "中文") process.exit(37);
    process.exit(2);
}
