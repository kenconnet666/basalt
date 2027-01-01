// 函数返回 struct 的泛型类型：方法里的错说出是哪一行、拿什么类型造的（直接写 Name(T: type) = struct 的本来就说）
fn Pair(T: type) type {
    return struct {
        a: T, b: T,

        fn bigger(self: *const Self) T { return if (self.a < self.b) self.b else self.a; } // #error(S002): can't compare []const u8 with '<'
    };
}

pub fn main() void {
    const p = Pair([]const u8){ .a = "x", .b = "y" }; // #note: in the instance 'Pair([]const u8).bigger' made here
    _ = p.bigger(); // #note: in 'Pair([]const u8).bigger', called here
    const q = Pair(i32){ .a = 1, .b = 2 };
    _ = q.bigger();
}
