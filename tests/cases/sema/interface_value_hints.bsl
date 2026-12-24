// 要接口的值、给了东西本身：说接口值要显式写 as、从指针转；不满足接口的说差在哪。try 后面又接 catch：说 try 已经把错误交出去了
const Shape = interface {
    fn area(self: *const Self) f64;
};

const Circle = struct {
    r: f64,

    pub fn area(self: *const Circle) f64 {
        return 3.14 * self.r * self.r;
    }
};

const Blob = struct { w: f64 };

fn total(shapes: []const Shape) f64 {
    var t: f64 = 0;
    for s in shapes { t += s.area(); }
    return t;
}

fn parse(s: []const u8) !i32 {
    if (s.len == 0) return error.empty;
    return 1;
}

pub fn run() !f64 {
    const c = Circle{ .r = 1 };
    var b = Blob{ .w = 1 };
    b.w = 2;
    const s1: Shape = c; // #error(S002): expected Shape, found Circle: an interface value points at the thing (it holds no copy) and is made with 'as', write '&c as Shape'
    const s2: Shape = &c; // #error(S002): expected Shape, found *const Circle: an interface value is made with 'as', write '&c as Shape'
    const s3: Shape = &b; // #error(S002): expected Shape, found *Blob: Blob doesn't satisfy Shape: it has no method 'area' of type fn (*const Blob) f64
    const s4: Shape = Circle{ .r = 2 }; // #error(S002): expected Shape, found Circle: an interface value points at the thing (it holds no copy): keep this in a variable and write '&x as Shape'
    const ok = &c as Shape;
    const n = try parse("1") catch 0; // #error(S002): 'catch' needs an error union on the left, found i32: the 'try' before it already returned the error; write one of the two, 'f() catch other' to handle it here
    _ = n;
    return total(&.{ s1, s2, s3, s4, ok });
}
