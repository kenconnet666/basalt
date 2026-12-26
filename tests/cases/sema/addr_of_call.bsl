// &f(x) 只给 *const T（改临时值没有意义），不能返回出去；字面量照旧不行。方法也一样：只读的能接在临时值后面，要改 self 的不行
const Point = struct {
    x: i32,

    fn bump(self: *Point) void {
        self.x += 1;
    }

    fn twice(self: *const Point) i32 {
        return self.x * 2;
    }
};

fn point(x: i32) Point {
    return .{ .x };
}

fn change(p: *Point) void {
    p.x = 1;
}

fn escape() *const Point {
    return &point(1); // #error(S031): points at a temporary
}

pub fn main() void {
    change(&point(2)); // #error(S002): expected *Point, found *const Point
    _ = &5; // #error(S016): or of what a call gives
    _ = &point; // #error(S016): a function is already a value
    _ = escape();
    _ = point(3).twice(); // 只读的方法能接在临时值后面
    point(3).bump(); // #error(S016): the change would be lost
}
