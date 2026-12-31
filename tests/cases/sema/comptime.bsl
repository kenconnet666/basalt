// 编译期求值、反射、反射循环 的编译期检查（syntax.md 第 16 节）
extern fn abs(x: i32) i32;

const P = struct { x: i32 };

fn div(a: u32, b: u32) u32 {
    return a / b;
}

fn forever() u32 {
    var i: u32 = 0; // #error(S103): 'i' is written, but nothing reads it
    while (true) i +%= 1;
}

fn oob() u8 {
    const a = [_]u8{ 1, 2, 3 };
    var i: usize = 3;
    i += 0;
    return a[i];
}

fn offset_outside(n: usize, back: bool) u8 {
    const data: []const u8 = "abc";
    const end = data.ptr + n;
    return if (back) (end - 4)[0] else end[0];
}

fn signed_offset(p: [*]const u8, n: i32) void {
    var q = p;
    q += n; // #error(S002): moves by an unsigned integer
    q -= n; // #error(S002): moves by an unsigned integer
    _ = q;
}

@allow(.recursion) fn deep(x: u32) u32 {
    return deep(x + 1);
}

fn make() u32 {
    return 1;
}

var counter: u32 = 0;
const from_call: u32 = make(); // #error(S019): to run a function then, write 'comptime f(…)'

fn uses(rt: u32) void {
    _ = comptime offset_outside(4, false); // #error(S028): pointer arithmetic leaves the original allocation
    _ = comptime offset_outside(3, true); // #error(S028): pointer arithmetic leaves the original allocation
    _ = comptime offset_outside(3, false); // #error(S028): index 0 is out of bounds (length 0)
    const a = comptime div(10, 0); // #error(S028): division by zero
    const b = comptime rt + 1; // #error(S028): 'rt' is only known at run time
    const c = comptime forever(); // #error(S028): takes more than
    const d = comptime oob(); // #error(S028): index 3 is out of bounds (length 3)
    const e = comptime counter; // #error(S028): 'counter' is a 'var'
    const f = comptime abs(-1); // #error(S028): calls the extern (C) function 'abs'
    const g = comptime deep(0); // #error(S028): calls nest deeper than
    const h = comptime (rt + 300) as u8; // #error(S028): 'rt' is only known at run time
    _ = a + b + c + d + e + h;
    _ = f;
    _ = g;
    const p = P{ .x = 1 };
    _ = #field(p, "y"); // #error(S012): has no field 'y'
    var name: []const u8 = "x";
    name = "x";
    _ = #field(p, name); // #error(S019): the name must be known at compile time
    for ch in comptime name { // #error(S019): 'comptime' needs a sequence of known length
        _ = ch;
    }
    for i in comptime [0..rt) { // #error(S019): the range must be known at compile time
        _ = i;
    }
    const fs = #fields(P); // #error(S019): only exists at compile time
    _ = fs;
    _ = #fields(u32); // #error(S002): #fields takes a struct, a tagged union, an enum or a tuple type
}

fn Twice(T: type) type {
    comptime var fs: [2]#StructField = undefined;
    for i in comptime [0..2) { fs[i] = .{ .name = "x", .type = T }; }
    return #Struct(&fs);
}

fn BadDefault(T: type) type {
    comptime var fs: [1]#StructField = undefined;
    fs[0] = .{ .name = "x", .type = T, .default = "no" }; // #error(S002): expected u8
    return #Struct(&fs);
}

fn SameValues(T: type) type {
    comptime var ms: [2]#EnumField = undefined;
    ms[0] = .{ .name = "a", .value = 1 };
    ms[1] = .{ .name = "b", .value = 1 };
    _ = T;
    return #Enum(&ms);
}

fn WrongList(T: type) type {
    comptime var fs: [1]#StructField = undefined;
    fs[0] = .{ .name = "a", .type = T };
    return #Enum(&fs); // #error(S002): #Enum takes a slice of #EnumField
}

fn NotFields(T: type) type {
    const xs = [_]u32{ 1, 2 };
    return #Struct(&xs); // #error(S002): #Struct takes a slice of #StructField
}

fn types() void {
    const fs = [_]u32{};
    _ = #Struct(&fs); // #error(S019): #Struct only works in type functions
    const t: Twice(u8) = undefined; // #error(S028): field name 'x' is used twice
    _ = t;
    const u: NotFields(u8) = undefined;
    _ = u;
    const bd: BadDefault(u8) = undefined;
    _ = bd;
    const sv: SameValues(u8) = undefined; // #error(S028): members 'a' and 'b' have the same value
    _ = sv;
    const wl: WrongList(u8) = undefined;
    _ = wl;
}

const Bits = packed struct(u8) { kind: u3, level: u5 };

fn layouts() void {
    _ = #bit_cast(u64, 1 as u32); // #error(S012): #bit_cast needs the same size: u32 is 4 bytes, u64 is 8
    _ = #bit_cast(u8, Bits{ .kind = 1, .level = 2 }); // packed struct 就是它的整数，能转
    _ = #bit_cast(u64, #fields(P)); // #error(S012): needs types with a known size
    _ = #bit_cast(u32, 7); // #error(S006): give the literal a type before #bit_cast
    _ = #offset_of(P, "y"); // #error(S012): #offset_of takes a struct type and the name of one of its fields
    _ = #embed_file("no_such_file.txt"); // #error(S004): cannot read
    const n = comptime #bit_cast(u32, P{ .x = 1 }); // #error(S028): only runs at run time
    _ = n;
}

// 类型函数里的 #compile_error：编译期跑到才报（条件要调函数才知道，查的时候剪不掉）
fn is_even(n: usize) bool {
    return n % 2 == 0;
}

fn OddBuf(comptime n: usize) type {
    if (is_even(n)) #compile_error("odd sizes only"); // #error(S029): odd sizes only
    return [n]u8;
}

fn sizes() void {
    const a: OddBuf(3) = undefined; // 3 是奇数：跑不到 #compile_error
    _ = a;
    const b: OddBuf(4) = undefined;
    _ = b;
    // 编译期就知道的 and / or 左边定了结果时右边不查；没定时照查
    _ = #type_kind(u8) == .slice and #elem(u8) == u8;
    _ = #type_kind(u8) == .int and #elem(u8) == u8; // #error(S002): #elem takes a pointer
}

// 编译期实参里有一个字段写错了：只报写错的那一处，不拿它造实例（实例里编译期用到那个字段，会跟着报一条“用了没设过的值”）
const Side = enum { start, end };
const Look = struct { side: ?Side = null, gap: ?u32 = null };

fn set_fields(look: Look) usize {
    var n: usize = 0;
    for f in #fields(Look) {
        if (#field(look, f.name)) |_| n += 1;
    }
    return n;
}

fn Laid(comptime look: Look) type {
    return struct {
        const n = comptime set_fields(look);
        pub const list: [n]u8 = undefined;
    };
}

fn laid(comptime look: Look) usize {
    return Laid(look).list.len;
}

fn looks() void {
    _ = laid(.{ .side = .end, .gap = 1 });
    _ = laid(.{ .side = .flex_start, .gap = 1 }); // #error(S012): Side has no member 'flex_start'
}

pub fn main() void {
    uses(1);
    types();
    layouts();
    sizes();
    looks();
}
