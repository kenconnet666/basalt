// @deprecated 写在类型、类型的别名、distinct、类型构造器、函数的别名上：哪种位置用到都警告（S105），一处只说一次；
// 声明它的那个文件里自己用的不算。改类型自己样子的属性写在别名这些上面报错（2027-01-01 以前都悄悄没人理）
import std.io;
import ._modules.old_names as lib;
import ._modules.old_names.{Direct, Old};

fn take(x: lib.Direct) i32 { return x.x; } // #error(S105): 'Direct' is deprecated: use New
fn take2(x: Old) i32 { return x.x; } // #error(S105): 'Old' is deprecated: use New

@derive(.eq) // #error(S025): '@derive' goes on the struct, enum or union itself, not on another name for a type
const Alias = lib.New;

@derive(.eq) // #error(S025): not on a 'distinct' type
const Meters = distinct f32;

@layout(.packed) // #error(S025): not on an interface
const Go = interface { fn go(self: *const Self) void; };

@nonsense // #error(S025): unknown attribute '@nonsense'
const Other = lib.New;

@inline(.always) // #error(S025): '@inline' doesn't apply to another name for a type
const Third = lib.New;

fn run(g: Go) void { g.go(); }

pub fn main() void {
    const a = Direct{}; // #error(S105): 'Direct' is deprecated: use New
    const b: Old = .{}; // #error(S105): 'Old' is deprecated
    const c = Direct.init(); // #error(S105): 'Direct' is deprecated
    const d = lib.Old.init(); // #error(S105): 'Old' is deprecated
    const e = lib.make(); // #error(S105): 'make' is deprecated: use make_it
    const f = 1 as lib.Feet; // #error(S105): 'Feet' is deprecated: use Meters
    const g = lib.Two(i32){ .a = 1, .b = 2 }; // #error(S105): 'Two' is deprecated: use Pair
    const h = lib.max; // #error(S105): 'max' is deprecated: use limit
    io.println($"{take(a)} {take2(b)} {c.x} {d.x} {e} {f as f32} {g.a} {h} {Alias{}.x} {1 as Meters as f32} {Other{}.x} {Third{}.x}");
    _ = run;
}
