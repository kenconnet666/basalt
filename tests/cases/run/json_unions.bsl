// json 读写联合（std.md 第 5 节）：默认不带标签——写只写载荷，读按声明的先后挨个试（null 给没有载荷的变体）；
// 类型写了 json_tag() 时带标签——{"type": "变体名", 载荷的字段…}，读时先找标签再读那个变体（标签在哪个位置都行）；
// 语言的 #union_init(T, "名字", 载荷) 按编译期的名字造变体
// #output: untagged 42 | hi | none | [1.5,2]
// #output: tagged circle 2 | rect 3x4 | empty
// #output: write {"kind":"circle","r":2} {"kind":"empty"} 7
// #output: errors missing_field wrong_type
// #output: union_init square 9
import std.core.io;
import std.core.mem;
import std.core.json;
import std.core.collections.List;

const Any = union(enum) {
    number: i64,
    text: []const u8,
    nothing,
    list: []f64,
};

const Circle = struct {
    r: f64,
};

const Rect = struct {
    w: f64,
    h: f64,
};

const Shape = union(enum) {
    circle: Circle,
    rect: Rect,
    empty,

    pub fn json_tag() []const u8 {
        return "kind";
    }
};

const Plain = union(enum) {
    square: u32,
    none,
};

fn show_any(v: Any) []const u8 {
    return switch (v) {
        .number => "number",
        .text => "text",
        .nothing => "none",
        .list => "list",
    };
}

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();

    const n = try json.parse(Any, a, "42", .{});
    const t = try json.parse(Any, a, "\"hi\"", .{});
    const z = try json.parse(Any, a, "null", .{});
    const l = try json.parse(Any, a, "[1.5, 2]", .{});
    var buf: List(u8) = .{};
    defer buf.deinit(a);
    var w = io.ListWriter{ .list = &buf, .a = a };
    try json.write(w.writer(), l);
    io.println($"untagged {n.number} | {t.text} | {show_any(z)} | {buf.items}");

    // 标签放在哪都行：先找标签、再按那个变体读（载荷的结构体不报多出来的标签）
    const c = try json.parse(Shape, a, "{\"r\": 2, \"kind\": \"circle\"}", .{});
    const r = try json.parse(Shape, a, "{\"kind\": \"rect\", \"w\": 3, \"h\": 4}", .{ .ignore_unknown = false });
    const e = try json.parse(Shape, a, "{\"kind\": \"empty\"}", .{});
    io.println($"tagged {#tag_name(c)} {c.circle.r} | {#tag_name(r)} {r.rect.w}x{r.rect.h} | {#tag_name(e)}");

    var out: List(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a = a };
    try json.write(ow.writer(), c);
    try ow.writer().write(" ");
    try json.write(ow.writer(), Shape.empty);
    try ow.writer().write(" ");
    try json.write(ow.writer(), Plain{ .square = 7 });
    io.println($"write {out.items}");

    const missing: []const u8 = if (json.parse(Shape, a, "{\"r\": 1}", .{})) |_| "ok" else |err| #error_name(err);
    const unknown: []const u8 = if (json.parse(Shape, a, "{\"kind\": \"hexagon\"}", .{})) |_| "ok" else |err| #error_name(err);
    io.println($"errors {missing} {unknown}");

    const sq = #union_init(Plain, "square", 9 as u32);
    io.println($"union_init {#tag_name(sq)} {sq.square}");
}
