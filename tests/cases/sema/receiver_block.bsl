// 接收者作为显式参数传入，不能省略或把它的字段当成外层名字。
const H = struct { n: i32 = 0 };
fn with(h: *H, f: Fn(*H) void) void {
    f(h);
}

pub fn main() void {
    var h = H{};
    with(&h, || => {}); // #error(S010): parameter
    with(&h, |x| => {
        x.n = n; // #error(S001): unknown name 'n'
    });
}
