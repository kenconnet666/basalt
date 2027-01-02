// 照会用的人写真程序撞出来的（2027-01-01）：跳台游戏
import std.core.mem;

fn nearer(best: *f32, d0: f32) f32 {
    var d = d0;
    if (d < best.*) mem.swap(f32, best, &d); // #error(S012): it's written '.{ best.*, d } = .{ d, best.* }'
    return d;
}

pub fn main() void {
    var x: f32 = 2;
    _ = nearer(&x, 1);
}
