// 溢出、转换放不下：停下时说出当时的数、要放进什么类型（比 64 位宽的只说哪种）
// #not: wasm32
// #test
// #exit: 1
// #output: panic: integer overflow: 250 + 10 doesn't fit in u8
// #output: panic: integer overflow: 3 - 5 doesn't fit in usize
// #output: panic: integer overflow: -2000000000 * 2 doesn't fit in i32
// #output: panic: integer overflow: -(-128) doesn't fit in i8
// #output: panic: integer cast: 300 doesn't fit in u8 ('#trunc(T, x)' cuts the high bits)
// #output: panic: integer cast: -1 doesn't fit in u32
// #output: panic: integer cast: 18446744073709551615 doesn't fit in i64 ('#bit_cast(i64, x)' keeps the bits)
// #output: panic: integer overflow
// #output: panic: integer cast doesn't fit
// #output: panic: integer overflow
// #output: 1 passed, 10 failed
fn add(a: u8, b: u8) u8 { return a + b; }
fn sub(a: usize, b: usize) usize { return a - b; }
fn mul(a: i32, b: i32) i32 { return a * b; }
fn neg(a: i8) i8 { return -a; }
fn cut(a: u32) u8 { return a as u8; }
fn unsign(a: i64) u32 { return a as u32; }
fn sign(a: u64) i64 { return a as i64; }

const V8 = #Vector(8, u8);
const V8w = #Vector(8, u16);
fn add_v(a: V8, b: V8) V8 { return a + b; }
fn neg_v(a: #Vector(4, i32)) #Vector(4, i32) { return -a; }
fn cut_v(a: V8w) V8 { return a as V8; }

test "加" { try #expect(add(250, 10) != 0); }
test "减" { try #expect(sub(3, 5) != 0); }
test "乘" { try #expect(mul(-2_000_000_000, 2) != 0); }
test "取负" { try #expect(neg(-128) != 0); }
test "截短" { try #expect(cut(300) != 0); }
test "负的转无符号" { try #expect(unsign(-1) != 0); }
test "太大的转有符号" { try #expect(sign(0xffff_ffff_ffff_ffff) != 0); }
test "向量：放得下的照算" {
    const x = add_v(#splat(V8, 100), #splat(V8, 20));
    try #expect(x[3] == 120 and cut_v(#splat(V8w, 7))[0] == 7 and neg_v(#splat(#Vector(4, i32), 5))[1] == -5);
}
test "向量加" { try #expect(add_v(#splat(V8, 250), #splat(V8, 10))[0] != 0); }
test "向量截短" { try #expect(cut_v(#splat(V8w, 300))[0] != 0); }
test "向量取负" { try #expect(neg_v(#splat(#Vector(4, i32), -2147483648))[0] != 0); }
