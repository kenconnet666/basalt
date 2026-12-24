// 控制流：出 SPIR-V 之前先整理成结构化的（selfhost/llvm/target.bsl 的 structure），下面两种原来过不了 spirv-val——
// 内联进几层 if 里的提前 return（exits the selection … but not via a structured exit）；
// 循环里的 break 加上循环前算一次的值（公共子表达式提到前面的块、插在 OpSelectionMerge 和分支之间）。
// 界面库画边框和字形的着色器就是这两种写法。
// 还有 if (x < 0) -y else y（x 是个乘积、别处还用着它的绝对值）：LLVM 23 的 SPIR-V 后端把它认成 FaceForward 时删多了指令、
// 符号也反了，出来的模块里有没定义的 id——编译器把那条合并规则关了（selfhost/llvm/target.bsl 的 init）。界面库算阴影的误差函数是这个写法。
//     basalt build tests/spirv/flow.bsl --target=spirv-vulkan
//     spirv-val --target-env vulkan1.3 basalt-out/bin/spirv-vulkan-debug/flow.spv
import std.gpu;

const F2 = #Vector(2, f32);
const F4 = #Vector(4, f32);

pub const Item = struct { a: F4, b: F4 };

@group(0) @binding(0) var items: gpu.Buffer(Item) = undefined;
@group(0) @binding(1) var words: gpu.Buffer(u32) = undefined;

pub const Varying = struct { at: F2, index: u32 };

@vertex
pub fn vs() Varying {
    const v = gpu.vertex_index();
    const x: f32 = if (v == 1) 3.0 else -1.0;
    const y: f32 = if (v == 2) 3.0 else -1.0;
    gpu.position(F4{ x, y, 0.0, 1.0 });
    return .{ .at = F2{ x, y }, .index = gpu.instance_index() };
}

// 提前 return 的小函数，下面在一串 if / else if 的每一支里各调一次
fn side(ox: f32, oy: f32, nx: f32, ny: f32, p: F2) f32 {
    const dx = nx - ox;
    const dy = ny - oy;
    const len = #sqrt(dx * dx + dy * dy);
    if (len < 0.0001) return 0.0;
    return (dx * (p[1] - oy) - dy * (p[0] - ox)) / len;
}

fn pick(q: Item, p: F2) F4 {
    const right = p[0] > 0.0;
    const low = p[1] > 0.0;
    var one = q.a;
    var two = q.b;
    var d: f32 = 0.0;
    if (!low and !right) {
        d = -side(q.a[0], q.a[1], q.b[0], q.b[1], p);
    } else if (!low) {
        two = q.a;
        d = side(q.a[2], q.a[1], q.b[2], q.b[1], p);
    } else if (right) {
        one = q.b;
        d = -side(q.a[2], q.a[3], q.b[2], q.b[3], p);
    } else {
        one = q.b;
        two = q.a;
        d = side(q.a[0], q.a[3], q.b[0], q.b[3], p);
    }
    const w = #min(#max(0.5 + d, 0.0), 1.0);
    return one * #splat(F4, w) + two * #splat(F4, 1.0 - w);
}

// 循环里提前退出；base + 32768 在循环前算一次
fn walk(base: i32, count: i32, x: f32, flip: bool) f32 {
    const leftward = x < 0.0;
    const list = (if (leftward) base else base + count) + 32768;
    var sum: f32 = 0.0;
    for i in [0..count) {
        const w = words[(list + i) as u32];
        var v = (w & 0xffff) as f32 * 0.25;
        if (flip) v = (w >> 16) as f32 * 0.25;
        if (leftward) {
            if (v - x > 0.5) break;
        } else {
            if (v - x < -0.5) break;
        }
        if ((w & 1) != 0) sum += v;
        if (w > 0x8000_0000) sum -= v * 0.5;
    }
    if (leftward) sum = -sum;
    return sum;
}

// 带符号的：按 x 的绝对值算一个数，x 是负的就取负
fn signed(x: f32) f32 {
    const a = #abs(x);
    const t = 1.0 / (1.0 + 0.3275911 * a);
    const y = 1.0 - t * #exp(-a * a);
    return if (x < 0.0) -y else y;
}

@fragment
pub fn fs(at: F2, index: u32) F4 {
    const q = items[index];
    var color = pick(q, at) * #splat(F4, signed((at[0] - q.a[0]) * q.b[3]) - signed((at[0] - q.a[2]) * q.b[3]));
    if (q.a[3] > 1.5) {
        const base = q.b[0] as i32;
        const n = q.b[1] as i32;
        const across = walk(base, n, at[0], false);
        const up = walk(base + n * 2, n, at[1], true);
        color = color * #splat(F4, #min(#abs(across), #abs(up)));
    }
    return color;
}
