// {e.l}，e.l 是 *Expr、Expr 写了 format：和 e.l.format(w) 一样穿过指针（2026-12-26）
// #output: ((1 + 2) + (1 + 2)) (1 + 2)
// #output: 7
// #output: 12.50 12.50 CNY
import std.core.fmt;
import std.io;

const Expr = union(enum) {
    num: i32,
    add: struct { l: *const Expr, r: *const Expr },

    pub fn format(self: *const Expr, w: io.Writer) !void {
        switch (self.*) {
            .num => |n| try w.print($"{n}"),
            .add => |e| try w.print($"({e.l} + {e.r})")
        }
    }
};

const Money = struct {
    cents: i64,

    pub fn format(self: Money, w: io.Writer, spec: fmt.Spec) !void {
        try w.print($"{self.cents as f64 / 100:.2}");
        if (spec.width > 9) try w.write(" CNY");
    }
};

pub fn main() !void {
    const one = Expr{ .num = 1 };
    const two = Expr{ .num = 2 };
    const sum = Expr{ .add = .{ .l = &one, .r = &two } };
    var all = Expr{ .add = .{ .l = &sum, .r = &sum } };
    const p = &all;
    io.println($"{p} {sum}");
    p.* = .{ .num = 7 };
    io.println($"{p}");
    const m = Money{ .cents = 1250 };
    const q = &m;
    io.println($"{q} {q:10}");
}
