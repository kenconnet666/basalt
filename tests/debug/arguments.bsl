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
    const failed_with: ?anyerror = finish: {
    if (args.list.len == 2 and args.list[1] == "debugging") {
        const present = bs_debugger_present();
        bs_stop_in_debugger();
        if (present) process.exit(42);
        break :finish null;
    }
    if (args.list.len == 2 and args.list[1] == "wait") {
        io.println("ready");
        io.stdout().flush() catch |err| break :finish err;
        for (0..300) |_| thread.sleep(.from_ms(100));
        break :finish null;
    }
    if (args.list.len == 6 and args.list[1] == "" and args.list[2] == "a b" and args.list[3] == "x\"y" and args.list[4] == "end \\" and args.list[5] == "中文") process.exit(37);
    process.exit(2);
        break :finish null;
    };
    args.deinit(a);
    if (failed_with) |failure| return failure;
}
