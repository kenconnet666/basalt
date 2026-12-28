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
// #output: panic: integer cast: 18446744073709551615 doesn't fit in i64
// #output: 0 passed, 7 failed
fn add(a: u8, b: u8) u8 { return a + b; }
fn sub(a: usize, b: usize) usize { return a - b; }
fn mul(a: i32, b: i32) i32 { return a * b; }
fn neg(a: i8) i8 { return -a; }
fn cut(a: u32) u8 { return a as u8; }
fn unsign(a: i64) u32 { return a as u32; }
fn sign(a: u64) i64 { return a as i64; }

test "加" { try #expect(add(250, 10) != 0); }
test "减" { try #expect(sub(3, 5) != 0); }
test "乘" { try #expect(mul(-2_000_000_000, 2) != 0); }
test "取负" { try #expect(neg(-128) != 0); }
test "截短" { try #expect(cut(300) != 0); }
test "负的转无符号" { try #expect(unsign(-1) != 0); }
test "太大的转有符号" { try #expect(sign(0xffff_ffff_ffff_ffff) != 0); }
