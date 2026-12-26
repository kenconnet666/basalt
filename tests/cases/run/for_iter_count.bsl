// 迭代器旁边数数：for x, i in it, [0..)；数在前面、从别的数起、continue 和 break、容器的 iter()、有 deinit 的临时迭代器
// #output: 1:a 2:b 3:c
// #output: 0:a 2:c
// #output: 10:x
// #output: 3 closed
import std.io;
import std.core.mem;
import std.core.collections.{Set};

const Count = struct {
    left: u32,
    pub fn next(self: *Count) ?u32 {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.left;
    }
    pub fn deinit(self: *Count) void { _ = self; io.println("closed"); }
};

pub fn main() void {
    const text = "a\nb\nc";
    for line, n in text.lines(), [1..) { io.print($"{if (n > 1) " " else ""}{n}:{line}"); }
    io.println("");
    for i, line in [0..), text.lines() {
        if (i == 1) continue;
        io.print($"{if (i > 0) " " else ""}{i}:{line}");
    }
    io.println("");
    var s: Set([]const u8) = .{};
    defer s.deinit(mem.c_allocator());
    _ = s.put(mem.c_allocator(), "x");
    for k, i in s, [10 as u8..) { io.println($"{i}:{k}"); }
    for left, i in (Count{ .left = 9 }), [0..) {
        if (i == 3) { io.print($"{i} "); break; }
        _ = left;
    }
}
