// 左边的类型不明（前面报过了）：and 后面、while 里 is 取的名字照样登记，不接着报“不认识”
import std.io;

fn f() usize {
    const v = nowhere.get(); // #error(S001): unknown name 'nowhere'
    if (v == 3 and v is .list y) return y.len;
    if (v != null and v is .list y and y.len > 2) return y.len;
    while (v != null and v is .item z) return z;
    const w = if (v != null and v is .n k) k else 0;
    return w;
}

pub fn main() void { io.println($"{f()}"); }
