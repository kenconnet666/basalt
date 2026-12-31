// lambda 只给字面量时，类型从这次调用要的结果推：main() !u8 里 return io.run(|fs| => { …; return 0; })
// #not: wasm32（没有事件循环）
// #output: 3 4 1.5 7 -1 off true
// #exit: 5
import std.io;

const Mode = enum { on, off };

fn once(f: Fn() $T) T { return f(); }
fn try_once(f: Fn() !$T) !T { return f(); }
fn maybe(f: Fn() ?$T) ?T { return f(); }

fn pick(x: i32) i32 { return once(|| => { if (x > 0) return 1; return -1; }); }

pub fn main() !u8 {
    const a: u8 = once(|| => 3);
    const b: u64 = once(|| => { if (a == 9) return 5; return 4; });
    const c: f32 = try try_once(|| => 1.5);
    const d: u16 = try_once(|| => { if (a == 9) return error.bad; return 7; }) catch 0;
    const m: Mode = once(|| => { if (a == 9) return .on; return .off; });
    const n: ?u8 = maybe(|| => { if (a == 9) return 1; return null; });
    io.println($"{a} {b} {c} {d} {pick(0)} {m} {n == null}");
    return io.run(|fs| => {
        _ = try fs.stat(".");
        return 5;
    });
}
