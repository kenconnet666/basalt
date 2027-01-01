// 一个式子里几个名字都没有：一次说全（2027-01-01；原来前一半错了后一半不说，改好一个再看见下一个）
// 连带的错（类型对不上、少了上下文）不说：只有“哪儿都没有这个名字”不管前面怎样都成立
import std.io;

fn two(a: u32, b: u32) u32 { return a + b; }

pub fn main() void {
    const a = nope1 // #error(S001): unknown name 'nope1'
        + nope2; // #error(S001): unknown name 'nope2'
    const c = nope5(1) // #error(S001): unknown function 'nope5'
        + two(nope6, 1); // #error(S001): unknown name 'nope6'
    const f = nope12.x( // #error(S001): unknown name 'nope12'
        nope13, .{}, |v| => v + 1); // #error(S001): unknown name 'nope13'
    const g = nope14[ // #error(S001): unknown name 'nope14'
        nope15]; // #error(S001): unknown name 'nope15'
    const ok = two(1, 2, // #error(S010): takes 2 arguments, got 3
        nope16); // #error(S001): unknown name 'nope16'
    io.println($"{a} {c} {f} {g} {ok}");
}
