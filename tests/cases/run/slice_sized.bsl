// 切一段当数组：长度是 #size_of(T)、拿它算出来的也认（原来只认写死的数和编译期的参数）
// #output: 0100 | 02030405 | 02030405 | 010002030405 | 7
import std.io;

const Pair = struct { a: u16, b: u32 };

fn head(T: type, s: []const u8) [#size_of(T)]u8 { return s[0..#size_of(T)].*; }
fn from(T: type, s: []const u8, p: usize) [#size_of(T)]u8 { return s[p..][0..#size_of(T)].*; }
fn place(T: type, s: []u8, p: usize) *[#size_of(T)]u8 { return &s[p .. p + #size_of(T)].*; }
fn both(s: []const u8) [#size_of(u16) + #size_of(u32)]u8 { return s[0..#size_of(u16) + #size_of(u32)].*; }

pub fn main() void {
    var b = [_]u8{ 1, 0, 2, 3, 4, 5, 6, 7 };
    const p = place(u32, &b, 2);
    io.println($"{head(u16, &b):02x} | {from(u32, &b, 2):02x} | {p.*:02x} | {both(&b):02x} | {#size_of(Pair) - 1}");
}
