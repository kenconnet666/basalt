// 编译期的反射和 inline for（syntax.md 第 16 节）：#fields 的每一项是编译期的常量，inline for 把体按元素排开；
// if 的条件编译期就知道时只查走得到的那支（f.type == i32 才加）；#field 能读能写；break / continue
// #output: fields: x=3 y=1.5 label=a
// #output: ints: 9 true false Point
// #output: shape: circle radius f32 / square side f32 / empty void
// #output: range: [0][2] tuple: 0:1 1:two 2:true
// #output: array: 5 6 end string: a-b-c
// #output: copy: 4 2.5 b
// #output: layout: 0 4 8 embed: // true
// #output: kinds: signed int / unsigned int / slice / optional / struct / other / 32 64 u8 []const u8
// #output: methods: true true false false false
import std.core.io;
import std.core.collections.{List};

// 类型自省：按类型分开写（编译期就知道，只查走得到的那支）
fn describe(T: type) []const u8 {
    if (#type_kind(T) == .int) return if (#is_signed(T)) "signed int" else "unsigned int";
    if (#type_kind(T) == .slice) return "slice";
    if (#type_kind(T) == .optional) return "optional";
    if (#type_kind(T) == .struct_) return "struct";
    return "other";
}

const Point = struct { x: i32, y: f32, label: []const u8 };

const Shape = union(enum) {
    circle: f32,
    square: f32,
    empty,
};

fn print_fields(p: Point) void {
    io.print("fields:");
    inline for (#fields(Point)) |f| {
        io.print($" {f.name}={#field(p, f.name)}");
    }
    io.println("");
}

fn sum_ints(p: Point) i64 {
    var total: i64 = 0;
    inline for (#fields(Point)) |f| {
        if (f.type == i32) total += #field(p, f.name);
    }
    return total;
}

// 同名字段逐个拷过来（Partial 那种合并的样子）
fn copy_from(dst: *Point, src: Point) void {
    inline for (#fields(Point)) |f| {
        #field(dst, f.name) = #field(src, f.name);
    }
}

pub fn main() void {
    io.println($"kinds: {describe(i32)} / {describe(u8)} / {describe([]const u8)} / {describe(?u8)} / {describe(Point)} / {describe(bool)} / {#bits(i32)} {#bits(f64)} {#elem(?u8)} {#elem(*[]const u8)}");
    const p = Point{ .x = 3, .y = 1.5, .label = "a" };
    print_fields(p);
    var q = p;
    #field(q, "x") = 9;
    io.println($"ints: {sum_ints(q)} {#has_field(Point, "y")} {#has_field(Point, "z")} {#type_name(Point)}");
    // #has_method：类型上的函数（泛型实例的也算）；不是具名类型就是 false
    io.println($"methods: {#has_method(List(u8), "push")} {#has_method(List(u8), "deinit")} {#has_method(List(u8), "x")} {#has_method(Point, "x")} {#has_method(u32, "deinit")}");

    io.print("shape:");
    inline for (#fields(Shape), 0..) |f, i| {
        if (i > 0) io.print(" /");
        io.print($" {f.name}");
        if (f.type == f32) io.print($" {if (i == 0) "radius" else "side"} f32") else io.print(" void");
    }
    io.println("");

    io.print("range: ");
    inline for (0..3) |i| {
        if (i == 1) continue;
        io.print($"[{i}]");
    }
    io.print(" tuple:");
    inline for (.{ 1 as u8, "two", true }, 0..) |v, i| {
        io.print($" {i}:{v}");
    }
    io.println("");

    io.print("array: ");
    inline for ([_]u32{ 5, 6, 7 }) |v| {
        if (v == 7) break;
        io.print($"{v} ");
    }
    io.print("end string: ");
    inline for ("abc", 0..) |ch, i| {
        if (i > 0) io.print("-");
        const one = [_]u8{ch};
        io.print(&one);
    }
    io.println("");

    var r = Point{ .x = 0, .y = 0, .label = "" };
    copy_from(&r, .{ .x = 4, .y = 2.5, .label = "b" });
    io.println($"copy: {r.x} {r.y} {r.label}");

    // #offset_of 是 C 的 offsetof；#embed_file 把文件（相对这个 .bsl 的文件夹）当字符串常量
    const me = #embed_file("reflect.bsl");
    io.println($"layout: {#offset_of(Point, "x")} {#offset_of(Point, "y")} {#offset_of(Point, "label")} embed: {me[0..2]} {me.len > 100}");
}
