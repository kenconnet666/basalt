// -x ** n 有歧义（数学上是 -(x²)，前缀先结合是 (-x)²），要写括号（syntax.md 第 6.4 节）；类型里的 **T 是两层指针
fn a(x: f64, pp: **u8) f64 {
    _ = pp;
    return -x ** 2; // #error(P001): a minus sign right before '**' is ambiguous
}
