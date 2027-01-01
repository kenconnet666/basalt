"""“类型 × 操作”整张表：每一种类型打印、比相等、比先后、算哈希、当 HashMap 的键、存成 JSON 再读回、编译期算、装进列表 / 可空 /
数组 / 元组……哪一格编不过、哪一格结果不对。一种类型碰上某个操作才坏的，单个用例碰不到（同 place_same.py 的想法）。

    python -X utf8 tools/check/type_table.py build/win-debug/basalt.exe [--only=片段] [--show=60]

编不过、说得通的登记在 REFUSED 里，别的就是缺口。2027-01-01 加的，头一趟翻出来的：数组没有先后、切片和 EnumSet 当不了键、
`?按位排的结构体` 比不了相等、`fmt.parse_int(u1, …)` 当场停下……
"""
import os
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out" / "types"

HEAD = """import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.json;
import std.core.time.{Date, Duration};
import std.core.collections.{List, HashMap, SortedMap, Set, EnumSet, EnumArray};

const Color = enum { red, green, blue };
@derive(.order)
const Level = enum(u8) { low = 1, high = 9 };
@derive(.eq, .hash, .order)
const Point = struct { x: i32 = 0, y: i32 = 0 };
@derive(.eq, .hash, .order)
const Named = struct { name: []const u8, at: ?Point = null, kinds: [2]Level = .{ .low, .high } };
const Bits = packed struct(u16) { a: u5 = 0, on: bool = false, kind: Level = .low, rest: u2 = 0 };
@derive(.eq, .hash, .order)
const Shape = union(enum) { dot, circle: u32, box: Point, label: []const u8 };
@derive(.eq, .hash, .order)
const Pair(A: type, B: type) = struct { a: A, b: B };
@flags
const Mode = enum(u8) { read, write, run };
"""

# 名字、类型、小的值、大的值（a < b）
TYPES = [
    ("boolean", "bool", "false", "true"),
    ("u1", "u1", "0", "1"),
    ("u3", "u3", "2", "7"),
    ("i24", "i24", "-8388608", "77"),
    ("u64", "u64", "1", "18446744073709551615"),
    ("i128", "i128", "-170141183460469231731687303715884105728", "5"),
    ("u256", "u256", "3", "115792089237316195423570985008687907853269984665640564039457584007913129639935"),
    ("f16", "f16", "0.5", "1.5"),
    ("f32", "f32", "-0.1", "3.25"),
    ("f64", "f64", "0.1", "1e300"),
    ("f128", "f128", "0.25", "2.5"),
    ("d64", "d64", "1.10", "2.05"),
    ("color", "Color", ".red", ".blue"),
    ("ordered", "Level", ".low", ".high"),
    ("flags", "Mode", ".read", ".read | .run"),
    ("point", "Point", ".{ .x = 1 }", ".{ .x = 1, .y = 4 }"),
    ("nested", "Named", '.{ .name = "a" }', '.{ .name = "a", .at = .{ .x = 2 } }'),
    ("bits", "Bits", ".{ .a = 3 }", ".{ .a = 3, .on = true, .kind = .high }"),
    ("generic", "Pair(u8, Color)", ".{ .a = 1, .b = .red }", ".{ .a = 1, .b = .green }"),
    ("shape", "Shape", ".{ .circle = 4 }", '.{ .label = "x" }'),
    ("union_void", "Shape", ".dot", ".{ .box = .{ .x = 1 } }"),
    ("tuple", ".{ i32, []const u8 }", '.{ 1, "b" }', '.{ 1, "c" }'),
    ("array", "[3]u8", ".{ 1, 2, 3 }", ".{ 1, 3, 0 }"),
    ("array2", "[2][2]i32", ".{ .{ 1, 2 }, .{ 3, 4 } }", ".{ .{ 1, 2 }, .{ 3, 5 } }"),
    ("vector", "#Vector(4, f32)", ".{ 1, 2, 3, 4 }", ".{ 1, 2, 3, 5 }"),
    ("text", "[]const u8", '"ab"', '"b"'),
    ("slice", "[]const i32", "&.{ 1, 2 }", "&.{ 1, 2, 0 }"),
    ("optional", "?u32", "null", "7"),
    ("optional_struct", "?Point", "null", ".{ .x = 3 }"),
    ("date", "Date", ".of(2026, 12, 31)", ".of(2027, 1, 1)"),
    ("duration", "Duration", ".from_ms(5)", ".from_secs(2)"),
    ("enum_set", "EnumSet(Color)", ".of(&.{.red})", ".of(&.{ .red, .blue })"),
    ("enum_array", "EnumArray(Color, u8)", ".filled(1)", ".init(.{ .red = 1, .green = 2, .blue = 0 })"),
]

# 名字、函数体（T 类型，A、B 两个值）；最后打印一行，期望什么写在第三格（None：照第一个类型以外人看）
OPS = [
    ("debug_print", '    const a: T = A;\n    const t = fmt.alloc_print(al, $"{a:?}");\n    io.print($"{t.len != 0}");\n', "true"),
    ("equal", '    const a: T = A;\n    const b: T = B;\n    const c: T = A;\n    io.print($"{a == c} {a == b} {a != b}");\n', "true false true"),
    ("less", '    const a: T = A;\n    const b: T = B;\n    io.print($"{a < b} {b < a} {a <= a} {b >= a}");\n', "true false true true"),
    ("sorted", "    var xs = [_]T{ B, A, B, A };\n    xs[0..].sort();\n    const a: T = A;\n    const b: T = B;\n    io.print($\"{(.{ xs[0], xs[1], xs[2] }) == (.{ a, a, b })}\");\n", "true"),
    ("sort_key", "    var xs = [_]T{ B, A };\n    xs[0..].sort_by_key(|x| => .{ x.*, 1 as u8 });\n    const a: T = A;\n    io.print($\"{(.{xs[0]}) == (.{a})}\");\n", "true"),
    ("hash", '    const a: T = A;\n    const b: T = B;\n    const c: T = A;\n    io.print($"{#hash(a) == #hash(c)} {#hash(a) == #hash(b)}");\n', "true false"),
    ("map_key", '    var m: HashMap(T, u32) = .{};\n    const a: T = A;\n    const b: T = B;\n    m.put(al, a, 1);\n    m.put(al, b, 2);\n    m.put(al, a, 3);\n    io.print($"{m.len()} {m.get(a) ?? 0} {m.get(b) ?? 0}");\n', "2 3 2"),
    ("sorted_key", '    var m: SortedMap(T, u32) = .{};\n    const a: T = A;\n    const b: T = B;\n    m.put(al, b, 2);\n    m.put(al, a, 1);\n    for _, v in m { io.print($"{v}"); }\n', "12"),
    ("set", '    var s: Set(T) = .{};\n    const a: T = A;\n    _ = s.put(al, a);\n    _ = s.put(al, a);\n    io.print($"{s.len()} {s.contains(a)}");\n', "1 true"),
    ("json", '    for v in [_]T{ A, B } {\n        const t = try json.to_text(al, v);\n        const back = try json.parse(T, al, t, .{});\n        io.print($"{(.{v}) == (.{back})} ");\n    }\n', "true true"),
    ("list", '    var xs = List(T).init(al);\n    xs.push(A);\n    xs.push(B);\n    const b: T = B;\n    io.print($"{xs.items.len} {(.{xs.items[1]}) == (.{b})}");\n', "2 true"),
    ("contains", '    const xs = [_]T{ A, B };\n    const b: T = B;\n    io.print($"{xs[0..].contains(b)} {xs[0..1].contains(b)}");\n', "true false"),
    ("index_of", '    const xs = [_]T{ A, B };\n    const b: T = B;\n    io.print($"{xs[0..].index_of(b) ?? 9}");\n', "1"),
    ("optional_equal", "    const o: ?T = B;\n    const b: T = B;\n    const a: T = A;\n    io.print($\"{o == b} {o == a}\");\n", "true false"),
    ("in_tuple", "    const a: T = A;\n    const b: T = B;\n    io.print($\"{(.{ 1 as u8, a }) == (.{ 1 as u8, a })} {(.{ 1 as u8, a }) == (.{ 1 as u8, b })}\");\n", "true false"),
    ("compile_time", '    const same = comptime equal_at_ct_K();\n    io.print($"{same}");\n', "true"),
    ("swap", "    var a: T = A;\n    var b: T = B;\n    .{ a, b } = .{ b, a };\n    const was: T = A;\n    io.print($\"{(.{b}) == (.{was})}\");\n", "true"),
    ("generic", '    const a: T = A;\n    io.print($"{(.{pass(a)}) == (.{a})}");\n', "true"),
    ("interp_width", '    const a: T = A;\n    const t = fmt.alloc_print(al, $"{a:?}");\n    const u = fmt.alloc_print(al, $"{t:>60}");\n    io.print($"{u.len >= 60}");\n', "true"),
    ("expect", "    const a: T = A;\n    const b: T = A;\n    try #expect(a == b);\n    io.print(\"ok\");\n", "ok"),
    ("global", '    io.print($"{(.{kept_K}) == (.{(kept_K)})}");\n', "true"),
]

# 编不过、说得通的：操作 → 哪些类型（登记在这里的不报；登记了却编得过也报：该从这里拿掉了）
NO_ORDER = {"color", "flags", "bits", "enum_set", "enum_array"}  # 没写 @derive(.order) 的、没有先后可言的
REFUSED = {
    "equal": {"slice"},  # 切片比内容写 xs.eql(ys)
    "expect": {"slice", "vector"},
    "less": NO_ORDER | {"boolean", "text", "slice", "optional", "optional_struct"},  # 文字写 a.compare(b) < 0，可空的先定没有值时当什么
    "optional_equal": {"slice", "optional", "optional_struct"},
    "sorted": NO_ORDER | {"vector"}, "sort_key": NO_ORDER | {"vector"}, "sorted_key": NO_ORDER | {"vector"},
}
BY_LANE = {"vector__equal", "vector__less"}  # 向量的 ==、< 一个分量一个结果


def cells(only):
    for t in TYPES:
        for o in OPS:
            name = f"{t[0]}__{o[0]}"
            if name not in BY_LANE and (not only or only in name):
                yield name, t, o


def program(todo):
    text, owner = HEAD + "\nfn pass(x: $T) T { return x; }\n", {}
    for k, kind, a, b in {t[0]: t for _, t, _ in todo}.values():
        for name in (f"{k}__global", f"{k}__compile_time"):
            if not any(n == name for n, *_ in todo):
                continue
            owner[text.count("\n") + 1] = name
            if name.endswith("global"):
                text += f"const kept_{k}: {kind} = {a if not a.startswith('.of') and not a.startswith('.from') and not a.startswith('.fil') else 'comptime ' + a};\n"
            else:
                text += f"fn equal_at_ct_{k}() bool {{ const a: {kind} = {a}; const b: {kind} = {a}; return (.{{a}}) == (.{{b}}); }}\n"
    for name, (k, kind, a, b), (_, body, _) in todo:
        first = text.count("\n") + 1
        body = re.sub(r"\bA\b", lambda _: a, body)
        body = re.sub(r"\bB\b", lambda _: b, body)
        body = re.sub(r"\bT\b", lambda _: kind, body).replace("_K", f"_{k}")
        text += f"fn {name}(al: mem.Allocator) !void {{\n    _ = al;\n{body}}}\n"
        for i in range(first, text.count("\n") + 1):
            owner[i] = name
    text += "\npub fn main() !void {\n    var arena = mem.Arena.init(mem.c_allocator());\n    defer arena.deinit();\n    const al = arena.allocator();\n"
    for name, *_ in todo:
        text += f'    io.print("\\n{name} "); {name}(al) catch |e| io.print($"error.{{e}}");\n'
    return text + '    io.println("");\n}\n', owner


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    more = dict(a[2:].split("=", 1) for a in sys.argv[1:] if a.startswith("--") and "=" in a)
    exe = pathlib.Path(args[0]).resolve()
    OUT.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, BASALT_DAEMON="0", BASALT_HOME=str(ROOT))
    go = lambda *cmd: subprocess.run([str(c) for c in cmd], capture_output=True, text=True, encoding="utf-8",
                                     errors="replace", env=env, cwd=ROOT)
    todo, refused = list(cells(more.get("only", ""))), {}
    whole, file = len(todo), OUT / "types.bsl"
    while True:
        text, owner = program(todo)
        file.write_text(text, encoding="utf-8", newline="\n")
        p = go(exe, "check", file)
        said = p.stdout + p.stderr
        found = {}
        for block in re.split(r"\n(?=\S)", said):  # 错在标准库里的，看它的备注指回哪一行
            m = re.match(r"(?:.*[/\\])?types\.bsl:(\d+):\d+: error\[(\w+)\]: (.*)", block)
            e = re.match(r".*: error\[(\w+)\]: (.*)", block)
            if m:
                found.setdefault(owner.get(int(m[1]), "?"), f"{m[2]} {m[3]}")
            elif e:
                for n in re.findall(r"types\.bsl:(\d+):\d+: note", block):
                    found.setdefault(owner.get(int(n), "?"), f"{e[1]} {e[2]}")
            for n in re.findall(r"the same on lines? ([\d, ]+)", block) if (m or e) else []:
                for i in re.findall(r"\d+", n):
                    found.setdefault(owner.get(int(i), "?"), f"{(m or e).groups()[-2]} {(m or e).groups()[-1]}")
        if not found:
            break
        left = [c for c in todo if c[0] not in found]
        for n, why in found.items():
            refused.setdefault(n, why)
        if len(left) == len(todo):
            print(said[-3000:])
            return 1
        todo = left
    p = go(exe, "build", file, "-o", OUT / "types.exe")
    if p.returncode:
        print((p.stdout + p.stderr)[-3000:])
        return 1
    ran = subprocess.run([OUT / "types.exe"], capture_output=True, text=True, encoding="utf-8", errors="replace")
    got = dict(l.split(" ", 1) for l in ran.stdout.splitlines() if " " in l)
    want = {o[0]: o[2] for o in OPS}
    wrong = [f"{n}: {got.get(n, '').strip()!r}, want {want[n.split('__')[1]]!r}" for n, *_ in todo
             if got.get(n, "").strip() != want[n.split("__")[1]]]
    fine = {f"{t}__{o}" for o, ts in REFUSED.items() for t in ts}
    wrong += [f"{n}: compiles now, take it out of REFUSED" for n, *_ in todo if n in fine]
    known = [n for n in refused if n in fine]
    refused = {n: w for n, w in refused.items() if n not in fine}
    show = int(more.get("show", 60))
    for n, why in list(refused.items())[:show]:
        print(f"  refused  {n}: {why[:170]}")
    for w in wrong[:show]:
        print(f"  wrong    {w}")
    if ran.returncode:
        print(f"  the program stopped: {ran.returncode} {ran.stderr[-500:]}")
    print(f"{whole} cells, {len(known)} refused on purpose, {len(refused)} refused, {len(wrong)} wrong")
    return 1 if wrong or refused or ran.returncode else 0


if __name__ == "__main__":
    sys.exit(main())
