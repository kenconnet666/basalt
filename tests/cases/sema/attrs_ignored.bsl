// 写了没用的属性都报出来（2027-01-01 以前悄悄没人理）：函数的别名、没人用过的泛型函数和方法、extern fn 上管函数体的、没写类型的常量
import builtin;
import std.io;

fn plain(x: i32) i32 { return x; }

@cold // #error(S025): '@cold' doesn't apply to another name for a function
const renamed = plain;

@nonsense // #error(S025): unknown attribute '@nonsense'
fn never_used(x: $T) T { return x; }

@derive(.eq) // #error(S025): '@derive' doesn't apply to a function
fn derived(x: $T) T { return x; }

@export("one_name") // #error(S025): '@export' names one function, and 'many' is generic
fn many(x: $T) T { return x; }

@inline(.always) // #error(S025): '@inline' is about a function's body, and 'strlen' has none here: it's 'extern'
extern fn strlen(s: [*]const u8) usize;

@cold // 这样的管调用它的地方：行
extern fn abort() noreturn;

@section(if (builtin.os == .macos) "__DATA,__mine" else ".config") // #error(S025): '@section' needs 'limit' to be stored somewhere: give it a type, 'const limit: T = …'
const limit = 5;

const Box(T: type) = struct {
    v: T,

    @nonsense // #error(S025): unknown attribute '@nonsense'
    fn unused_here(self: *const Self) T { return self.v; }

    @flags // #error(S025): '@flags' doesn't apply to a function
    fn of(self: *const Self, y: $U) U { _ = self; return y; }
};

pub fn main() void {
    const b = Box(i32){ .v = renamed(1) };
    const n: i32 = limit;
    io.println($"{b.of(1 as u8)} {derived(2 as i32)} {many(3 as i32)} {strlen("abc")} {n}");
    if (n > 100) abort();
}
