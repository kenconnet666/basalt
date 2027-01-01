"""同一个表达式放在不同的位置（return、实参、字段、for 的头、插值的洞、if 的条件……），和先存进变量再用是不是一样：
编得过、结果也一样。一种写法换个位置就不认，单个用例碰不到（2027-01-01：for 头里的 T{ .x = 1 }、落到泛型函数的 .init(…)）。

    python -X utf8 tools/check/place_same.py build/win-debug/basalt.exe [--only=片段] [--show=20]

每一格是一个小函数，编不过的一格格单独报（编译器一次能报许多条，按行认是哪一格），编得过的跑起来比结果。2027-01-01 加的。
"""
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "place"

HEAD = """import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, EnumArray};

const Color = enum { red, green, blue };

@derive(.eq)
const Point = struct {
    x: i32 = 0,
    y: i32 = 0,

    pub const origin = Point{};
    pub fn of(x: i32, y: i32) Point { return .{ .x, .y }; }
    pub fn all(v: $T) Point { return .{ .x = v as i32, .y = v as i32 }; }
    pub fn sum(self: Point) i32 { return self.x + self.y; }
    pub fn moved(self: Point, by: i32) Point { return .{ .x = self.x + by, .y = self.y + by }; }
    pub fn checked(x: i32) !Point { return if (x < 0) error.negative else .{ .x }; }
    pub fn operator+(a: Point, b: Point) Point { return .{ .x = a.x + b.x, .y = a.y + b.y }; }
    pub fn format(self: Point, w: io.Writer) !void { try w.print($"<{self.x} {self.y}>"); }
};

const Shape = union(enum) { dot, circle: i32, box: Point };
const Pair(T: type) = struct { a: T, b: T };
const Count = struct {
    left: u32,
    pub fn next(self: *Count) ?u32 {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.left;
    }
};

fn maybe(x: i32) ?i32 { return if (x > 0) x else null; }
fn risky(x: i32) !i32 { return if (x > 0) x else error.small; }
fn twice(f: Fn(i32) i32, x: i32) i32 { return f(f(x)); }
fn pick(c: Color) Color { return c; }
const table = [_]i32{ 3, 1, 4, 1, 5 };
fn same(T: type, x: T) T { return x; }
const Keeper(T: type) = struct { fn take(self: *const Self, x: T) T { _ = self; return x; } };
"""

# 名字、表达式、类型、怎么印出来
EXPRS = [
    ("int", "n + 2", "i32", "{v}"),
    ("neg", "-n", "i32", "{v}"),
    ("cast", "n as i64 as i32", "i32", "{v}"),
    ("if", "if (n > 1) 7 else 8", "i32", "{v}"),
    ("if_struct", "if (n > 1) Point{ .x = 1 } else Point.origin", "Point", "{v}"),
    ("if_land", "if (n > 1) .{ .x = 1 } else .origin", "Point", "{v}"),
    ("switch", "switch (n) { 1 => 10, 3 => 30, else => 0 }", "i32", "{v}"),
    ("switch_land", "switch (n) { 1 => .origin, else => .{ .y = n } }", "Point", "{v}"),
    ("typed", "Point{ .x = n, .y = 2 }", "Point", "{v}"),
    ("typed_empty", "Point{}", "Point", "{v}"),
    ("land", ".{ .x = n }", "Point", "{v}"),
    ("decl_const", ".origin", "Point", "{v}"),
    ("decl_fn", ".of(n, 4)", "Point", "{v}"),
    ("decl_generic", ".all(n)", "Point", "{v}"),
    ("decl_try", "try .checked(n)", "Point", "{v}"),
    ("method", "Point.of(n, 1).moved(2)", "Point", "{v}"),
    ("op", "Point.of(n, 1) + .of(1, n)", "Point", "{v}"),
    ("generic_lit", "Pair(i32){ .a = n, .b = 2 }.a", "i32", "{v}"),
    ("enum", ".green", "Color", "{#tag_name(v)}"),
    ("enum_fn", "pick(.blue)", "Color", "{#tag_name(v)}"),
    ("union_void", ".dot", "Shape", "{#tag_name(v)}"),
    ("union_lit", ".{ .circle = n }", "Shape", "{v.circle}"),
    ("union_nested", ".{ .box = .{ .x = n } }", "Shape", "{v.box}"),
    ("try", "try risky(n)", "i32", "{v}"),
    ("catch", "risky(-n) catch 9", "i32", "{v}"),
    ("catch_err", "risky(-n) catch |e| if (e == error.small) 1 else 2", "i32", "{v}"),
    ("orelse", "maybe(-n) ?? 6", "i32", "{v}"),
    ("unwrap", "maybe(n).!", "i32", "{v}"),
    ("optional", "maybe(n)", "?i32", "{v:?}"),
    ("null", "null", "?i32", "{v:?}"),
    ("tuple", ".{ n, 2 as i32 }.0", "i32", "{v}"),
    ("array_index", "[_]i32{ 5, 6, 7, 8 }[n as usize]", "i32", "{v}"),
    ("array", ".{ n, 2, 3 }", "[3]i32", "{v:?}"),
    ("array_typed", "[_]i32{ n, 2, 3 }", "[3]i32", "{v:?}"),
    ("slice", "table[1..3]", "[]const i32", "{v:?}"),
    ("slice_lit", "&.{ 4, 5 }", "[]const i32", "{v:?}"),
    ("lambda_call", "twice(|x| => x * 2, n)", "i32", "{v}"),
    ("lambda", "|x| => x + n", "Fn(i32) i32", "{v(1)}"),
    ("cmp", "n > 2 and n < 9", "bool", "{v}"),
    ("is", "(Shape{ .circle = n }) is .circle", "bool", "{v}"),
    ("in", "n in [1..5)", "bool", "{v}"),
    ("in_set", "n in .{ 2, 3 }", "bool", "{v}"),
    ("text", "\"ab\" ++ \"c\"", "[]const u8", "{v}"),
    ("builtin", "#max(n, 2)", "i32", "{v}"),
    ("max_order", "#max(.{ n, 2 as u8 }, .{ 1, 9 })", ".{ i32, u8 }", "{v.0} {v.1}"),
    ("join", "[_]i32{ n, 1 } ++ [_]i32{n + 1}", "[3]i32", "{v[0]} {v[1]} {v[2]}"),
    ("generic_call", "#min(n, table[2])", "i32", "{v}"),
]

# 名字、函数体（E 是表达式，T 是类型，P 是打印那个值 v 的语句）
PLACES = [
    ("typed_var", "    const v: T = E;\n    P\n"),
    ("assign", "    var v: T = undefined;\n    v = E;\n    P\n"),
    ("argument", "    show_K(E);\n"),
    ("returned", "    const v = try give_K(n);\n    P\n", None, lambda e: not e.startswith("|")),
    ("lambda_result", "    const f: Fn(i32) !T = |_| => E;\n    const v = try f(0);\n    P\n", None, lambda e: not e.startswith("|")),
    ("lambda_block", "    const f: Fn(i32) !T = |_| => { return E; };\n    const v = try f(0);\n    P\n", None, lambda e: not e.startswith("|")),
    ("field", "    const s = Hold_K{ .v = E };\n    const v = s.v;\n    P\n"),
    ("field_land", "    const s: Hold_K = .{ .k = 1, .v = E };\n    const v = s.v;\n    P\n"),
    ("array_item", "    const s = [_]T{ E, E };\n    const v = s[1];\n    P\n"),
    ("array_land", "    const s: [2]T = .{ E, E };\n    const v = s[1];\n    P\n"),
    ("slice_item", "    const s: []const T = &.{ E, E };\n    const v = s[1];\n    P\n"),
    ("paren", "    const v: T = (E);\n    P\n"),
    ("if_arm", "    const v: T = if (n > 0) E else E;\n    P\n"),
    ("if_block", "    var v: T = undefined;\n    if (n > 0) v = E else v = E;\n    P\n"),
    ("switch_arm", "    const v: T = switch (n) { 0 => E, else => E };\n    P\n"),
    ("for_body", "    for _ in [0..1) { const v: T = E; P }\n"),
    ("for_list", "    for v in [_]T{E} { P }\n"),
    ("for_struct", "    for v in Hold_K{ .v = E }.one()[0..] { P }\n"),
    ("optional", "    const o: ?T = E;\n    if (o) |v| { P }\n", lambda t: not t.startswith("?")),
    ("coalesce", "    const o: ?T = null;\n    const v = o ?? (E);\n    P\n", lambda t: not t.startswith("?")),
    ("catch_value", "    const r: !T = error.small;\n    const v = r catch (E);\n    P\n"),
    ("defer_block", "    defer { const v: T = E; P }\n", None, lambda e: "try" not in e),
    ("push", "    var xs = List(T).init(mem.c_allocator());\n    defer xs.deinit();\n    xs.push(E);\n    const v = xs.items[0];\n    P\n"),
    ("element", "    var xs: [2]T = undefined;\n    xs[1] = E;\n    const v = xs[1];\n    P\n"),
    ("through_pointer", "    var x: T = undefined;\n    const p = &x;\n    p.* = E;\n    const v = x;\n    P\n"),
    ("type_argument", "    const v = same(T, E);\n    P\n"),
    ("method_argument", "    const v = (Keeper(T){}).take(E);\n    P\n"),
    ("generic_field", "    const s = Pair(T){ .a = E, .b = E };\n    const v = s.b;\n    P\n"),
    ("union_payload", "    const s: Maybe_K = .{ .some = E };\n    const v = s.some;\n    P\n"),
    ("while_body", "    var i: u32 = 0;\n    while (i < 1) : (i += 1) { const v: T = E; P }\n"),
    ("errdefer_body", "    errdefer { const v: T = E; P }\n    const v: T = E;\n    P\n", None, lambda e: "try" not in e),
    ("captured", "    const g: Fn() void = || => { const v: T = E; P };\n    g();\n", None, lambda e: "try" not in e),
    ("at_compile_time", "    const v: T = comptime (at_compile_time_K(3) catch #panic(\"no\"));\n    P\n", None, lambda e: not e.startswith("|")),
    ("default_field", "    const s = Hold_K{ .v = E };\n    const t = Hold_K{ ..s, .k = 2 };\n    const v = t.v;\n    P\n"),
]


def cells(only):
    for e in EXPRS:
        for p in PLACES:
            name = f"{e[0]}_in_{p[0]}"
            if only and only not in name:
                continue
            if len(p) > 2 and p[2] and not p[2](e[2]):
                continue
            if len(p) > 3 and not p[3](e[1]):
                continue
            yield name, e, p


def program(todo):
    """整份程序和每一行属于哪一格"""
    text, owner = HEAD, {}
    for k, (_, value, kind, shown) in {e[0]: e for _, e, _ in todo}.items():
        text += f'\nconst Hold_{k} = struct {{ k: u8 = 0, v: {kind}, fn one(self: *const Hold_{k}) [1]{kind} {{ return .{{self.v}}; }} }};\n'
        text += f'const Maybe_{k} = union(enum) {{ none, some: {kind} }};\n'
        text += f"fn at_compile_time_{k}(n: i32) !{kind} {{ return {value}; }}\n" if not value.startswith("|") else ""
        text += f'fn show_{k}(v: {kind}) void {{ io.print($"{shown}"); }}\n'
    text += "\n"
    given = set()
    for name, (k, value, kind, shown), place in todo:
        if k not in given and place[0] == "returned":
            given.add(k)
            owner[text.count("\n") + 1] = name.split("_in_")[0] + "_in_returned"
            text += f"fn give_{k}(n: i32) !{kind} {{ return {value}; }}\n"
        body = re.sub(r"\bE\b", lambda _: value, place[1])
        body = re.sub(r"\bT\b", lambda _: kind, body).replace("_K", f"_{k}")
        body = re.sub(r"\bP\b", lambda _: f'io.print($"{shown}");', body)
        first = text.count("\n") + 1
        text += f"fn {name}(n: i32) !void {{\n    _ = n;\n{body}}}\n"
        for i in range(first, text.count("\n") + 1):
            owner[i] = name
    text += "\npub fn main() !void {\n"
    for name, *_ in todo:
        text += f'    io.print("{name} "); try {name}(3); io.println("");\n'
    return text + "}\n", owner


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    more = dict(a[2:].split("=", 1) for a in sys.argv[1:] if a.startswith("--") and "=" in a)
    exe = pathlib.Path(args[0]).resolve()
    OUT.mkdir(parents=True, exist_ok=True)
    todo, refused = list(cells(more.get("only", ""))), {}
    whole = len(todo)
    import os
    env = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=str(ROOT))
    while True:
        text, owner = program(todo)
        file = OUT / "place.bsl"
        file.write_text(text, encoding="utf-8", newline="\n")
        p = subprocess.run([exe, "check", file], capture_output=True, text=True, encoding="utf-8", errors="replace",
                           env=env, cwd=ROOT)
        found = {}
        for m in re.finditer(r"place\.bsl:(\d+):\d+: error\[(\w+)\]: (.*)", p.stdout + p.stderr):
            found.setdefault(owner.get(int(m[1]), "?"), f"{m[2]} {m[3]}")
        if not found:
            break
        before = len(todo)
        for n, why in found.items():
            refused.setdefault(n, why)
        todo = [c for c in todo if c[0] not in found]
        if len(todo) == before:
            print((p.stdout + p.stderr)[-3000:])
            return 1
    p = subprocess.run([exe, "build", OUT / "place.bsl", "-o", OUT / "place.exe"], capture_output=True, text=True,
                       encoding="utf-8", errors="replace", env=env, cwd=ROOT)
    if p.returncode:
        print((p.stdout + p.stderr)[-3000:])
        return 1
    ran = subprocess.run([OUT / "place.exe"], capture_output=True, text=True, encoding="utf-8", errors="replace")
    said = dict(l.split(" ", 1) for l in ran.stdout.splitlines() if " " in l)
    right, wrong = {}, []
    for name, *_ in todo:
        k = name.split("_in_")[0]
        got = said.get(name)
        right.setdefault(k, got)
        if got != right[k]:
            wrong.append(f"{name}: {got!r}, elsewhere {right[k]!r}")
    show = int(more.get("show", 40))
    for n, why in list(refused.items())[:show]:
        print(f"  refused  {n}: {why[:150]}")
    for w in wrong[:show]:
        print(f"  differs  {w}")
    if ran.returncode:
        print(f"  the program stopped: {ran.returncode} {ran.stderr[-400:]}")
    print(f"{whole} cells, {len(refused)} refused, {len(wrong)} differ")
    return 1 if wrong or ran.returncode else 0


if __name__ == "__main__":
    sys.exit(main())
