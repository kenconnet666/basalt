// 声明的各种写法（规格 G 3、G 4）：全部应当 0 诊断
pub const TodoId = distinct u32;
pub const List(T: type) = struct {
    items: []T = &.{},
    pub const empty: Self = .{};
};

pub const Mat4 = struct {
    col: [4][4]f32,
    fn operator*(a: Mat4, b: Mat4) Mat4 { return a; }
    fn operator*(m: Mat4, v: [4]f32) [4]f32 { return m.col[0] * v.x; }
    fn operator[](m: *Mat4, i: usize) *[4]f32 { return &m.col[i]; }
    fn operator(x: u32) u32 { return x; } // 叫 operator 的普通函数
};

pub fn top(items: []$T, n: usize, cmp: $F) []T where F: Fn(*const T, *const T) bool, T: Ord {
    return items[0..#min(n, items.len)];
}

extern "user32" fn MessageBeep(kind: u32) i32;
threadlocal var counter: u32 = 0;

pub const Shape = union(enum) {
    circle: f32,
    rect: struct { w: f32, h: f32 },
    empty,
};

pub const Ord = interface {
    use Eq;
    fn operator<(a: Self, b: Self) bool;
    fn max(self: *const Self, other: *const Self) *const Self {
        return if (other.* < self.*) self else other;
    }
};

const E = error { not_found, io };

fn area(s: Shape) f32 {
    return switch (s) {
        .circle => |r| 3.14 * r * r,
        .rect => |.{ .w, .h }| where (w == h) w * w,
        .rect => |r| r.w * r.h,
        .empty => 0,
    };
}

fn loops(xs: []u32) u32 {
    var sum: u32 = 0;
    outer: for (xs, 0..) |x, i| {
        if (x == 0) continue :outer;
        sum += x * i as u32;
    }
    var i: usize = 0;
    while (i < xs.len) : (i += 1) sum +%= xs[i];
    const .{ lo, hi } = bounds(xs);
    .{ lo, hi } = .{ hi, lo };
    return sum orelse 0;
}

@expect_error("a11y.role 由 Button 管理")
test "按钮：调用方不能改受管的角色" {
    const g = ui.headless(testing.allocator);
    g.button("确定", .{ .a11y = .{ .role = .link } });
}

// 旧前缀在类型位置报错，仍能继续解析后面的普通声明。
fn retired() u32 | !ParseError {} // #error(P001): remove the '!' before the enum type
fn negate(x: bool) bool { return !x; }

// 规格 S 16.4：test 声明只在文件顶层，不能 pub / extern / export
test pub const shared = 1; // #error(P001): a 'test' declaration is only for the tests in this file: it can't be 'pub'
const Box = struct {
    test const inner = 1; // #error(P001): 'test' declarations go at the top level of a file
};
