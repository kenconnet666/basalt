// 先加载测试动态库，在调用之前停住，检查调试器能找到刚加载的 C 函数。
import std.io;
import std.sys;
import std.core.mem;

@inline(.never)
fn before_call(add: *fn (i32) i32, value: i32) i32 {
    return add(value);
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    var args = io.process.args(a) catch |err| return err;
    var lib = sys.Library.open(args.list[1]) catch |err| { args.deinit(a); return err; };
    const add = lib.symbol(*fn (i32) i32, "bridge_add") orelse { lib.deinit(); args.deinit(a); return error.no_symbol; };
    const n = before_call(add, 40);
    io.println($"result {n}");
    lib.deinit();
    args.deinit(a);
}
