"""“声明写在前还是后”整张表：结构体里用到的类型写在用它的前面、后面，又从别的文件先用到，该是一模一样的——
泛型的类型实参先只建对象、轮到了才解析，中间要是有人问它多大、有什么字段，就看先后了。
装它的写法（List(T)、[2]T、类型函数、回调……）× T 是什么（结构体、枚举、联合、别名……）× 写在前 / 后，比大小、对齐和字段。

    python -X utf8 tools/check/order_same.py build/win-debug/basalt.exe [--only=片段] [--jobs=4]

2027-01-01 加的，起因：SortedMap(u32, Cell)，Cell 是写在后面的联合，编译器停在空指针上。
"""
import argparse, concurrent.futures, os, pathlib, shutil, subprocess, sys

HEAD = """import std.core.mem;
import std.core.co;
import std.thread.{sync, lockfree};
import std.core.collections.{
    ArenaList, ArrayHashMap, Deque, EnumArray, HashMap, List, PriorityQueue, RawList, Set, SlotMap, SmallList, SoA,
    SortedMap
};

const Side = enum { left, right };
const Pair(A: type, B: type) = struct { a: A, b: B };
fn Made(A: type) type { return struct { a: A, n: u32 }; }
fn Raw(A: type) type { return struct { bytes: [#size_of(A)]u8, n: u32 }; }
fn Maybe(A: type) type { return struct { a: ?A, kids: [2]*const A }; }
fn Deep(A: type) type { return struct { a: Pair(u8, Made(A)), b: [3]?A }; }
fn Names(A: type) type { return struct { names: [#type_name(A).len]u8 }; }
"""
# 装 T 的字段
HOLDERS = [
    ("plain", "T"), ("array", "[2]T"), ("arrays", "[2][3]?T"), ("optional", "?T"), ("slice", "[]const T"), ("pointer", "?*const T"),
    ("tuple", ".{ u8, T }"), ("union", "union(enum) { none, one: T, two: [2]T }"), ("inner", "struct { x: u8, y: T }"),
    ("callback", "?*fn (x: T) ?T"), ("closure", "?Fn(T) void"),
    ("pair", "Pair(u8, T)"), ("pairs", "Pair(T, [2]T)"), ("made", "Made(T)"), ("raw", "Raw(T)"), ("maybe", "Maybe(T)"),
    ("deep", "Deep(T)"), ("names", "Names(T)"), ("made_list", "Made(List(T))"), ("made_array", "Made([4]T)"),
    ("list", "List(T)"), ("raw_list", "RawList(T)"), ("list_of_arrays", "List([2]T)"), ("list_of_lists", "List(RawList(T))"),
    ("arena_list", "ArenaList(T)"), ("deque", "Deque(T)"), ("small_list", "SmallList(T, 4)"), ("slot_map", "SlotMap(T)"),
    ("map", "HashMap(u32, T)"), ("array_map", "ArrayHashMap(u32, T)"), ("sorted", "SortedMap(u32, T)"),
    ("sorted_arrays", "SortedMap(u32, [2]T)"), ("map_of_sorted", "HashMap(u32, SortedMap(u32, T))"),
    ("enum_array", "EnumArray(Side, T)"), ("pool", "mem.Pool(T)"), ("shared", "mem.Shared(T)"),
]
# T 是什么：{R} 是另一个也写在那一边的类型
KINDS = [
    ("struct", "pub const T = struct { x: u8 = 0, y: u64 = 0 };"),
    ("empty", "pub const T = struct {};"),
    ("enum", "pub const T = enum { a, b };"),
    ("enum_wide", "pub const T = enum(u32) { a = 7, b = 1 << 20 };"),
    ("union", "pub const T = union(enum) { dead, live: []const u8 };"),
    ("union_tag", "pub const T = union(R) { a: u8, b: [3]u16 };\npub const R = enum { a, b };"),
    ("choice", "pub const T = u8 | R;\npub const R = struct { n: u64 };"),
    ("packed", "pub const T = packed struct(u16) { a: u3, b: u13 };"),
    ("wide", "@align(64) pub const T = struct { n: u32 = 0 };"),
    ("nested", "pub const T = struct { r: R, rs: [2]R, n: u8 };\npub const R = union(enum) { none, one: u32 };"),
    ("alias", "pub const T = R;\npub const R = struct { a: u8, b: u32 };"),
    ("alias_generic", "pub const T = Pair(u8, R);\npub const R = struct { a: u8, b: u64 };"),
    ("alias_made", "pub const T = Made(R);\npub const R = enum { one, two };"),
    ("alias_array", "pub const T = [3]R;\npub const R = struct { a: u8, b: u16 };"),
    ("alias_tuple", "pub const T = .{ u8, R };\npub const R = struct { a: u32 };"),
    ("inside", "pub const T = Out.In;\npub const Out = struct { pub const In = struct { a: u32, b: u8 }; x: In };"),
    ("itself", "pub const T = struct { kids: []T, up: ?*const T, n: u8 };"),
    ("itself_list", "pub const T = struct { kids: List(T), by: HashMap(u32, *T), n: u8 };"),
    ("back", "pub const T = struct { home: ?*const Holder, homes: List(*Holder), n: u8 };"),
    ("back_list", "pub const T = struct { homes: RawList(Holder), n: u32 };"),
]


def module(holder, kind, after):
    use = f"pub const Holder = struct {{ it: {holder} }};"
    return HEAD + "\n" + ("\n".join([use, kind]) if after else "\n".join([kind, use])) + "\n"


def build(exe, folder, cases):
    """几样一起编、跑：名字 → 量出来的一行；编不过给 (报错, None)"""
    shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir(parents=True)
    lines, body = ["import std.io;"], []
    for i, (name, holder, kind, after) in enumerate(cases):
        (folder / f"m{i}.bsl").write_text(module(holder, kind, after), encoding="utf-8", newline="\n")
        # 先用到 Holder 的、先用到 T 的：main 里 import 的先后
        lines.append(f"import .m{i}.{{Holder as H{i}, T as T{i}}};")
        body.append(f'    io.println($"{name} {{#size_of(H{i})}} {{#align_of(H{i})}} {{#size_of(T{i})}} {{#align_of(T{i})}}");')
    (folder / "main.bsl").write_text("\n".join(lines) + "\n\npub fn main() void {\n" + "\n".join(body) + "\n}\n", encoding="utf-8", newline="\n")
    (folder / "package.jsonc").write_text('{ "name": "order" }\n', encoding="utf-8")
    p = subprocess.run([exe, "run", "main.bsl"], cwd=folder, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=300)
    out = {}
    for l in p.stdout.splitlines():
        parts = l.split(" ", 1)
        if len(parts) == 2: out[parts[0]] = parts[1]
    return (None, out) if p.returncode == 0 and len(out) == len(cases) else (p.stdout + p.stderr, None)


def why(text):
    for l in text.splitlines():
        if "error[" in l or l.startswith(("panic", "crash", "error:")): return l.split(": ", 1)[-1][:170] if "error[" in l else l[:170]
    return text.strip()[:170]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("exe")
    ap.add_argument("--only", default="")
    ap.add_argument("--jobs", type=int, default=4)
    args = ap.parse_args()
    here = pathlib.Path("basalt-out/order_same").resolve()
    shutil.rmtree(here, ignore_errors=True)
    exe = str(pathlib.Path(args.exe).resolve())

    def one(job):
        holder_name, holder = job
        cases = [(f"{holder_name}/{k}/{'after' if late else 'before'}", holder, kind, late)
                 for k, kind in KINDS for late in (False, True) if args.only in f"{holder_name}/{k}/"]
        if not cases: return []
        text, got = build(exe, here / holder_name, cases)
        if got is None: # 有一样不行：一样样来
            got = {}
            for c in cases:
                text, x = build(exe, here / c[0].replace("/", "-"), [c])
                got.update(x if x is not None else {c[0]: "✗ " + why(text)})
        bad = []
        for k, _ in KINDS:
            a, b = got.get(f"{holder_name}/{k}/before"), got.get(f"{holder_name}/{k}/after")
            if a is None: continue
            if a != b or a.startswith("✗ panic") or a.startswith("✗ crash"): bad.append((f"{holder_name}/{k}", a, b))
        return [(len(cases), bad, [(n, t) for n, t in got.items() if t.startswith("✗")])]

    total, wrong, refused = 0, 0, {}
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        for rs in pool.map(one, HOLDERS):
            for n, bad, no in rs:
                total += n
                for name, a, b in bad:
                    wrong += 1
                    print(f"{name}\n    before: {a}\n    after:  {b}", flush=True)
                for name, t in no: refused.setdefault(t, []).append(name)
    for t, names in sorted(refused.items(), key=lambda x: -len(x[1])): print(f"refused ({len(names)}): {t}\n    {', '.join(names[:6])}")
    print(f"{total} checked, {wrong} depend on the order")
    return 1 if wrong else 0


sys.exit(main())
