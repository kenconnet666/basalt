// 别的语言的注释和块：/* … */、# 注释、if x:、Color(1)、break outer、goto、await / go、async fn、函数末尾的值
import std.io;

/* 块注释 */ // #error(L002): a comment starts with '//' and runs to the end of the line (a block of them: a line with only '//*', the text, then a line with only '*//')
# 井号注释 // #error(L002): a comment starts with '//' here ('#' marks a builtin, as in '#size_of(T)')

const Color = enum(u8) { red = 1, green };

async fn later() i32 { // #error(P001): there's no 'async' here: a function just runs and its caller waits (to run things side by side, start threads: std.thread)
    return 1;
}

fn one() i32 {
    1; // #error(S014): 'one' returns i32: the result is given with 'return' (a value on the last line isn't returned on its own)
}

fn two(x: i32) !i32 {
    one() + x; // #error(S014): 'two' returns !i32: the result is given with 'return'
}

fn three(x: i32) i32 {
    one(); // #error(S014): 'three' returns i32: the result is given with 'return'
}

fn blocks(x: i32) void {
    if (x > 0): // #error(P001): a block goes in braces: 'if (cond) { … }' (a colon and indentation don't make one)
        io.println("x");
}

fn enums() void {
    const c = Color(1); // #error(S011): 'Color' is an enum: a number becomes one with 'as' ('1 as Color')
    _ = c;
}

fn labels() void {
    var i: i32 = 0;
    outer: while (i < 3) {
        i += 1;
        for x in [0..3) {
            if (x == 1) continue outer; // #error(P001): a label is written with a colon in front: ':outer'
            if (x == 2) break outer; // #error(P001): a label is written with a colon in front: ':outer'
        }
    }
}

fn jumps() void {
    goto done; // #error(P001): there's no 'goto' here: a loop takes a label ('outer: while (…) { … break :outer; }'), and cleanup runs with 'defer'
}

fn waits() void {
    const x = await later(); // #error(P001): there's no 'await' here: a call already waits for its result
}

fn runs() void {
    go later(); // #error(P001): a call runs to its end here: to run it alongside, start a thread, 'thread.spawn(a, .{}, f, .{ args })' (import std.thread)
}

// 上面教的写法
//*
块注释是这样：两头各占一行
*//
fn taught() i32 {
    const c = 1 as Color;
    var n: i32 = c as u8;
    var i: i32 = 0;
    outer: while (i < 3) {
        i += 1;
        for x in [0..3) {
            if (x == 1) continue :outer;
            if (x == 2) break :outer;
            n += 1;
        }
    }
    if (n > 0) {
        io.println("x");
    }
    return n + later();
}

pub fn main() void {
    io.println($"{taught()}");
    _ = .{ one, two, three, blocks, enums, labels, jumps, waits, runs };
}
