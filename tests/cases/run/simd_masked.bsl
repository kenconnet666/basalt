// 带 mask 的读写和按下标散着读写（syntax.md 第 6.2 节）：#masked_load / #masked_store 处理尾巴上不满一个向量的部分；
// #gather / #scatter 按下标读写（mask 不是的分量取补的值、不写）；切片的 debug 档只查 mask 是的分量
// #output: tail 1 2 3 0 | stored 9 9 9 4
// #output: gather 40 10 30 99 | scatter 7 0 5 0 6
// #output: sum 45
import std.core.io;

const F4 = #Vector(4, f32);
const I4 = #Vector(4, i32);
const U4 = #Vector(4, u32);
const B4 = #Vector(4, bool);

pub fn main() void {
    // 尾巴：只有 3 个，第 4 个不碰
    const xs = [_]i32{ 1, 2, 3 };
    const lanes = I4{ 0, 1, 2, 3 };
    const n: i32 = 3;
    const m: B4 = lanes < #splat(I4, n);
    const t = #masked_load(I4, xs[0..], m);
    io.print($"tail {t[0]} {t[1]} {t[2]} {t[3]}");
    var ys = [_]i32{ 1, 2, 3, 4 };
    #masked_store(ys[0..], #splat(I4, 9), m);
    io.print($" | stored {ys[0]} {ys[1]} {ys[2]} {ys[3]}\n");

    // 按下标读：最后一个分量 mask 不是，取补的值
    const table = [_]f32{ 10, 20, 30, 40 };
    const idx = U4{ 3, 0, 2, 1 };
    const g = #gather(F4, table[0..], idx, B4{ true, true, true, false }, #splat(F4, 99));
    io.print($"gather {g[0]} {g[1]} {g[2]} {g[3]}");
    var out = [_]i32{ 0, 0, 0, 0, 0 };
    #scatter(out[0..], U4{ 4, 2, 0, 1 }, I4{ 6, 5, 7, 8 }, B4{ true, true, true, false });
    io.print($" | scatter {out[0]} {out[1]} {out[2]} {out[3]} {out[4]}\n");

    // 求和：整段按向量，尾巴用 masked_load
    var data: [10]i32 = undefined;
    for (&data, 0..) |*d, i| d.* = i as i32;
    var acc = #splat(I4, 0);
    var i: usize = 0;
    while (i < data.len) : (i += 4) {
        const left = (data.len - i) as i32;
        acc += #masked_load(I4, data[i..], lanes < #splat(I4, left));
    }
    io.print($"sum {#reduce_add(acc)}\n");
}
