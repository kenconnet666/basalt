// 键值库、数据库浏览器撞上的（2026-12-28）：换个名字看形参不算漏放；.名字(…) 没有时列出造得出这个类型的；变体太多时先列带值的
import std.core.collections.{List};
import std.core.time;

const Size = union(enum) { auto, full, a1, a2, a3, a4, a5, a6, a7, a8, a9, px: f32, rem: f32, pct: f32 };
const Cell = union(enum) { none, int: i64, text: []const u8 };

fn shown(r: ?List(i32), s: List(i32)) usize {
    const x = r ?? return 0;
    const y = s;
    return x.items.len + y.items.len;
}

fn wait(d: time.Duration) void {
    _ = d;
}

fn trimmed(v: Cell) Cell {
    return switch (v) {
        .text => |t| .{ .text = t[1..] },
        else => |x| .{ .int = #size_of(#TypeOf(x)) as i64 }, // #error(S002): '.none' carries no value: 'else => |x|' takes what each of the other variants holds
    };
}

pub fn main() void {
    wait(.ms(5)); // #error(S012): what makes one is '.from_ns(…)', '.from_us(…)', '.from_ms(…)'
    const s: Size = .{ .percent = 100 }; // #error(S012): Size has no variant 'percent' (it has px, rem, pct, …)
    _ = s;
    _ = shown(null, undefined);
    _ = trimmed(.none);
}
