// json 读写联合（std.md 第 5 节）：有名字的带着是哪一种 {"变体名": 载荷}、没有载荷的是 "变体名"；A | B 和 .unions = .untagged 的不带——
// 写只写载荷，读按先后挨个试（null 给没有载荷的）；类型写了 json_tag() 时标签在对象里面——{"type": "变体名", 载荷的字段…}，读时先找标签再读那个变体（标签在哪个位置都行）；
// 语言的 #union_init(T, "名字", 载荷) 按编译期的名字造变体
// #output: named {"line":{"who":"a","text":"hi"}} {"left":{"who":"a","online":2}} "typing" left 2 typing typing
// #output: choice "hi" 7 7
// #output: named errors wrong_type wrong_type wrong_type syntax
// #output: untagged 42 | hi | none | [1.5,2]
// #output: tagged circle 2 | rect 3x4 | empty
// #output: write {"kind":"circle","r":2} {"kind":"empty"} {"square":7}
// #output: errors missing_field wrong_type
// #output: union_init square 9
import std.io;
import std.core.mem;
import std.core.json;
import std.core.collections.RawList;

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

const Event = union(enum) {
    line: struct { who: []const u8, text: []const u8 },
    joined: struct { who: []const u8, online: u32 },
    left: struct { who: []const u8, online: u32 }, // 内容和 joined 一样：不写是哪一种就分不清
    typing,
};

fn said(a: mem.Allocator, v: $T) []const u8 {
    return json.to_text(a, v) catch "?";
}

fn problem(a: mem.Allocator, text: []const u8) []const u8 {
    return if (json.parse(Event, a, text)) |_| "ok" else |e| #error_name(e);
}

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

    const line = said(a, Event{ .line = .{ .who = "a", .text = "hi" } });
    const left = said(a, Event{ .left = .{ .who = "a", .online = 2 } });
    const back = try json.parse(Event, a, left);
    const kinds = .{ try json.parse(Event, a, "\"typing\""), try json.parse(Event, a, "{ \"typing\": null }") };
    io.println($"named {line} {left} {said(a, Event.typing)} {#tag_name(back)} {back.left.online} {#tag_name(kinds.0)} {#tag_name(kinds.1)}");
    const x: []const u8 | u32 = "hi";
    const y = try json.parse([]const u8 | u32, a, "7");
    io.println($"choice {said(a, x)} {said(a, y)} {said(a, Plain{ .square = 7 }).len - 5}");
    io.println($"named errors {problem(a, "\"line\"")} {problem(a, "{\"nope\":1}")} {problem(a, "42")} {problem(a, "{\"typing\":null,\"left\":1}")}");

    const loose = json.Options{ .unions = .untagged };
    const n = try json.parse(Any, a, "42", loose);
    const t = try json.parse(Any, a, "\"hi\"", loose);
    const z = try json.parse(Any, a, "null", loose);
    const l = try json.parse(Any, a, "[1.5, 2]", loose);
    var buf: RawList(u8) = .{};
    defer buf.deinit(a);
    var w = io.ListWriter{ .list = &buf, .a };
    try json.write_with(w.writer(), l, loose);
    io.println($"untagged {n.number} | {t.text} | {show_any(z)} | {buf.items}");

    // 标签放在哪都行：先找标签、再按那个变体读（载荷的结构体不报多出来的标签）
    const c = try json.parse(Shape, a, "{\"r\": 2, \"kind\": \"circle\"}", .{});
    const r = try json.parse(Shape, a, "{\"kind\": \"rect\", \"w\": 3, \"h\": 4}", .{ .ignore_unknown = false });
    const e = try json.parse(Shape, a, "{\"kind\": \"empty\"}", .{});
    io.println($"tagged {#tag_name(c)} {c.circle.r} | {#tag_name(r)} {r.rect.w}x{r.rect.h} | {#tag_name(e)}");

    var out: RawList(u8) = .{};
    defer out.deinit(a);
    var ow = io.ListWriter{ .list = &out, .a };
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
