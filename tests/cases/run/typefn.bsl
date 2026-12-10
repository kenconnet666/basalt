// 类型函数（syntax.md 第 16.2 节）：返回 type 的函数在编译期跑，#Struct 照 #StructField 的列表造结构体，名字是实例名
// （C 里 typefn_Partial_typefn_Style）；同样的参数是同一个类型；类型函数自己不生成 C
// #output: apply: 9 2 3
// #output: merged: 9 7 1.5
// #output: names: Partial(Style) Pick(Style) u32
// #output: same: true 5
// #output: enum: bg fg radius 3 | radius=2
// #output: union: num 7 | text hi | none
// #batch: 4
import std.io;

const Style = struct { bg: u32, fg: u32, radius: f32 };

pub fn Partial(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    inline for (#fields(T), 0..) |f, i| fs[i] = .{ .name = f.name, .type = ?f.type, .default = null };
    return #Struct(&fs);
}

// 只留 u32 的字段
pub fn Pick(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    comptime var n: usize = 0;
    inline for (#fields(T)) |f| {
        if (f.type == u32) {
            fs[n] = .{ .name = f.name, .type = f.type };
            n += 1;
        }
    }
    return #Struct(fs[0..n]);
}

fn Same(T: type) type {
    return T;
}

// 字段名做成的枚举（同 Zig 的 std.meta.FieldEnum）：#fields 给 #StructField，#Enum 收 #EnumField
pub fn FieldEnum(T: type) type {
    comptime var ms: [#fields(T).len]#EnumField = undefined;
    inline for (#fields(T), 0..) |f, i| ms[i] = .{ .name = f.name, .value = i as i64 };
    return #Enum(&ms);
}

// 每个字段一个变体，再加一个没有载荷的 none（#Union 的变体也是 #StructField，void 是没有载荷）
pub fn OneOf(T: type) type {
    comptime var vs: [#fields(T).len + 1]#StructField = undefined;
    inline for (#fields(T), 0..) |f, i| vs[i] = .{ .name = f.name, .type = f.type };
    vs[#fields(T).len] = .{ .name = "none", .type = void };
    return #Union(&vs);
}

const Value = struct { num: i32, text: []const u8 };

fn show(v: OneOf(Value)) void {
    switch (v) {
        .num => |n| io.print($"num {n}"),
        .text => |s| io.print($"text {s}"),
        .none => io.print("none"),
    }
}

// 只覆盖写了的字段
pub fn apply(base: $T, patch: Partial(T)) T {
    var out = base;
    inline for (#fields(T)) |f| {
        if (#field(patch, f.name)) |v| #field(out, f.name) = v;
    }
    return out;
}

pub fn main() void {
    const style = Style{ .bg = 1, .fg = 2, .radius = 3 };
    const a = apply(style, .{ .bg = 9 }); // 没写的字段是默认值 null（#StructField 的 .default）
    io.println($"apply: {a.bg} {a.fg} {a.radius}");
    const theme: Partial(Style) = .{ .fg = 7 };
    const user: Partial(Style) = .{ .radius = 1.5 };
    const m = apply(apply(a, theme), user);
    io.println($"merged: {m.bg} {m.fg} {m.radius}");
    const pick: Pick(Style) = .{ .bg = 1, .fg = 2 };
    _ = pick;
    io.println($"names: {#type_name(Partial(Style))} {#type_name(Pick(Style))} {#type_name(Same(u32))}");
    const x: Same(u32) = 5;
    io.println($"same: {Partial(Style) == Partial(Style)} {x}");

    io.print("enum:");
    inline for (#fields(FieldEnum(Style))) |m| io.print($" {m.name}");
    const which: FieldEnum(Style) = .radius;
    io.println($" {#fields(FieldEnum(Style)).len} | {which}={which as i64}");

    io.print("union: ");
    show(.{ .num = 7 });
    io.print(" | ");
    show(.{ .text = "hi" });
    io.print(" | ");
    show(.none);
    io.println("");
}
