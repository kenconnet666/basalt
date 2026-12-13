//*
任意精度的数（std.md 第 4 节、docs/plan.md 第十五批的数的类型 ⑤）：绑在一块 arena 上、带运算符的库类型——
IntBig（整数，int.bsl）、RatBig（有理数，rat.bsl；编译器也拿它算没定类型的小数常量）。FloatBig / DecimalBig 以后加。
和 uN / iN、dN 的分工：那些的宽度编译期定死、每次按整个宽度算；这里按运行时的值长，运算是按 64 位一段的循环。
*//

pub import .int.{IntBig};
pub import .rat.{RatBig, Format, f16_format, bf16_format, f32_format, f64_format, f80_format, f128_format};
