// 写密码库（读写 KeePass 的文件）时撞到的：说错地方的、没给出路的
import std.core.json;
import std.core.mem;
import std.heap;

fn lines(a: mem.Allocator) !void {
    var w = json.Writer.init(a); // #error(S012): JSON isn't written a field at a time: give the whole value
    _ = w;
}

pub fn main() !void {
    try lines(heap.gpa());
    const text = try json.to_text(heap.gpa(), .{ .path = "a/b", .tags = &[_][]const u8{ "x" } });
    defer mem.free(heap.gpa(), text);
    for i in [0 as u64..) { if (i == 3) break; } // #error(S002): to count until a 'break', 'var i: usize = 0; while (true) : (i += 1) { … }'
}
