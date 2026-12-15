// 参数和退出码由 debug.py 验证。保留空参数、空白、转义和 UTF-8。
import std.io.process;
import std.thread;
import std.io;
import std.core.mem;

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len == 2 and args.list[1] == "wait") {
        io.println("ready");
        try io.stdout().flush();
        for (0..300) |_| thread.sleep(.from_ms(100));
        return;
    }
    if (args.list.len == 6 and args.list[1] == "" and args.list[2] == "a b" and args.list[3] == "x\"y" and args.list[4] == "end \\" and args.list[5] == "中文") process.exit(37);
    process.exit(2);
}
