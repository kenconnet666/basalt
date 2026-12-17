// 先加载测试动态库，在调用之前停住，检查调试器能找到刚加载的 C 函数。
import std.io;
import std.sys;
import std.core.mem;

@inline(.never)
fn before_call(add: *fn (i32) i32, value: i32) i32 {
    return add(value);
}

pub fn main() !void {
    const a = mem.c_allocator();
    var args = try io.process.args(a);
    defer args.deinit(a);
    var lib = try sys.Library.open(args.list[1]);
    defer lib.deinit();
    const add = lib.symbol(*fn (i32) i32, "bridge_add"); if (add == null) return error.no_symbol;
    const n = before_call(add, 40);
    io.println($"result {n}");
}
