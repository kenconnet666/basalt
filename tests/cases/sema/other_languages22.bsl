// 照 JS、Rust、Swift 写的解构：说这里怎么写、带改法，名字照样认（不连带报“不认识”）
const P = struct { x: i32 = 0, y: i32 = 0 };

pub fn main() void {
    const p = P{};
    const { x, y: w } = p; // #error(P001): taking a struct apart is written '.{ .x, .y }'
    const [a, _] = [2]i32{ 1, 2 }; // #error(P001): taking a tuple or an array apart is written '.{ a, b }'
    const (c, d) = .{ 1 as i32, 2 as i32 }; // #error(P001): taking a tuple or an array apart is written '.{ a, b }'
    if (x + w + a + c + d == 0) return;
}
