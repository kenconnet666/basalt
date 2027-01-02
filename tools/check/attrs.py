"""每个内建属性 × 每种声明各写一小份代码查一遍：写对地方的不报，写错地方的都要报（S025）。

    python -X utf8 tools/check/attrs.py [编译器]

和下面 HERE 那张表不一样的列出来：多了的是“写了没人理”（悄悄过了），少了的是“该能写的地方写不了”。加了内建属性、改了哪儿能写，
跟着改表；新的属性没进 ATTRS 也会说。2026-12 以前别名上写什么、泛型函数上写什么都没人管，@deprecated 对类型不起作用，就是这样翻出来的。
"""
import itertools
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXE = sys.argv[1] if len(sys.argv) > 1 else str(ROOT / 'build/win-debug/basalt.exe')

# 属性、写的时候带什么实参
ATTRS = {
    'allow': '@allow(.unused)',
    'arena': '@arena',
    'checked': '@checked(ok)',
    'inline': '@inline(.always)',
    'cold': '@cold',
    'hot': '@hot',
    'export': '@export("zz")',
    'section': '@section(".zz")',
    'deprecated': '@deprecated("x")',
    'align': '@align(64)',
    'layout': '@layout(.packed)',
    'unchecked': '@unchecked',
    'releases': '@releases',
    'finishes': '@finishes',
    'runs_later': '@runs_later',
    'keeps': '@keeps',
    'until_next_call': '@until_next_call',
    'discardable': '@discardable',
    'also_called': '@also_called("zz")',
    'instead': '@instead("zz", "use y")',
    'target': '@target("avx2")',
    'float_mode': '@float_mode(.fast)',
    'unroll': '@unroll(4)',
    'vectorize': '@vectorize',
    'derive': '@derive(.eq)',
    'delegate': '@delegate(.{ .go })',
    'flags': '@flags',
    'tag': '@tag(.ci)',
    'kernel': '@kernel(8, 8, 1)',
    'vertex': '@vertex',
    'fragment': '@fragment',
    'group': '@group(0)',
    'binding': '@binding(0)',
    'shared': '@shared',
    'interrupt': '@interrupt(.SysTick)',
    'naked': '@naked',
    'wasm_import': '@wasm_import("a", "b")',
    'like': '@like(S0)',
}

# 声明：%s 处放属性
BEFORE = 'fn ok(x: i32) ?[]const u8 { return if (x > 0) null else "no"; }\nconst S0 = struct { x: i32 = 0 };\n'
SITES = {
    'fn': '%s\npub fn t(x: i32) i32 { return x; }\n',
    'generic fn': '%s\npub fn t(x: $T) T { return x; }\n',
    'extern fn': '%s\nextern fn strlen(s: [*]const u8) usize;\npub fn u() void { _ = strlen("a"); }\n',
    'method': 'pub const M = struct { a: i32 = 0,\n %s\n pub fn t(self: *const M) i32 { return self.a; } };\n',
    'struct': '%s\npub const X = struct { a: i32 = 0 };\n',
    'generic struct': '%s\npub const X(T: type) = struct { a: T };\npub const Y = X(i32);\n',
    'union': '%s\npub const X = union(enum) { a: i32, b };\n',
    'enum': '%s\npub const X = enum { a, b };\n',
    'interface': '%s\npub const X = interface { fn go(self: *const Self) void; };\n',
    'distinct': '%s\npub const X = distinct i32;\n',
    'type alias': '%s\npub const X = S0;\n',
    'fn alias': '%s\npub const X = ok;\n',
    'const': '%s\npub const k: i32 = 5;\n',
    'untyped const': '%s\npub const k = 5;\n',
    'global var': '%s\npub var g: i32 = 5;\n',
    'field': 'pub const X = struct { a: i32 %s = 0 };\n',
    'field before': 'pub const X = struct { %s a: i32 = 0 };\n',
    'enum member': 'pub const X = enum { %s a, b };\n',
    'variant': 'pub const X = union(enum) { %s a: i32, b };\n',
    'param': 'pub fn t(%s x: i32) i32 { return x; }\n',
    'local const': 'pub fn t(x: i32) i32 { %s const y = x + 1; return y; }\n',
    'local var': 'pub fn t(x: i32) i32 { %s var y = x; y += 1; return y; }\n',
    'local type': 'pub fn t() i32 { %s const L = struct { a: i32 = 1 }; return L{}.a; }\n',
    'for': 'pub fn t() i32 { var s: i32 = 0; %s for i in [0..10) { s += i as i32; } return s; }\n',
    'while': 'pub fn t() i32 { var s: i32 = 0; %s while (s < 10) { s += 1; } return s; }\n',
    'if': 'pub fn t(x: i32) i32 { var s: i32 = 0; %s if (x > 0) { s += 1; } return s; }\n',
    'test': '%s\ntest "a" { try #expect(ok(1) == null); }\n',
    'import': '%s\nimport std.io;\npub fn t() void { io.println("a"); }\n',
}

# 哪几个属性能写在哪（不报错）
HERE = [
    ('allow', 'fn, generic fn, extern fn, method, struct, generic struct, union, enum, interface, distinct, type alias, fn alias, const, untyped const, global var, field, field before, enum member, variant, local const, local var, local type, for, while, test, import'),
    ('arena naked', 'generic fn'),
    ('checked', 'param'),
    ('inline unchecked target', 'fn, generic fn, method'),
    ('cold hot releases finishes runs_later until_next_call discardable', 'fn, generic fn, extern fn, method'),
    ('export', 'fn, method, const, global var'),
    ('section', 'fn, generic fn, method, const, global var'),
    ('deprecated', 'fn, generic fn, extern fn, method, struct, generic struct, union, enum, interface, distinct, type alias, fn alias, const, untyped const, global var, field, field before, enum member, variant, local type'),
    ('align', 'struct, generic struct, const, global var, field, field before, local const, local var, local type'),
    ('layout', 'struct, generic struct, local type'),
    ('keeps', 'fn, generic fn, extern fn, method, param'),
    ('also_called', 'fn, generic fn, extern fn, method, struct, generic struct, union, enum, interface, distinct, type alias, fn alias, const, untyped const, global var, field, field before, enum member, variant, local type'),
    ('instead', 'generic fn, struct, generic struct, union, enum, interface, distinct, type alias, fn alias, local type'),
    ('float_mode', 'fn, generic fn, method, for, while'),
    ('unroll vectorize', 'for, while'),
    ('derive', 'struct, generic struct, union, local type'),
    ('delegate kernel vertex fragment group binding shared interrupt like', ''),
    ('flags', 'enum'),
    ('tag', 'test'),
    ('wasm_import', 'extern fn'),
]


def built_in():
    """编译器认的属性（checker.bsl 的 attribute_names）"""
    text = (ROOT / 'selfhost/front/sema/checker.bsl').read_text(encoding='utf-8')
    body = text[text.index('pub const attribute_names'):]
    return set(re.findall(r'"(\w+)"', body[:body.index('};')]))


def main():
    allowed = {a: set(filter(None, where.split(', '))) for names, where in HERE for a in names.split()}
    problems = [f'@{a}: a new attribute, add it to ATTRS and HERE' for a in sorted(built_in() - set(ATTRS))]
    with tempfile.TemporaryDirectory(prefix='basalt-attrs-') as tmp:
        def check(pair):
            attr, site = pair
            folder = Path(tmp) / f'{attr}_{site}'.replace(' ', '_')
            folder.mkdir()
            file = folder / 'm.bsl'
            file.write_text(BEFORE + SITES[site] % ATTRS[attr], encoding='utf-8', newline='\n')
            env = {**os.environ, 'BASALT_DAEMON': '0', 'BASALT_HOME': str(ROOT).replace('\\', '/')}
            r = subprocess.run([EXE, 'check', str(file)], stdin=subprocess.DEVNULL, capture_output=True, env=env, timeout=120)
            text = (r.stdout + r.stderr).decode('utf-8', 'replace')
            if 'error[' not in text and r.returncode not in (0, 1):
                return pair, f'the compiler ended with {r.returncode}'
            return pair, 'error[' not in text

        pairs = list(itertools.product(ATTRS, SITES))
        with ThreadPoolExecutor(8) as pool:
            for (attr, site), quiet in pool.map(check, pairs):
                want = site in allowed.get(attr, ())
                if isinstance(quiet, str):
                    problems.append(f'@{attr} on {site}: {quiet}')
                elif quiet and not want:
                    problems.append(f'@{attr} on {site}: nothing is said, and it does nothing there')
                elif want and not quiet:
                    problems.append(f'@{attr} on {site}: refused, and it should work there')
    for p in problems:
        print(p)
    print(f'attrs: {len(pairs)} places, {len(problems)} problems')
    return 1 if problems else 0


if __name__ == '__main__':
    sys.exit(main())
