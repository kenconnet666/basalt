// 参数和退出码由 debug.py 验证。保留空参数、空白、转义和 UTF-8。
import std.io.process;
import std.thread;
import std.io;
import std.core.mem;

extern fn bs_debugger_present() bool;
extern fn bs_stop_in_debugger() void;

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = process.args(a) catch |err| return err;
    if (args.list.len == 2 and args.list[1] == "debugging") {
        const present = bs_debugger_present();
        bs_stop_in_debugger();
        if (present) process.exit(42);
        args.deinit(a);
        return;
    }
    if (args.list.len == 2 and args.list[1] == "wait") {
        io.println("ready");
        io.stdout().flush() catch |err| { args.deinit(a); return err; };
        for _ in [0..300) { thread.sleep(.from_ms(100)); }
        args.deinit(a);
        return;
    }
    if (args.list.len == 6 and args.list[1] == "" and args.list[2] == "a b" and args.list[3] == "x\"y" and args.list[4] == "end \\" and args.list[5] == "中文") process.exit(37);
    process.exit(2);
    args.deinit(a);
}
