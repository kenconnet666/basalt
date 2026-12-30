// 控制流：出 SPIR-V 之前先整理成结构化的（selfhost/llvm/target.bsl 的 structure），下面两种原来过不了 spirv-val——
// 内联进几层 if 里的提前 return（exits the selection … but not via a structured exit）；
// 循环里的 break 加上循环前算一次的值（公共子表达式提到前面的块、插在 OpSelectionMerge 和分支之间）。
// 界面库画边框和字形的着色器就是这两种写法。
// 还有 if (x < 0) -y else y（x 是个乘积、别处还用着它的绝对值）：LLVM 23 的 SPIR-V 后端把它认成 FaceForward 时删多了指令、
// 符号也反了，出来的模块里有没定义的 id——编译器把那条合并规则关了（selfhost/llvm/target.bsl 的 init）。界面库算阴影的误差函数是这个写法。
// 一串“等于某个小整数”的判断：优化器会并成查表（一个 i8 的全局数组、i64 的下标），模块于是要 Int8 / Int64 的能力——
// SPIR-V 的函数带 no-jump-tables 不让并（selfhost/llvm/emit.bsl 的 common_attrs）。
// “取低 8 位再分几支”被缩成 8 位的 switch：出之前放回 32 位（selfhost/llvm/target.bsl 的 widen_switches）；
// 函数里的数组按算出来的下标取、下标被扩成 64 位：出完以后换回扩之前的值（selfhost/llvm/spirv/index.bsl 的 narrow_indices）。
// 两支里各写向量的一个分量：优化器并成一次写、下标是 64 位的 OpPhi，出完以后连它一起换成 32 位的（同上）。引擎的板纹是这个写法。
// 两个 16 位拼回一个 32 位、恰好是循环移位（(x << 16) | (x >> 16)）：SPIR-V 没有这条指令，后端补一个“对外可见”的辅助函数、
// 模块声明 Linkage 的能力，Vulkan 不收——出完以后把那个修饰和能力去掉（selfhost/llvm/spirv/index.bsl 的 drop_linkage）。
// 界面库画彩色字形的着色器是这两种写法。
// 循环里改的 bool、交给没内联的函数的 bool：内存里原来是 i8，优化完还是 i8 的 OpPhi，模块要 Int8 的能力——着色器里改成 1 位
// （selfhost/llvm/emit.bsl 的 bool_mem_t）。引擎里弯着走的光线是这个写法。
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

// 把几个值并到另一个上：优化器想并成查表
fn merged(mode: i32) i32 {
    if (mode == 14 or mode == 18 or mode == 19) return 23;
    if (mode == 17 or mode == 20) return 13;
    return mode;
}

fn blend(src: F4, dst: F4, how: i32) F4 {
    const mode = merged(how);
    const one = #splat(F4, 1.0);
    if (mode == 0) return #splat(F4, 0.0);
    if (mode == 1) return src;
    if (mode == 2) return dst;
    if (mode == 4) return dst + src * (one - #splat(F4, dst[3]));
    if (mode == 5) return src * #splat(F4, dst[3]);
    if (mode == 12) return #min(src + dst, one);
    if (mode == 13) return src + dst - src * dst;
    if (mode == 23) return src * dst;
    return src + dst * (one - #splat(F4, src[3]));
}

fn short(v: u32) i32 {
    return #bit_cast(i32, v << 16) >> 16;
}

// 一个字拆成两个带符号的 16 位，再“高的在前”拼回去：恰好是循环移位
fn swapped(w: u32) i32 {
    const lo = short(w);
    const hi = short(w >> 16);
    return (lo << 16) | (hi & 0xffff);
}

// 一小段“程序”一步步走：每步的种类取低 8 位再分几支（优化器把它缩成 8 位的 switch）；另起一组 / 收掉一组用一个小的栈
// （函数里的数组按算出来的下标取：下标被扩成 64 位）
fn walked(from: u32, steps: u32, first: F4) F4 {
    var acc = first;
    var groups: [4]F4 = undefined;
    var depth: i32 = 0;
    for i in [0 as u32 .. steps) {
        const w = words[from + i];
        const kind = swapped(w) & 0xff;
        if (kind == 0) {
            acc = acc * #splat(F4, signed((w >> 8) as f32));
        } else if (kind == 1) {
            acc = acc + #splat(F4, side(acc[0], acc[1], acc[2], acc[3], F2{ (w >> 16) as f32, 0.5 }));
        } else if (kind == 2) {
            if (depth < 4) {
                groups[depth as u32] = acc;
                depth += 1;
            }
            acc = #splat(F4, 0.0);
        } else if (kind == 3) {
            if (depth > 0) {
                depth -= 1;
                acc = blend(acc, groups[depth as u32], swapped(w) >> 8);
            }
        } else {
            break;
        }
    }
    return acc;
}

// 一刀刀切开：每刀横着切还是竖着切，两支里各写一个分量；每一刀切多深由切到哪一块定
fn carved(q: F2, seed: i32) F4 {
    var lo = F2{ 0.0, 0.0 };
    var hi = F2{ 2.6, 1.0 };
    var id = seed;
    for i in [0 as i32 .. 4) {
        const h = signed((id * 31 + i) as f32);
        if (h < 0.24 and i > 0) break;
        const t = 0.30 + 0.40 * h;
        if (hi.x - lo.x > (hi.y - lo.y) * 1.25) {
            const cut = lo.x + (hi.x - lo.x) * t;
            if (q.x < cut) { hi.x = cut; } else { lo.x = cut; }
            id = id * 2 + (if (q.x < cut) 1 else 0);
        } else {
            const cut = lo.y + (hi.y - lo.y) * t;
            if (q.y < cut) { hi.y = cut; } else { lo.y = cut; }
            id = id * 2 + (if (q.y < cut) 1 else 0);
        }
    }
    return F4{ hi.x - lo.x, hi.y - lo.y, #min(q.x - lo.x, hi.x - q.x), id as f32 };
}

// 一段段往前走：过了零才算到了那边，找着了就不再找
fn marched(from: f32, step: f32, through: bool) f32 {
    var on = false;
    var found = false;
    var last: f32 = 0.0;
    var sum: f32 = 0.0;
    for i in [0 as u32 .. 28) {
        sum += #abs(step) * signed(from + step * i as f32);
        if (!through or found) continue;
        const now = from + step * (i as f32 + 1.0);
        if (now <= 0.0 or (i % 4 != 3 and on)) continue;
        if (on and words[i] > 7) {
            sum = last;
            found = true;
        }
        last = now;
        on = true;
    }
    return if (found) sum else -sum;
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
    if (q.a[3] > 4.5) color = color * #splat(F4, marched(at[0], at[1], q.b[0] > 0.0));
    if (q.a[3] > 3.5) color = color * carved(at, index as i32);
    if (q.a[3] > 2.5) color = walked(q.b[2] as u32, q.b[3] as u32, color);
    return color;
}
