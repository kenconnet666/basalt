// 浮点的科学计数法 {x:.3e}（2026-12-31）：按精确的二进制值舍入一次、进位到下一位；没写精度是最短的写法；各种浮点
// #output: 1.235e-5 1.2e+3 1e+1 0.00e+0 0e+0 -2.50e+0 +9.8e-1 1.8E+308
// #output: 1.5e+0 1e+2 1.2345678e+4 3.140000104904175e+0 3.14e+0
// #output: 2e+0 4e+0 1e-1 1.0000000000000001e-1 4.94e-324 inf nan
// #output: [   1.50e+3] [1.50e+3   ] [-0001.5e+3]
// #output: 6.4752e-4966 1.18973e+4932 6.10e-5 3.0e+38 1.00000000000000000000e+0
// #output: 1.00e+3 2.00e+2
import std.core.fmt;
import std.core.math;
import std.core.num;
import std.io;

pub fn main() void {
    const x: f64 = 0.0000123456;
    io.println($"{x:.3e} {1234.0 as f64:.1e} {9.96 as f64:.0e} {0.0 as f64:.2e} {0.0 as f64:e} {-2.5 as f64:.2e} {0.98 as f64:+.1e} {num.max_of(f64):.1E}");
    io.println($"{1.5 as f64:e} {100.0 as f64:e} {12345.678 as f64:e} {3.14 as f32 as f64:e} {3.14 as f32:e}");
    const inf = math.inf;
    io.println($"{2.5 as f64:.0e} {3.5 as f64:.0e} {0.1 as f64:e} {0.1 as f64:.16e} {5e-324 as f64:.2e} {inf:.2e} {inf - inf:e}");
    io.println($"[{1500.0 as f64:>10.2e}] [{1500.0 as f64:<10.2e}] [{-1500.0 as f64:010.1e}]");
    io.println($"{#bit_cast(f128, 1 as u128):.4e} {num.max_of(f128):.5e} {0.000061 as f16:.2e} {3e38 as bf16:.1e} {1.0 as f128:.20e}");
    const how = fmt.Spec.parse(".2e").!;
    var buf: [32]u8 = undefined;
    var out = io.FixedWriter.init(&buf);
    fmt.write_float(out.writer(), 200.0 as f64, how) catch unreachable;
    io.println($"{999.9 as f64:.2e} {out.written()}");
}
