// 泛型类型的方法只在转成接口时用到：里面报的错一路指到用的人自己那行（2027-01-01，语言服务那一层撞到的）
const Runs = interface { fn run(self: *Self) u32; };

const Box(T: type) = struct {
    of: *T,
    pub fn run(self: *Self) u32 {
        if (comptime !#has_method(T, "go")) #compile_error("it needs a 'go'"); // #error(S029): it needs a 'go'
        return 1;
    }
};

fn start(x: *$T) u32 {
    var b = Box(T){ .of = x };
    return (&b as Runs).run(); // #note: in 'Box(u32).run', called here
}

pub fn main() void {
    var n: u32 = 1;
    _ = start(&n); // #note: in 'start(u32)', used here
}
