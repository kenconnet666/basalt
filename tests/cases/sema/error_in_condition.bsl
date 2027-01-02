// 编译期条件里头一次用到的函数，体里写错了要报出来。2027-01-02 以前 if (comptime f(T)) |x| 先悄悄试查一遍，连 f 体里的错一起倒掉，
// f 却记着“有错”：check 说没事，生成时才说它编不了
import std.io;

const P = struct { a: i32 = 1, b: i32 = 2 };

fn last(T: type) ?u32 {
    for f in #fields(T) {
        if (comptime f.name == "a") {
            if (comptime #fields(T)[^1].name != f.name) #compile_error($"'{f.name}' goes last"); // #error(S029): 'a' goes last
            return 1;
        }
    }
    return null;
}

fn wrong(T: type) ?u32 {
    const x: T = 1; // #error(S002): expected P, found integer literal
    _ = x;
    return 2;
}

fn fine(T: type) ?usize { return if (#fields(T).len > 1) #fields(T).len else null; }

pub fn main() void {
    if (comptime last(P)) |x| io.println($"{x}");
    if (comptime wrong(P)) |x| io.println($"{x}") else io.println("none");
    if (comptime wrong(P)) |x| io.println($"{x}"); // 同一个：只报一次
    if (comptime fine(P)) |x| io.println($"{x}");
}
