// 一个字节不够容纳 Arena。即使拿到指针只会立即释放，失败也必须可见。
import std.core.mem;

const ServiceError = enum { out_of_memory };

fn setup(a: mem.Allocator) void | !ServiceError {
    const arena = mem.create(a, mem.Arena) catch return error.out_of_memory;
    mem.destroy(a, arena);
    return;
}

fn serve(a: mem.Allocator) void | !ServiceError {
    return setup(a);
}

pub fn main() void | !ServiceError {
    var bytes: [1]u8 = undefined;
    var buffer = mem.FixedBuffer.init(&bytes);
    return serve(buffer.allocator());
}
