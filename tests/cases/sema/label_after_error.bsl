// 循环的序列错了：里头跳到它的 continue :outer 不再跟一条“没有这个标签”
fn odd(x: u32) ?u32 { return if (x & 1 == 1) x else null; }

pub fn main() void {
    var n: u32 = 0;
    outer: for x in missing { // #error(S001): unknown name 'missing'
        for k in [0 as u32 .. 2) {
            n += odd(k) ?? continue :outer;
            if (n > 3) break :outer;
        }
        _ = x;
    }
}
