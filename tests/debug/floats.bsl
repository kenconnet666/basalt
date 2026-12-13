// 调试信息测试用（tests/debug/debug.py）：f16 / bf16 / f80 / f128、十进制、定点在调试器里显示对的值
// （DWARF 的 bf16、f80 是指向 __bf16 / long double 的 typedef；PDB 的 f80 是 10 字节的 Float80，bf16 靠 runtime/basalt_lldb.py）
import builtin;
import std.core.io;

fn third(T: type) T {
    const one: T = 1.0;
    const three: T = 3.0;
    return one / three;
}

pub fn main() void {
    const h: f16 = 3.140625;
    const b: bf16 = 3.140625;
    const x = if (builtin.arch == "x86_64") third(f80) else third(f64); // f80 只有 x86_64 有（S033）
    const q = if (builtin.arch == "aarch64" and #tag_name(builtin.os) == "macos") third(f64) else third(f128); // aarch64 的 macOS 还没有 f128 的软浮点（__divtf3 这些）
    const d: d128 = -12.50;
    const fx: #Fixed(i32, 16) = -1.25;
    io.println($"{h} {b} {x} {q} {d} {fx}"); // 19 行断住看
}
