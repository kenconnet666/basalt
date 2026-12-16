// 用闭式公式独立验证零次循环、合流和回边。
pub fn total(n: i32) i32 {
    if (n <= 0) return 0;
    if (n <= 3) return 2 * n;
    return n * (n - 1) / 2 + 3;
}

pub const delta: u32 = 7;
pub var shared_value: u32 = 35;
threadlocal var serial: u32 = 10;

@inline(.never)
pub fn bump(step: u32) u32 {
    const p = &serial;
    p.* += step;
    return serial;
}

import std.core.fmt;

// 参数和局部变量的行号属于这个文件，洞里的表达式属于提供字符串的调用方。
pub fn sum_parts(seed: u32, text: fmt.Interp) u32 {
    var sum = seed;
    for part, i in #parts(text), [0..) {
        if (part.hole) {
            const value: u32 = #hole(text, i);
            if (value == 0) return sum;
            sum += value;
        }
    }
    return sum;
}

pub fn pass_parts(seed: u32, text: fmt.Interp) u32 {
    const first = sum_parts(seed, text);
    return first + 1;
}
