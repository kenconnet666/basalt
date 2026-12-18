// 128 位的两种常见写法（rapidhash 的 mix）：两个 u64 扩成 u128 再乘、右移 64～127 位的常量（自己的后端一条 mul、取高半）
// #output: 1 fffffffffffffffe 3 2 0
// #output: 2317228f48165bb2 3ffffffffffffff 0 1
import std.io;
import std.core.mem;
import std.core.fmt;

fn mix(a: u64, b: u64) u64 {
    const r = (a as u128) * (b as u128);
    return #trunc(u64, r) ^ ((r >> 64) as u64);
}

fn hi(a: u64, b: u64) u64 {
    return (((a as u128) * (b as u128)) >> 64) as u64;
}

fn hi70(a: u64, b: u64) u64 {
    return (((a as u128) * (b as u128)) >> 70) as u64;
}

pub fn main() void {
    const m = mem.c_allocator();
    var max: u64 = 0xffffffffffffffff;
    _ = &max;
    const lo = #trunc(u64, (max as u128) * (max as u128));
    io.println(fmt.alloc_print(m, $"{lo:x} {hi(max, max):x} {mix(3, 1):x} {hi(1 << 63, 4):x} {hi(5, 7):x}"));
    io.println(fmt.alloc_print(m, $"{mix(0x0123456789abcdef, 0xfedcba9876543210):x} {hi70(max, max):x} {hi70(max, 3):x} {hi70(1 << 63, 1 << 7):x}"));
}
