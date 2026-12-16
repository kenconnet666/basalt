// #release
// #output: resize ok
// 跨过小块上限后，释放时要按新大小找到正确的分配器。
import builtin;
import std.core.mem;
import std.heap;
import std.io;

pub fn main() anyerror!void {
    const a = heap.gpa();
    const limit: usize = 8192;
    const p = a.alloc(limit + 1, 1) orelse return error.out_of_memory;
    const shrunk = a.resize(p, limit + 1, limit, 1);
    if (shrunk and builtin.sanitize == .none) #panic("system block became a page block");
    a.free(p, if (shrunk) limit else limit + 1, 1);

    var data = mem.alloc(a, u8, limit + 1) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        data[0] = 11;
        data[limit - 1] = 22;
        data = mem.realloc(a, data, limit) catch |err| break :finish err;
        #expect(data[0] == 11 and data[limit - 1] == 22) catch |err| break :finish err;
        data = mem.realloc(a, data, limit + 1) catch |err| break :finish err;
        #expect(data[0] == 11 and data[limit - 1] == 22) catch |err| break :finish err;
        data = mem.realloc(a, data, 1) catch |err| break :finish err;
        #expect(data[0] == 11) catch |err| break :finish err;
        io.println("resize ok");
        break :finish null;
    };
    mem.free(a, data);
    if (failed_with) |failure| return failure;
}
