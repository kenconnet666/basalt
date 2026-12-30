// #output: dropped from 100 m: 44.3 m·s^-1 (159 km/h), 78453 m^2·kg·s^-2
// #output: 90 true 8
// 带单位的数：量纲是编译期的结构体参数，返回类型在签名里算（Quantity(d.mul(e))），运算符按别的实例推断（写物理计算撞到的）
import std.core.fmt;
import std.io;

/// 七个基本量里用到的几个，各是几次方
const Dim = struct {
    m: i8 = 0,
    kg: i8 = 0,
    s: i8 = 0,
    a: i8 = 0,
    k: i8 = 0,

    fn mul(self: Dim, o: Dim) Dim {
        return .{ .m = self.m + o.m, .kg = self.kg + o.kg, .s = self.s + o.s, .a = self.a + o.a, .k = self.k + o.k };
    }

    fn inverse(self: Dim) Dim {
        return .{ .m = -self.m, .kg = -self.kg, .s = -self.s, .a = -self.a, .k = -self.k };
    }

    fn half(comptime self: Dim) Dim {
        for f in #fields(Dim) {
            if (#field(self, f.name) % 2 != 0) #compile_error("the square root of a unit with an odd power");
        }
        return .{ .m = self.m / 2, .kg = self.kg / 2, .s = self.s / 2, .a = self.a / 2, .k = self.k / 2 };
    }

    fn text(comptime self: Dim) []const u8 {
        comptime var out: []const u8 = "";
        for f in #fields(Dim) {
            const n = #field(self, f.name);
            if (n == 0) continue;
            const one = if (n == 1) f.name else $"{f.name}^{n}";
            out = if (out.len == 0) one else out ++ "·" ++ one;
        }
        return out;
    }
};

/// 一个有量纲的数
fn Quantity(d: Dim) type {
    return struct {
        si: f64, // 按国际单位存

        fn of(x: f64, unit: Self) Self { return .{ .si = x * unit.si }; }

        /// 用 unit 当单位是多少
        fn in(self: Self, unit: Self) f64 { return self.si / unit.si; }

        fn operator+(x: Self, y: Self) Self { return .{ .si = x.si + y.si }; }
        fn operator-(x: Self, y: Self) Self { return .{ .si = x.si - y.si }; }
        fn operator-(x: Self) Self { return .{ .si = -x.si }; }
        fn operator*(x: Self, k: f64) Self { return .{ .si = x.si * k }; }
        fn operator*(k: f64, x: Self) Self { return .{ .si = x.si * k }; }
        fn operator/(x: Self, k: f64) Self { return .{ .si = x.si / k }; }
        fn operator*(x: Self, y: Quantity($e)) Quantity(d.mul(e)) { return .{ .si = x.si * y.si }; }
        fn operator/(x: Self, y: Quantity($e)) Quantity(d.mul(e.inverse())) { return .{ .si = x.si / y.si }; }
        fn operator==(x: Self, y: Self) bool { return x.si == y.si; }
        fn operator<(x: Self, y: Self) bool { return x.si < y.si; }

        fn sqrt(self: Self) Quantity(d.half()) { return .{ .si = #sqrt(self.si) }; }

        fn format(self: Self, w: io.Writer, spec: fmt.Spec) !void {
            try fmt.write_float(w, self.si, spec);
            try w.write(" ");
            try w.write(comptime d.text());
        }
    };
}

const Length = Quantity(.{ .m = 1 });
const Mass = Quantity(.{ .kg = 1 });
const Time = Quantity(.{ .s = 1 });
const Speed = Quantity(.{ .m = 1, .s = -1 });
const Acceleration = Quantity(.{ .m = 1, .s = -2 });
const Force = Quantity(.{ .kg = 1, .m = 1, .s = -2 });
const Energy = Quantity(.{ .kg = 1, .m = 2, .s = -2 });

const m = Length{ .si = 1 };
const km = Length{ .si = 1000 };
const s = Time{ .si = 1 };
const h = Time{ .si = 3600 };
const kg = Mass{ .si = 1 };
const N = Force{ .si = 1 };
const J = Energy{ .si = 1 };
const g = Acceleration{ .si = 9.80665 };

/// 从 height 掉下来，落地多快
fn landing_speed(height: Length) Speed {
    return (height * g * 2).sqrt();
}

fn kinetic(mass: Mass, v: Speed) Energy {
    return mass * v * v * 0.5;
}

pub fn main() void {
    const drop = 100 * m;
    const v = landing_speed(drop);
    io.println($"dropped from {drop:.0}: {v:.1} ({v.in(km / h):.0} km/h), {kinetic(80 * kg, v):.0}");
    const fast = 90 * km / h;
    io.println($"{fast.in(km / h):.0} {fast < 100 * km / h and 2 * kg * g < 20 * N and J == N * m} {#size_of(Speed)}");
}
