// 指着同一种类型的指针比地址：只读不只读、可空不可空都能比；没有值的是空指针
// #output: true true false true false false false
// #output: true false false
import std.io;

pub fn main() void {
    var n: u32 = 1;
    var k: u32 = 1;
    const p: *u32 = &n;
    const cp: *const u32 = &n;
    const op: ?*u32 = &n;
    const ocp: ?*const u32 = &k;
    const none: ?*const u32 = null;
    io.println($"{p == cp} {p == op} {p == ocp} {cp == op} {cp == ocp} {op == ocp} {ocp == p}");
    io.println($"{p != none} {op == none} {cp == none}");
}
