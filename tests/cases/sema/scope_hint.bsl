// S109：var x = …; 紧跟着 defer x.deinit(…); 建议写成 scope（syntax.md 第 10.1 节）；之后按值交出去、重新赋值、中间隔着别的语句的不建议
const Buf = struct {
    n: u32 = 0,

    pub fn deinit(self: *Buf, extra: u32) void {
        self.n = extra;
    }
};

fn keep(b: Buf) u32 {
    return b.n;
}

pub fn main() void {
    var a = Buf{}; // #error(S109): declare it with 'scope(1)'
    defer a.deinit(1);
    a.n = 2;

    var b = Buf{};
    defer b.deinit(0);
    _ = keep(b); // 按值交出去：不建议

    var c = Buf{};
    defer c.deinit(0);
    c = Buf{ .n = 3 }; // 重新赋值：不建议

    var d = Buf{};
    d.n = 4;
    defer d.deinit(0); // 中间隔着别的语句：不建议
}
