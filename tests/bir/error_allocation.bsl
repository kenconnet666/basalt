// 一个字节不够容纳 Arena。即使拿到指针只会立即释放，失败也必须可见。
import std.core.mem;

// 分配失败一层层交上去：追踪从 mem.create 里起

fn setup(a: mem.Allocator) !void {
    const arena = mem.create(a, mem.Arena) catch return error.out_of_memory;
    mem.destroy(a, arena);
    return;
}

fn serve(a: mem.Allocator) !void {
    return setup(a);
}

pub fn main() !void {
    var bytes: [1]u8 = undefined;
    var buffer = mem.FixedBuffer.init(&bytes);
    return serve(buffer.allocator());
}
