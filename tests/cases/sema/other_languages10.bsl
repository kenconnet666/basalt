// 别的语言的类型写法：T*、T?、T[5]、T[]、&T / &mut T / &str、const T*、*mut T、[T; 3]、Fn(..) -> R、参数前的 mut / const、
// Option / Vec / Map / Box / Result / any 这些类型名
import std.io;
import std.core.collections.{List, HashMap};

const Point = struct { x: i32, y: i32 };

fn f1(p: Point*) void { _ = p; } // #error(P001): a pointer type has the '*' in front: '*T'
fn f2(p: void*) void { _ = p; } // #error(P001): a pointer to anything is written '*anyopaque'
fn f3(p: i32[]) void { _ = p; } // #error(P001): a slice type has the brackets in front: '[]i32'
fn f4(p: i32[5]) void { _ = p; } // #error(P001): an array type has its length in front: '[5]i32'
fn f5(p: i32?) ?i32 { return p; } // #error(P001): an optional type has the '?' in front: '?T'
fn f6() i32? { return null; } // #error(P001): an optional type has the '?' in front: '?T'
fn f7(p: const i32*) void { _ = p; } // #error(P001): 'const' isn't written in front of a type: a pointer you only read through is '*const T'
fn f8(p: &i32) void { _ = p; } // #error(P001): there are no references here: a pointer type is '*T' ('*const T' to only read through it), a run of values is a slice '[]const T', text is '[]const u8'
fn f9(p: &mut Point) void { _ = p; } // #error(P001): there are no references here
fn f10(p: &str) void { _ = p; } // #error(P001): there are no references here
fn f11(p: Point&) void { _ = p; } // #error(P001): there are no references here: take a pointer ('p: *T', the caller passes '&x'), or the value itself
fn f12(p: [i32; 3]) void { _ = p; } // #error(P001): an array type is written '[3]T': the length in the brackets, the element type after
fn f13(p: Fn(i32) -> i32) void { _ = p; } // #error(P001): the result type follows the ')' directly, without '->': 'Fn(i32) i32'
fn f14(p: *mut Point) void { _ = p; } // #error(P001): a pointer you can write through is just '*T' ('*const T' is the read-only one)
fn f15(mut p: i32) void { _ = p; } // #error(P001): a parameter takes no 'mut': it's never reassigned (to change it, copy it into a 'var')
fn f16(const p: i32) void { _ = p; } // #error(P001): a parameter takes no 'const'
fn f17(p: unsigned int) void { _ = p; } // #error(P001): C's 'unsigned int', 'long long' and the like are sized types here: u8, u16, u32, u64, i8, i16, i32, i64 (usize for a size)
fn f18(p: i32...) void { _ = p; } // #error(P001): there are no variadic parameters here: take a slice ('xs: []const T'; the caller passes '&.{ a, b }')
fn f19(p: map[i32]i32) void { _ = p; } // #error(P001): a map type is written 'HashMap(K, V)' (import std.core.collections.{HashMap})
fn f20(p: Option(i32)) void { _ = p; } // #error(S001): unknown type 'Option': an optional is written '?T'
fn f21(p: Vec(i32)) void { _ = p; } // #error(S001): unknown type 'Vec': a list that grows is 'List(T)' (std.core.collections); a view of values is a slice, '[]T'
fn f22(p: Map(i32, i32)) void { _ = p; } // #error(S001): unknown type 'Map': a map is 'HashMap(K, V)' (std.core.collections)
fn f23(p: Box(Point)) void { _ = p; } // #error(S001): unknown type 'Box': a pointer is written '*T'; what it points to is allocated and freed by hand ('mem.create(a, T)', 'mem.destroy(a, p)')
fn f24() Result(i32, Point) { return 1; } // #error(S001): unknown type 'Result': a result that may be an error is written '!T' (the function returns the error: 'return error.name;')
fn f25(p: any) void { _ = p; } // #error(S001): unknown type 'any': there's no type that holds anything: take a type parameter ('x: $T'), or name the cases in a union

// 上面教的写法
fn t1(p: *Point, q: *const Point, r: *anyopaque) void { _ = .{ p, q, r }; }
fn t2(p: []i32, q: [5]i32, r: []const i32, s: []const u8) void { _ = .{ p, q, r, s }; }
fn t3(p: ?i32) ?i32 { return p; }
fn t4(p: Fn(i32) i32) i32 { return p(1); }
fn t5(p: List(i32), q: HashMap(i32, i32)) void { _ = .{ p.len(), q }; }
fn t6(xs: []const i32) i32 { return xs[0]; }
fn t7(x: $T) T { return x; }
fn t8(ok: bool) !i32 {
    if (!ok) return error.bad;
    return 1;
}

pub fn main() void {
    io.println($"{t3(1) ?? 0} {t4(|x| => x + 1)} {t6(&.{ 1, 2 })} {t7(3 as i32)} {t8(true) catch 0}");
    _ = .{ t1, t2, t5 };
}
