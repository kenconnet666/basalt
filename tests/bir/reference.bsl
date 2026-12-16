// 导入模块始终经原路径生成。用闭式公式独立验证零次循环、合流和回边。
pub fn total(n: i32) i32 {
    if (n <= 0) return 0;
    if (n <= 3) return 2 * n;
    return n * (n - 1) / 2 + 3;
}
