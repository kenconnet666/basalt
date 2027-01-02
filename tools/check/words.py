"""别的语言的关键字、常见的词在 basalt 里当名字（变量、参数、字段、捕获；函数、方法、枚举成员），放在各个位置上都该编得过：
认别的语言写法的那些提示（selfhost/syntax/foreign*.bsl、phrasebook.bsl）不该点到它们。剩下报的只该是我们自己的关键字。

    python tools/check/words.py <basalt>

2027-01-02 头一回扫：loop、class、do、unsafe、let、auto、then 当变量名时被误报。改了认别的语言写法的代码就跑一遍。"""
import concurrent.futures as cf
import re
import subprocess
import sys
import tempfile

exe = sys.argv[1]
words = """loop match let val auto final mut local dim new yield throw raise def func function lambda class trait impl object
select case when until unless end begin then do elif elsif foreach repeat goto go chan map range package namespace using include
template typename virtual override abstract static extends implements super this base self_ me my init constructor destructor delete free
try_ finally except ensure rescue with as_ is_ typeof instanceof sizeof alignof decltype typedef long short signed unsigned float double char byte bool_ string int uint
number any_ object_ nil none null_ undefined_ true_ false_ not_ and_ or_ xor async await defer_ errdefer_ guard where_ associated
data enum_ union_ record sealed open internal public private protected readonly const_ volatile register_ inline_ extern_ export_ import_
module crate mod use_ pub_ move ref box dyn macro union type_ typealias alias fun infix operator prefix postfix subscript get set
interface_ protocol extension partial event delegate_ add remove value global nonlocal assert pass print println echo puts console
default fallthrough break_ continue_ return_ switch_ signal slot emit property unwrap expect some ok err result option vec list dict tuple
hash array slice len size count index next prev first last left right top bottom sum min max abs round floor ceil sort reverse
name kind state status error_ message text line word key item node path file buffer input output start stop from to by in_ of on off
comptime_ noreturn_ opaque struct_ packed usize_ isize_ unreachable_ suspend resume nosuspend threadlocal_ usingnamespace asm_ linksection align callconv
lock sync parallel task thread process run exec eval test_ bench fuzz_ check make build release debug mode level version id uuid ptr addr
stream reader writer scan format parse encode decode hex bit bits mask shift flag flags options config args params env host port url""".split()
words = [w for w in dict.fromkeys(words) if not w.endswith("_")]
T = """const S = struct {{ {w}: u32 = 3 }};
fn f({w}: []const u32, n: u32 = 0) u32 {{
    return {w}[0] + n;
}}
fn g({w}: u32) u32 {{
    const y = {w} * 2;
    if ({w} > 3) return {w};
    return if ({w} == y) {w} else {w} + 1;
}}
pub fn main() void {{
    const {w} = [_]u32{{ 1, 2 }};
    var n: u32 = 0;
    for x in {w} {{ n += x; }}
    for x, i in {w}, [0 as u32 ..) {{ n += x + i; }}
    for i, x in [0 as u32 ..), {w} {{ n += x + i; }}
    if ({w}.len > 1) {{ n += 1; }}
    while (n < {w}.len) {{ n += 1; }}
    const y = {w};
    n += {w}[0] + y[1];
    switch ({w}.len) {{ 1 => n += 1, else => {{}} }}
    n += f({w}[0..]) + f(&{w}, {w}[1]) + g(n);
    const s = S{{ .{w} = 3 }};
    n += s.{w};
    {{{{ }}}}
    second(.{{ .{w} = n }});
    third(.{{}});
}}
fn second({w}: S) void {{
    var a = {w};
    a.{w} += 1;
    _ = .{{ {w}, a }};
}}
fn third(s: S) void {{
    const h: Fn(u32) u32 = |{w}| => {w} + 1;
    _ = h(s.{w});
    if (maybe(s)) |{w}| {{ _ = g({w}); }}
    var xs: [2]u32 = .{{ 1, 2 }};
    for *{w} in &xs {{ {w}.* += 1; }}
    for {w} in xs {{ _ = {w}; }}
    defer third(s);
}}
fn maybe({w}: S) ?u32 {{ return if ({w}.{w} > 3) {w}.{w} else null; }}
""".replace("    {{{{ }}}}\n", "")
T2 = """const K = enum {{ {w}, other }};
const U = union(enum) {{ {w}: u32, none_of_them }};
const Box = struct {{
    n: u32 = 0,
    fn {w}(self: *Box, add_to_it: u32) u32 {{ self.n += add_to_it; return self.n; }}
}};
fn {w}(n: u32) u32 {{ return n + 1; }}
fn two({w}_a: u32, b: u32) u32 {{ return {w}_a + b; }}
pub fn main() void {{
    var b = Box{{}};
    _ = b.{w}(2);
    _ = {w}(3) + {w}(b.{w}(1));
    if ({w}(1) > 2 and {w}(2) != 3) {{ _ = {w}(4); }}
    while ({w}(b.n) < 2) {{ _ = b.{w}(1); }}
    for x in [_]u32{{ {w}(1), 2 }} {{ _ = two(x, {w}(x)); }}
    const k: K = .{w};
    switch (k) {{ .{w} => _ = {w}(1), .other => {{}} }}
    const u = U{{ .{w} = 4 }};
    if (u is .{w} v) {{ _ = {w}(v); }}
    if (k == .{w}) {{ _ = b.{w}({w}(5)); }}
    const f = {w};
    _ = f(1);
    defer _ = {w}(9);
}}
"""
keep = tempfile.TemporaryDirectory(prefix="words")
d = keep.name
def one(job):
    w, text = job
    p = f"{d}/{w}{'' if text is T else '_2'}.bsl"
    open(p, "w", encoding="utf-8", newline="\n").write(text.format(w=w))
    r = subprocess.run([exe, "check", p], capture_output=True, text=True, encoding="utf-8", errors="replace", stdin=subprocess.DEVNULL)
    return w, text, [l for l in (r.stdout + r.stderr).splitlines() if re.search(r"(error|warning)\[", l)]
own = {"volatile", "union", "opaque"}  # 我们自己的关键字：当名字要写反引号
with cf.ThreadPoolExecutor(12) as ex:
    bad = [x for x in ex.map(one, [(w, t) for w in words if w not in own for t in (T, T2)]) if x[2]]
print(f"{len(words) - len(own)} words as names in two programs, {len(bad)} with complaints")
for w, text, e in bad:
    print(f"== {w}")
    for l in e[:6]:
        m = re.match(r".*?:(\d+):\d+: (.*)", l)
        line = text.splitlines()[int(m.group(1)) - 1].format(w=w).strip()
        print("   ", line[:60].ljust(62), m.group(2)[:120])
sys.exit(1 if bad else 0)
