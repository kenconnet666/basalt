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
