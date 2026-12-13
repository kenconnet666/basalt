//*
二进制定点 #Fixed(T, F) 的写法（syntax.md 第 2 节，数的类型 ④）：类型是语言内建的，运算是检查器换成的整数运算和 LLVM 的 smul.fix / sdiv.fix
（selfhost/sema/fixed_point.bsl）；插值 {x} 调这里的 write，参数是 raw（T 类型的整数，值 = raw / 2^F）。
{x}：最短的、按同样的规矩（就近、一样近取偶）读回来还是这个 raw 的十进制（0.1 的 #Fixed(i32, 16) 是 6554 / 65536，写 0.1）；
{x:.N}：精确的值舍入到 N 位小数（就近、一样近取偶），超过它本身的位数（至多 F 位）补 0。宽度、对齐、补 0、+ 同数。
*//

import std.core.io;
import std.core.fmt;

pub fn write(comptime F: u32, w: io.Writer, raw: $T, spec: fmt.Spec) io.Error!void {
    const X = #Int(.signed, #bits(T) + 4 * F + 16); // raw × 10^F 也装得下（10^F < 2^(4F)）
    const wide = raw as X;
    const neg = wide < 0;
    const mag: X = if (neg) -wide else wide;
    const den: X = (1 as X) << F;
    var places: u32 = 0;
    var pad: u32 = 0;
    var c: X = 0;
    if (spec.has_precision) {
        places = #min(spec.precision, F);
        pad = #min(spec.precision, 200) - places;
        c = div_round(X, mag * pow10(X, places), den);
    } else { // 位数从少到多试：舍入到这么多位的数读回来是同一个 raw 就停（F 位一定精确）
        while (true) {
            const p10 = pow10(X, places);
            c = div_round(X, mag * p10, den);
            if (places == F or div_round(X, c * den, p10) == mag) break;
            places += 1;
        }
    }
    var buf: [900]u8 = undefined;
    var at: usize = buf.len;
    for (0..pad) |_| {
        at -= 1;
        buf[at] = '0';
    }
    if (pad > 0 and places == 0) {
        at -= 1;
        buf[at] = '.';
    }
    var n: u32 = 0;
    var x = c;
    while (x != 0 or n <= places) {
        if (n == places and places > 0) {
            at -= 1;
            buf[at] = '.';
        }
        at -= 1;
        buf[at] = '0' + #trunc(u8, x % 10);
        x /= 10;
        n += 1;
    }
    const sign = if (neg and c != 0) "-" else if (spec.plus) "+" else "";
    return fmt.write_numeric(w, sign, buf[at..], spec);
}

fn pow10(X: type, k: u32) X {
    var p: X = 1;
    for (0..k) |_| p *= 10;
    return p;
}

// num / den（都不是负的），就近、一样近取偶
fn div_round(X: type, num: X, den: X) X {
    const q = num / den;
    const r = num % den;
    const rest = den - r;
    if (r > rest or (r == rest and (q & 1) == 1)) return q + 1;
    return q;
}
