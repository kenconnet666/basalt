"""“能走一遍的 × 怎么走”整张表：切片、数组、各种容器、区间、迭代器、生成器，各用 for、带下标、并着另一串、接 seq 流水线、
break 出去、里头再套一层、在 try / defer 底下走……一种东西只在最普通的 for 里测过，换个走法才坏的，单个用例碰不到。

    python -X utf8 tools/check/iter_table.py build/win-debug/basalt.exe [--only=片段]

2027-01-01 加的（和 place_same、type_table、container_table 一路）。
"""
import type_table as table

table.HEAD = """import std.io;
import std.core.mem;
import std.core.fmt;
import std.core.seq;
import std.core.co;
import std.core.text;
import std.core.collections.{
    ArenaList, ArrayHashMap, BitSet, Deque, EnumArray, EnumSet, HashMap, List, RawList, Set, SlotMap, SmallList, SortedMap, SortedSet,
    enum_values
};

const N = enum(u32) { one = 1, two = 2, three = 3 };
const Count = struct { at: u32 = 0, pub fn next(self: *Count) ?u32 { if (self.at == 3) return null; self.at += 1; return self.at; } };
const Made = struct { pub fn iter(self: *const Made) Count { _ = self; return .{}; } };
const Spare = struct { xs: [3]u32 = .{ 1, 2, 3 } };
fn gen(y: *co.Yielder(u32)) !void { for i in [1 as u32 .. 4) { try y.put(i); } }
fn digit(s: []const u8) u32 { return s[0] - '0'; }
fn three_things() []const u32 { return &.{ 1, 2, 3 }; }
fn may_fail() ![]const u32 { return &.{ 1, 2, 3 }; }
fn maybe() ?[]const u32 { return &.{ 1, 2, 3 }; }
"""

# 名字、先写的几句、走的是什么、一项怎么看成 u32（x）
THINGS = [
    ("array", "var v = [_]u32{ 1, 2, 3 }; v[0] = 1;", "v", "x"),
    ("const_array", "const v = [_]u32{ 1, 2, 3 };", "v", "x"),
    ("slice", "const v: []const u32 = &.{ 1, 2, 3 };", "v", "x"),
    ("slice_of", "const v = [_]u32{ 9, 1, 2, 3 };", "v[1..]", "x"),
    ("array_ptr", "const w = [_]u32{ 1, 2, 3 }; const v = &w;", "v", "x"),
    ("field", "const v = Spare{};", "v.xs", "x"),
    ("literal", "", "[_]u32{ 1, 2, 3 }", "x"),
    ("call", "", "three_things()", "x"),
    ("try_call", "", "try may_fail()", "x"),
    ("default", "", "(maybe() ?? &.{})", "x"),
    ("range", "", "[1 as u32 .. 4)", "x"),
    ("range_closed", "", "[1 as u32 .. 3]", "x"),
    ("list_items", "var v = List(u32).init(al); v.append_slice(&.{ 1, 2, 3 });", "v.items", "x"),
    ("text_bytes", 'const v = "123";', "v", "(x - '0') as u32"),
    ("chars", 'const v = "123";', "text.chars(v)", "x as u32 - '0'"),
    ("split", 'const v = "1,2,3";', 'v.split(",")', "digit(x)"),
    ("lines", 'const v = "1\\n2\\n3";', "v.lines()", "digit(x)"),
    ("words", 'const v = "1 2  3";', "v.split_whitespace()", "digit(x)"),
    ("set", "var v: Set(u32) = .{}; _ = v.put(al, 1); _ = v.put(al, 2); _ = v.put(al, 3);", "v", "x"),
    ("sorted_set", "var v: SortedSet(u32) = .{}; _ = v.put(al, 2); _ = v.put(al, 1); _ = v.put(al, 3);", "v", "x"),
    ("deque", "var v: Deque(u32) = .{}; v.push_back(al, 2); v.push_back(al, 3); v.push_front(al, 1);", "v", "x"),
    ("bits", "var v = BitSet.init(al, 9); v.set(1); v.set(2); v.set(3);", "v", "x as u32"),
    ("enum_set", "const v = EnumSet(N).of(&.{ .one, .two, .three });", "v", "x as u32"),
    ("enum_values", "", "enum_values(N)", "x as u32"),
    ("iterator", "var v = Count{};", "v", "x"),
    ("iterator_value", "", "Count{}", "x"),
    ("has_iter", "const v = Made{};", "v", "x"),
    ("generator", "", "co.generator(u32, .{}, gen, .{})", "x"),
    ("chain", "const v = [_]u32{ 0, 1, 2 };", "seq.items(&v).map(|q| => q + 1)", "x"),
    ("reversed", "const v = [_]u32{ 3, 2, 1 };", "v[0..].reversed()", "x"),
    ("arena_list", "var ar = mem.Arena.init(al); defer ar.deinit(); var v = ar.list(u32); v.push(1); v.push(2); v.push(3);", "v.items()", "x"),
    ("small", "var v: SmallList(u32, 2) = .{}; v.push(al, 1); v.push(al, 2); v.push(al, 3);", "v.items()", "x"),
    ("keys", "var v: SortedMap(u32, u8) = .{}; v.put(al, 2, 0); v.put(al, 1, 0); v.put(al, 3, 0);", "v.keys(al)", "x"),
    ("comptime_list", "", "comptime [_]u32{ 1, 2, 3 }", "x"),
    ("tuple", "const v = .{ 1 as u32, 2 as u32, 3 as u32 };", "v", "x"),
]
table.TYPES = [(k, s, e, h) for k, s, e, h in THINGS]
# T 是先写的几句、A 是走的东西、SEE(…) 是怎么看一项
table.OPS = [
    ("plain", '    T\n    for x in A { io.print($"{SEE}"); }\n', "123"),
    ("indexed", '    T\n    for x, i in A, [0..) { io.print($"{i}{SEE} "); }\n', "01 12 23"),
    ("leave", "    T\n    for x in A {\n        if (SEE == 2) continue;\n        io.print($\"{SEE}\");\n        if (SEE == 3) break;\n    }\n", "13"),
    ("nested", '    T\n    for k in [0 as u32 .. 2) { for x in A { io.print($"{SEE + k}"); if (SEE == 1) break; } }\n', "12"),
    ("sum_in_defer", '    var n: u32 = 0;\n    defer io.print($"{n}");\n    T\n    for x in A { n += SEE; }\n', "6"),
    ("return_from", '    T\n    for x in A { if (SEE == 2) { io.print($"{SEE}"); return; } }\n', "2"),
    ("labeled", '    T\n    outer: for k in [0 as u32 .. 3) { for x in A { if (SEE == 2) continue :outer; io.print($"{SEE + k}"); } }\n', "123"),
    ("lambda_inside", '    T\n    for x in A { const f: Fn(u32) u32 = |k| => k + SEE; io.print($"{f(1)}"); }\n', "234"),
    ("seq", '    T\n    for x in seq.of(A) { io.print($"{SEE}"); }\n', "123"),
    ("seq_map", '    T\n    io.print($"{seq.of(A).map(|x| => SEE).sum()}");\n', "6"),
    ("seq_collect", '    T\n    const all = seq.of(A).skip(1).map(|x| => SEE).collect(al).items;\n    io.print($"{all:?}");\n', "[2, 3]"),
    ("seq_zip", '    T\n    for p in seq.of(A).zip(seq.range(5, 9)) { const x = p.a; io.print($"{SEE}{p.b} "); }\n', "15 26 37"),
    ("side_by_side", '    T\n    const other = [_]u8{ 7, 8, 9 };\n    for x, y in A, other { io.print($"{SEE}{y} "); }\n', "17 28 39"),
    ("unused", "    T\n    var n: u32 = 0;\n    for _ in A { n += 1; }\n    io.print($\"{n}\");\n", "3"),
]
table.OUT = table.ROOT / "basalt-out" / "iters"
# 说得通的不行：迭代器没有长度，不和别的并着走（写 seq.zip）；区间只写在 in 后面（流水线里是 seq.range），闭区间不并着走
NO_LENGTH = {"chars", "split", "lines", "words", "set", "sorted_set", "deque", "bits", "enum_set", "iterator", "iterator_value",
             "has_iter", "generator", "chain", "reversed", "range_closed", "range"}
SEQ = ("seq", "seq_map", "seq_collect", "seq_zip")
table.REFUSED = {"side_by_side": NO_LENGTH - {"range"}, "indexed": {"range_closed"}} | {o: {"literal", "comptime_list", "tuple", "range", "range_closed"} for o in SEQ}
# 存在变量里的迭代器走到哪算哪，第二趟接着走，和别的不一样
table.BY_LANE = {"iterator__nested", "iterator__labeled"}
BY_ADDRESS = {"array", "const_array", "field", "set", "sorted_set", "deque", "bits", "enum_set", "has_iter"}
_program = table.program


def program(todo):
    import re
    text, owner = table.HEAD + "\n", {}
    for name, (k, setup, what, how), (_, body, _) in todo:
        if "seq.of(A)" in body and k in BY_ADDRESS:  # 数组、容器给地址
            body = body.replace("seq.of(A)", "seq.of(&A)")
        first = text.count("\n") + 1
        body = body.replace("    T\n", f"    {setup}\n" if setup else "")
        body = re.sub(r"\bA\b", lambda _: what, body).replace("SEE", f"({how})")
        text += f"fn {name}(al: mem.Allocator) !void {{\n    _ = al;\n{body}}}\n"
        for i in range(first, text.count("\n") + 1):
            owner[i] = name
    text += "\npub fn main() !void {\n    var arena = mem.Arena.init(mem.c_allocator());\n    defer arena.deinit();\n    const al = arena.allocator();\n"
    for name, *_ in todo:
        text += f'    io.print("\\n{name} "); {name}(al) catch |e| io.print($"error.{{e}}");\n'
    return text + '    io.println("");\n}\n', owner


table.program = program

if __name__ == "__main__":
    raise SystemExit(table.main())
