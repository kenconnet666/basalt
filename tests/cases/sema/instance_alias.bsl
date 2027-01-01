// 实参里有结构体的值的泛型实例，报错里叫它的别名；返回类型里算出来的 #compile_error 说是谁用的
const Dim = struct {
    m: i8 = 0,
    kg: i8 = 0,
    a: i8 = 0,
    s: i8 = 0,

    fn half(comptime self: Dim) Dim {
        if (self.m % 2 != 0) #compile_error("no square root"); // #error(S029): no square root
        return .{ .m = self.m / 2, .kg = self.kg / 2, .a = self.a / 2, .s = self.s / 2 };
    }
};

fn Quantity(d: Dim) type {
    return struct {
        si: f64,

        fn operator+(x: Self, y: Self) Self { return .{ .si = x.si + y.si }; }
        fn sqrt(self: Self) Quantity(d.half()) { return .{ .si = self.si }; }
    };
}

const Length = Quantity(.{ .m = 1 });
const Time = Quantity(.{ .s = 1 });

fn wait(t: Time) void { _ = t; }

fn twice(n: usize) usize { return n * 2; }
fn wait_ms(ms: usize = twice(5)) usize { return ms; } // #error(S024): to run a function then, write 'comptime f(…)'

pub fn main() void {
    _ = wait_ms();
    const l = Length{ .si = 3 };
    const N = Time{ .si = 2 }; // 一个字母的不管大小写
    _ = l + N; // #error(S012): Length has no 'operator+' taking Time (it takes Length)
    wait(l); // #error(S002): expected Time, found Length
    _ = l.sqrt();
}
