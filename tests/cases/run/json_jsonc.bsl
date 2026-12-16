// json 的 jsonc 选项：// 和 /* */ 注释、数组和对象最后的逗号（定长数组也认）、字符串里的 /* 不是注释、动态的 Value 一样认；
// 不开 jsonc 时同一段在注释那里报错（带行列；要的是键），没关上的块注释报 unexpected_end（列按字节）
// #output: name demo, items 1 2 3, pos -4 5, inner true, note a /* b */ c
// #output: value: 3 members, items has 2
// #output: plain json: wrong_type at $ (2:5)
// #output: unclosed comment: unexpected_end at $ (1:26)
import std.io;
import std.core.json;
import std.core.mem;

const Inner = struct {
    flag: bool = false,
};

const Config = struct {
    name: []const u8,
    items: []const u32,
    pos: [2]i32,
    inner: Inner = .{},
    note: []const u8 = "",
};

const text =
    \\{
    \\    // 名字
    \\    "name": "demo", /* 行内的块注释 */
    \\    "items": [1, 2, 3,], // 尾逗号
    \\    "pos": [-4, 5,],
    \\    /*
    \\      多行的块注释
    \\    */
    \\    "inner": { "flag": true, },
    \\    "note": "a /* b */ c",
    \\}
    \\// 结尾的注释
;

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    finish: {
        const a = arena.allocator();
        const c = json.parse(Config, a, text, .{ .jsonc = true }) catch |e| {
            io.println($"error {#error_name(e)}");
            break :finish;
        };
        io.println($"name {c.name}, items {c.items[0]} {c.items[1]} {c.items[2]}, pos {c.pos[0]} {c.pos[1]}, inner {c.inner.flag}, note {c.note}");
        const v = json.parse(json.Value, a, "{ \"a\": 1, \"items\": [true, null,], /* x */ \"b\": \"y\", }", .{ .jsonc = true }) catch |e| {
            io.println($"error {#error_name(e)}");
            break :finish;
        };
        const items = v.get("items").?;
        io.println($"value: {v.object.len} members, items has {items.array.len}");
        report("plain json", a, text, .{});
        report("unclosed comment", a, "{\"name\": \"x\" /* 没关上", .{ .jsonc = true });
    }
    arena.deinit();
}

fn report(what: []const u8, a: mem.Allocator, src: []const u8, opts: json.Options) void {
    var d = json.Diagnostic{};
    if (json.parse_diag(Config, a, src, opts, &d)) |_| {
        io.println($"{what}: parsed");
    } else |e| {
        io.println($"{what}: {#error_name(e)} at {d.path()} ({d.line}:{d.column})");
    }
}
