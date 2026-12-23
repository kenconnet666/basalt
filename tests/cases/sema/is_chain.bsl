// x is T 名字 只能写在条件里 and 串着的位置：别处不一定成立，取不了名字
const Shape = union(enum) { circle: f32, none };

fn use(b: bool) void { _ = b; }

pub fn main() void {
    const s = Shape{ .circle = 1 };
    const o: ?i32 = 3;
    if (s is .circle r and r > 0) {}
    if (s is .circle r or s is .none) { // #error(S002): 'r' can only be named where the test has to hold
        _ = r; // #error(S001): unknown name 'r'
    }
    if (!(s is .circle r)) {} // #error(S002): 'r' can only be named where the test has to hold
    use(s is .circle r); // #error(S002): 'r' can only be named where the test has to hold
    if (o is i32 n and n > 2) {} else {
        _ = n; // #error(S001): unknown name 'n'
    }
    if (o is i32 n and s is .none x) { _ = x; } // #error(S002): carries no value to bind
    if (o is i32 o and o > 1) {} // #error(S003): 'o' shadows another local
}
