// 类型构造器的编译期实参可以是复合的常量（结构体、元组、数组、切片：同函数的 comptime 参数，按渲染出的键分实例，实例名里写成 .{…} / &.{…}）；
// 参数写了类型的照它查实参（.{ .lo = 1, .hi = 10 } 落到 Range），写 $T 的按常量的类型绑 T；类型里的 comptime { … } 每个实例跑一次；
// 类型里的 error{ … } 别名能当返回类型（以前报 unknown type）
// #output: clamp 3 0 | same true | Clamp(.{…})
// #output: table 6 | tagged 10 7 true
import std.core.io;

const Range = struct { lo: u32, hi: u32 };

pub const Clamp(comptime r: Range) = struct {
    pub const Error = error{out_of_range};

    comptime {
        if (r.lo > r.hi) #compile_error("Clamp: lo > hi");
    }

    pub fn check(v: u32) Error!u32 {
        if (v < r.lo or v > r.hi) return error.out_of_range;
        return v;
    }
};

pub const Table(comptime xs: []const u32) = struct {
    pub fn sum() u32 {
        var s: u32 = 0;
        for (xs) |x| s += x;
        return s;
    }
};

pub const Tagged(comptime t: $T) = struct {
    pub const Value = T;

    pub fn get() Value {
        return t;
    }
};

const A = Clamp(.{ .lo = 1, .hi = 10 });
const B = Clamp(.{ .lo = 1, .hi = 10 }); // 一样的实参是同一个实例
const C = Clamp(.{ .lo = 5, .hi = 6 });

pub fn main() void {
    io.println($"clamp {A.check(3) catch 0} {C.check(3) catch 0} | same {#type_name(A) == #type_name(B)} | {#type_name(A)}");
    const r = Tagged(Range{ .lo = 2, .hi = 10 }).get();
    const pair = Tagged(.{ 7 as u8, true }).get();
    const .{ n, ok } = pair;
    io.println($"table {Table(&.{ 1, 2, 3 }).sum()} | tagged {r.hi} {n} {ok}");
}
