// infix_ops 用的：模块里写的运算符（syntax.md 第 6.4 节）——给基本类型、向量加的，import 了才生效；同一个运算符按参数的类型写几份；泛型的；不是 pub 的别的模块看不见
pub import ._ops_more.{operator≈};

pub fn operator∪(a: u32, b: u32) u32 {
    return a | b;
}

pub fn operator∪(a: u8, b: u8) u8 {
    return a | b;
}

pub fn operator∩(a: u32, b: u32) u32 {
    return a & b;
}

// 点积：泛型的，按实参展开
pub fn operator⋅(a: $V, b: V) #elem(V) {
    return #reduce_add(a * b);
}

fn operator⊕(a: u32, b: u32) u32 {
    return a ^ b;
}

pub fn xor_inside(a: u32, b: u32) u32 {
    return a ⊕ b; // 自己模块里写的不用 import
}
