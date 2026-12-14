// 带接收者的尾随块的检查（syntax.md 第 13.1 节）：接收者的成员和外面的名字重名要写全 self.x；接收者要是指向结构体、联合、枚举的指针
const H = struct {
    n: i32 = 0,

    pub fn text(self: *H, s: []const u8) void {
        _ = s;
        self.n += 1;
    }
};

inline fn with(h: *H, b: Fn(self: *H) void) void {
    b(h);
}

inline fn with_int(p: *i32, b: Fn(self: *i32) void) void {
    b(p);
}

fn text(s: []const u8) void {
    _ = s;
}

pub fn main() void {
    var h = H{};
    with(&h) {
        text("x"); // #error(S003): is both a member of H (this block's receiver) and a name outside the block
    }
    const k: i32 = 2;
    with(&h) {
        n = k; // 字段 n、外面的局部 k：不重名
        self.text("y");
    }
    with(&h) |x| {
        x.n = k; // 写了 |x|：普通的块参数
    }
    var m: i32 = 0;
    with_int(&m) { // #error(S002): a receiver block's parameter is a pointer to a struct, union or enum
    }
    text("z");
}
