// 显卡上算的和处理器上一样：后端没有的运算（饱和、数前导零、copysign）、出得不对的（有符号乘的溢出、正好一半的取整、负数的整数次方、
// 是不是 NaN）、.strict 的不许合并。随机的算式由 tools/check/gpu_same.py 查，这里是撞出来过的那些
// #tags: gpu
// #output: numbers ok 0
// #output: walk ok 0
// #output: halve ok 0
// #output: settle ok 0
// #release
import std.core.mem;
import std.gpu;
import std.io;
import .kernels.go.{Settings};
import .kernels.numbers;

const spv = #gpu_module("kernels/go.bsl");
const inputs = [_]i32{
    0, 1, -1, 2, -2, 3, 5, -6, 7, 10, -10, 31, 32, 255, 256, -32768, 65535, 65536, 46341, -46341, 1220972649, 2147483647,
    -2147483647, -2147483648, 1073741824, -1073741824, 305419896, -98765432,
};

pub fn main() !void {
    var dev = try gpu.Device.init(mem.c_allocator());
    defer dev.deinit();
    const n = inputs.len * numbers.count;
    var src = try dev.buffer(i32, inputs.len);
    defer src.deinit();
    mem.copy(src.items, &inputs);
    var out = try dev.buffer(u32, n);
    defer out.deinit();
    var go = try dev.kernel(spv, "go");
    defer go.deinit();
    try go.dispatch(.{ out, src, inputs.len as u32 }, .{ (n / 64 + 1) as u32, 1, 1 });
    var bad: usize = 0;
    for got, i in out.items, [0..) {
        const row = i / numbers.count;
        const a = inputs[row];
        const b = inputs[(row * 7 + 3) % inputs.len];
        const k = (i % numbers.count) as u32;
        const want = numbers.work(k, a, b);
        if (got == want or both_nan(k, got, want)) continue;
        bad += 1;
        io.eprintln($"work({k}, {a}, {b}): gpu {got:x}, cpu {want:x}");
    }
    io.println($"numbers {if (bad == 0) "ok" else "wrong"} {bad}");

    var other = try dev.buffer(u32, 64);
    defer other.deinit();
    var walk = try dev.kernel(spv, "walk");
    defer walk.deinit();
    try walk.dispatch(.{ out, other, src, inputs.len as u32 }, .{ 1, 1, 1 });
    bad = 0;
    for i in [0 as u32..64) {
        const got = if (i & 8 == 0) out.items[i ^ 1] else other.items[63 - i];
        const want = numbers.walked(i, inputs[i % inputs.len], inputs[(i + 1) % inputs.len]);
        if (got != want) bad += 1;
    }
    io.println($"walk {if (bad == 0) "ok" else "wrong"} {bad}");

    var floats = try dev.buffer(f32, 64);
    defer floats.deinit();
    for *x, i in floats.items, [0..) { x.* = i as f32 - 20; }
    var halve = try dev.kernel(spv, "halve");
    defer halve.deinit();
    try halve.dispatch(.{ out, floats }, .{ 1, 1, 1 });
    bad = 0;
    for got, x in out.items[0..64], floats.items { if (#bit_cast(f32, got) != x * 0.5) bad += 1; }
    io.println($"halve {if (bad == 0) "ok" else "wrong"} {bad}");

    var settle = try dev.kernel(spv, "settle");
    defer settle.deinit();
    const how = Settings{ .shift = .{ 0.5, 9 }, .scale = 2, .mode = 2, .tint = .{ 1, 2, 3, 4 } };
    try settle.dispatch(.{ floats, 50 as u32, how, #Vector(3, f32){ 7, 0.25, 100 }, -3 as i32 }, .{ 1, 1, 1 });
    bad = 0;
    for got, i in floats.items, [0..) {
        const want = if (i < 50) how.applied(i as f32) * 0.25 + 100 else i as f32 - 20;
        if (got != want) bad += 1;
    }
    io.println($"settle {if (bad == 0) "ok" else "wrong"} {bad}");
}

// 给小数的那几样都是 NaN 的算一样：带什么位不定
fn both_nan(k: u32, a: u32, b: u32) bool {
    const x = #bit_cast(f32, a);
    const y = #bit_cast(f32, b);
    return k >= 18 and x != x and y != y;
}
