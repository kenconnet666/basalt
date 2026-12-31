// 套在类型里的声明用到才算：头一次碰巧在推 lambda 的结果类型时算到的，它的错照样报（以前跟着试查一起丢了，写错的程序一声不吭地编过去）
import std.core.time.{Duration};

fn make(f: Fn(u32, u8) $S) S { return f(1, 2); }

const Outer = struct {
    const Field = struct { a: u32, d: Nope = 1 }; // #error(S001): unknown type 'Nope'
    const n: u8 = 300; // #error(S007): the constant 300 doesn't fit in u8
    const E = enum(u8) {
        a = 300, // #error(S007): 'a' = 300 doesn't fit in u8
        b // #error(S007): 'b' = 301 doesn't fit in u8
    };
    const Twice = struct { a: u32, a: u32 = 1 }; // #error(S003): field 'a' is declared twice
    const U = union(enum) { x: Nada, y }; // #error(S001): unknown type 'Nada'
    const Late = struct { a: u32, d: Duration = .from_ns(0) }; // #error(S019): a field's default value is computed when compiling
    const Big = struct { a: u32, d: u8 = 300 }; // #error(S007): the constant 300 doesn't fit in u8

    fn run(_: *const Outer) void {
        _ = make(|a, _| => Field{ .a, .d = undefined });
        _ = make(|a, _| => { _ = a; return n; });
        _ = make(|a, _| => { _ = a; return E.b; });
        _ = make(|a, _| => Twice{ .a });
        _ = make(|a, _| => { _ = a; return U.y; });
        _ = make(|a, _| => Late{ .a });
        _ = make(|a, _| => Big{ .a });
    }
};

pub fn main() void { const o = Outer{}; o.run(); }
