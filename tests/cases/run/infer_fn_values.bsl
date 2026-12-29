// 函数当实参推类型：参数写 *fn (S) $T、!$T、?$T，给的是函数名、函数指针的变量（从外面一层转手进来的）、lambda——
// lambda 的参数类型照前面的实参（S 已经定了）；!$T 给了不会失败的，值自己就是 T（2026-12-28：转手一次就对不上，要人写类型）
// #output: 8 8
// #output: 5 5
// #output: 6 10
// #output: 8
// #output: 5 2
import std.io;

fn plain(s: $S, f: *fn (S) $T) T { return f(s); }
fn inner(s: $S, f: *fn (S) !$T) T { return f(s) catch unreachable; }
fn outer(s: $S, f: *fn (S) !$T) T { return inner(s, f); }
fn outer_plain(s: $S, f: *fn (S) $T) T { return plain(s, f); }
fn opt(s: $S, f: *fn (S) ?$T) T { return f(s) ?? #panic("null"); }
fn outer_opt(s: $S, f: *fn (S) ?$T) T { return opt(s, f); }
fn given(f: *fn (i32) !$T) T { return f(3) catch unreachable; }
fn captured(f: Fn(i32) $T) T { return f(5); }

fn twice(x: i32) !i32 { return x * 2; }
fn maybe(x: i32) ?i32 { return x + 1; }

pub fn main() void {
    io.println($"{inner(4 as i32, twice)} {outer(4 as i32, twice)}");
    io.println($"{outer_plain(4 as i32, maybe) ?? 0} {outer_opt(4 as i32, maybe)}");
    const f: *fn (i32) !i32 = twice;
    io.println($"{given(f)} {(captured(f) catch 0)}");
    io.println($"{outer(4 as i32, |x| => twice(x))}");
    io.println($"{outer(4 as i32, |x| => x + 1)} {outer("ab", |s| => s.len)}");
}
