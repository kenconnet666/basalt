// 指针按元素前进、后退，在尾后一位回退，运行期与编译期一致。
// #release
fn walk() u32 {
    const xs = [_]u32{ 11, 22, 33, 44 };
    const view = xs[1..];
    var p = view.ptr;
    p += view.len;
    p -= 2;
    const tail = p[0];
    const middle = (p - 1)[0..1];
    return tail + (middle.ptr - 1)[0];
}

pub fn main() void {
    const expected = comptime walk();
    if (expected != 44 or walk() != expected) #panic("wrong pointer offset");
}
