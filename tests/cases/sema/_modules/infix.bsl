// infix_ops 用的：pub 的 ⊕，不是 pub 的 ∩
pub fn operator⊕(a: u32, b: u32) u32 {
    return a ^ b;
}

fn operator∩(a: u32, b: u32) u32 {
    return a & b;
}
