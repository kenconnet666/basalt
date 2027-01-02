"""局部的东西的地址 × 带出函数的路：每一格都是写错了的，该报 S031 / S130（safety.md 第 2 节）。看漏了哪些。

    python -X utf8 tools/check/escape_table.py build/win-debug/basalt.exe [片段…] [-v]

GETS：怎么拿到指着局部的地址（&x、切一段、经捕获、从局部的结构体里再取出来、经函数给回来的）；WAYS：怎么带出去
（返回、装进结构体返回、存给调用方、存进全局、放进容器）。一格一个文件并着跑（放一个文件里报错会合并、截断）。
KNOWN 是看不出来、说好不跟的；别的漏了退出码是 1。头一回（2027-01-01）三十种拿法漏了二十种。
"""
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

INT, INTS, TEXT = '*const i32', '[]const i32', '[]const u8'
# 拿法: (类型, 先写什么, 式子[, 出去的那句外面包着什么])
GETS = {
    '&x': (INT, 'var x: i32 = k;', '&x'),
    '&s.f': (INT, 'var s = S{ .f = k };', '&s.f'),
    '&s.in.f': (INT, 'var s = Out{ .in = .{ .f = k } };', '&s.in.f'),
    '&arr[i]': (INT, 'var arr = [3]i32{ k, 2, 3 };', '&arr[1]'),
    'param': (INT, '', '&v'),
    'const p': (INT, 'var x: i32 = k; const p = &x;', 'p'),
    'var p later': (INT, 'var x: i32 = k; var p: *const i32 = g_ptr; p = &x;', 'p'),
    'if': (INT, 'var x: i32 = k;', '(if (k > 0) &x else g_ptr)'),
    'switch': (INT, 'var x: i32 = k;', '(switch (k) { 0 => g_ptr, else => &x })'),
    '??': (INT, 'var x: i32 = k; const o: ?*const i32 = null;', '(o ?? &x)'),
    'opt p.!': (INT, 'var x: i32 = k; const o: ?*const i32 = &x;', 'o.!'),
    'field of local': (INT, 'var x: i32 = k; const h = Holder{ .p = &x };', 'h.p'),
    'field set later': (INT, 'var x: i32 = k; var h = Holder{ .p = g_ptr }; h.p = &x;', 'h.p'),
    'tuple': (INT, 'var x: i32 = k; const t = .{ &x, 1 as i32 };', 't.0'),
    'array of ptr': (INT, 'var x: i32 = k; const ps = [_]*const i32{ &x };', 'ps[0]'),
    'cast': (INT, 'var x: u32 = 1;', '(&x as *const i32)'),
    'from slice': (INT, 'var arr = [3]i32{ k, 2, 3 }; const xs = arr[0..];', '&xs[1]'),
    '.ptr': (INT, 'var arr = [3]i32{ k, 2, 3 };', '(arr[0..].ptr as *const i32)'),
    'bitcast': (INT, 'var x: i32 = k;', '#ptr_from_int(*const i32, #int_from_ptr(&x))'),
    'first_ptr': (INT, 'var arr = [3]i32{ k, 2, 3 };', 'ptr_of(&arr)'),
    'own method': (INT, 'var s = S{ .f = k };', 's.at()'),
    'for *': (INT, 'var arr = [3]i32{ k, 2, 3 };', 'w', 'for *w in arr { {} }'),
    'for * slice': (INT, 'var arr = [3]i32{ k, 2, 3 };', 'w', 'for *w in arr[0..] { {} }'),
    'for * field': (INT, 'var s = Arr{ .xs = .{ 1, 2 } };', 'w', 'for *w in s.xs { {} }'),
    'for * inner': (INT, 'var ss = [2]S{ .{ .f = 1 }, .{ .f = 2 } };', '&w.f', 'for *w in ss { {} }'),
    'if |*p|': (INT, 'var o: ?i32 = k;', 'w', 'if (o) |*w| { {} }'),
    'while |*p|': (INT, 'var o: ?i32 = k;', 'w', 'while (o) |*w| { {} }'),
    'switch |*p|': (INT, 'var u = U{ .a = k };', 'w', 'switch (u) { .a => |*w| { {} }, .b => {} }'),
    'by value capture': (INT, 'const o: ?i32 = k;', '&w', 'if (o) |w| { {} }'),
    'arr[..]': (INTS, 'var arr = [3]i32{ k, 2, 3 };', 'arr[0..]'),
    '&arr': (INTS, 'var arr = [3]i32{ k, 2, 3 };', '&arr'),
    'slice twice': (INTS, 'var arr = [3]i32{ k, 2, 3 };', 'arr[0..][1..]'),
    's.xs[..]': (INTS, 'var s = Arr{ .xs = .{ 1, 2 } };', 's.xs[0..]'),
    'const xs': (INTS, 'var arr = [3]i32{ k, 2, 3 }; const xs = arr[1..];', 'xs'),
    'capture slice': (INTS, 'var o: ?[2]i32 = .{ k, 1 };', 'w[0..]', 'if (o) |*w| { {} }'),
    'buf[..n]': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', 'buf[0..4]'),
    'buf_print': (TEXT, 'var buf: [32]u8 = undefined;', '(fmt.buf_print(&buf, $"{k}") catch "")'),
    'trim': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', 'buf[0..4].trim()'),
    'clip': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', 'text.clip(&buf, 3)'),
    'strip_prefix': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', '(buf[0..4].strip_prefix("a") ?? "")'),
    'split it': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', 'w', 'for w in buf[0..].split(",") { {} }'),
    'own fn': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', 'tail(&buf)'),
    'hex': (TEXT, 'var buf: [32]u8 = undefined; buf.fill(0);', 'hex.encode(&buf, "ab")'),
    'writer.buf': (
        TEXT, 'var buf: [32]u8 = undefined; buf.fill(0); const w0 = FixedWriter{ .buf = &buf };',
        'w0.buf'),
    'struct text': (
        TEXT, 'var buf: [32]u8 = undefined; buf.fill(0); const n = Named{ .name = buf[0..3] };',
        'n.name'),
    'copied struct': (
        TEXT, 'var buf: [32]u8 = undefined; buf.fill(0); const n = Named{ .name = buf[0..3] }; const m = n;',
        'm.name'),
    'item_text': (TEXT, 'var i: Id = .{}; i.fill();', 'i.text()'),
}
# 出路: (返回类型, 语句[, 后面补什么[, 前面声明什么]])；{T} 是地址的类型，{e} 是那个式子
WAYS = {
    'return': ('{T}', 'return {e};', 'unreachable;'),
    'return !T': ('!{T}', 'return {e};', 'return error.no;'),
    'return ?T': ('?{T}', 'return {e};', 'return null;'),
    'return struct': ('Box({T})', 'return .{ .p = {e} };', 'unreachable;'),
    'via const': ('{T}', 'const q = {e}; return q;', 'unreachable;'),
    'via struct': ('Box({T})', 'const q = Box({T}){ .p = {e} }; return q;', 'unreachable;'),
    'out.*': ('void', 'out.p = {e}; return;', ''),
    'global': ('void', '{G} = {e}; return;', ''),
    'push': ('void', 'list.push({e}); return;', ''),
    'push struct': ('void', 'boxes.push(.{ .p = {e} }); return;', ''),
    'outer var': ('{T}', 'res = {e};', 'return res;', 'var res: {T} = {D};'),
}
KNOWN = {
    'bitcast': '变成整数又变回来',
    'split it': '经迭代器（装进结构体再给的）',
}
# 经函数给回来的放进容器还没接上
KNOWN_WAYS = {'push', 'push struct'}
LENT = {'first_ptr', 'own method', 'trim', 'clip', 'strip_prefix', 'own fn', 'hex', 'item_text'}
HEAD = """import std.core.collections.{List};
import std.core.fmt;
import std.core.hex;
import std.core.io.{FixedWriter};
import std.core.mem;
import std.core.text;
const S = struct { f: i32, pub fn at(self: *S) *i32 { return &self.f; } };
const Out = struct { in: S };
const Arr = struct { xs: [2]i32 };
const Holder = struct { p: *const i32 };
const Named = struct { name: []const u8 };
const Id = struct { b: [8]u8 = undefined, pub fn fill(self: *Id) void { self.b.fill('a'); } pub fn text(self: *const Id) []const u8 { return self.b[0..]; } };
const U = union(enum) { a: i32, b };
const Box(T: type) = struct { p: T };
var g_x: i32 = 0;
var g_arr = [2]i32{ 1, 2 };
var g_ptr: *const i32 = &g_x;
var g_slice: []const i32 = &g_arr;
var g_text: []const u8 = "";
fn ptr_of(xs: []const i32) *const i32 { return &xs[0]; }
fn tail(s: []const u8) []const u8 { return s[1..]; }
"""
SPARE = {INT: 'g_ptr', INTS: 'g_slice', TEXT: '""'}
GLOBAL = {INT: 'g_ptr', INTS: 'g_slice', TEXT: 'g_text'}


def cell(get, way):
    ty, first, e = get[:3]
    wrap = get[3] if len(get) > 3 else '{}'

    def fill(t):
        return t.replace('{T}', ty).replace('{e}', e).replace('{D}', SPARE[ty]).replace('{G}', GLOBAL[ty])
    body = f'{first} {wrap.replace("{}", fill(way[1]), 1)}'
    before = fill(way[3]) + ' ' if len(way) > 3 else ''
    if before:  # 存给外层的变量：里面那层是一个 if
        body = f'if (k != 99) {{ {body} }}'
    return (f'fn bad(k: i32, v: i32, out: *Box({ty}), list: *List({ty}), boxes: *List(Box({ty}))) {fill(way[0])} {{\n'
            f'    _ = .{{ k, v, out, list, boxes }};\n    {before}{body} {fill(way[2])}\n}}\n'
            'pub fn main() void { _ = bad; }\n')


def main():
    exe = os.path.abspath(sys.argv[1])
    only = [a for a in sys.argv[2:] if not a.startswith('-')]
    cells = [(g, w) for g in GETS for w in WAYS if not only or any(x in f'{g}×{w}' for x in only)]
    with tempfile.TemporaryDirectory(prefix='basalt-escape-') as folder, \
            ThreadPoolExecutor(os.cpu_count() * 2 // 3) as pool:
        def one(p):
            i, (g, w) = p
            file = os.path.join(folder, f'c{i}.bsl')
            with open(file, 'w', encoding='utf-8', newline='\n') as out:
                out.write(HEAD + cell(GETS[g], WAYS[w]))
            r = subprocess.run([exe, 'check', file], capture_output=True, text=True, encoding='utf-8',
                               env={**os.environ, 'BASALT_DAEMON': '0'}, stdin=subprocess.DEVNULL)
            return re.findall(r'\.bsl:\d+:\d+: (?:error|warning)\[(\w+)\]: (.*)', r.stdout + r.stderr)
        got = list(pool.map(one, enumerate(cells)))
    missed, broken = {}, []
    for (g, w), said in zip(cells, got):
        if '-v' in sys.argv:
            print(f'{g} × {w}: {said[0] if said else "nothing"}')
        if any(c in ('S031', 'S130') for c, _ in said):
            continue
        wrong = [f'{c} {t}' for c, t in said if c not in ('S102', 'S103', 'S104', 'S106', 'S126')]
        if wrong:
            broken.append(f'{g} × {w}: {wrong[0][:150]}')
        elif g not in KNOWN and not (g in LENT and w in KNOWN_WAYS):
            missed.setdefault(g, []).append(w)
    for g, ways in missed.items():
        print(f'missed {g}: {"everything" if len(ways) == len(WAYS) else ", ".join(ways)}')
    for b in broken:
        print('does not compile for another reason,', b)
    print(f'{len(cells)} cells, {sum(len(v) for v in missed.values())} missed')
    sys.exit(1 if missed or broken else 0)


if __name__ == '__main__':
    main()
