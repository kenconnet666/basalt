"""语言服务经不经得起乱打字：拿真实的文件，在随便一个地方插半截代码（std.、switch (、.{ …）、把这一行后面的删掉、少个括号，
每改一次问一次补全、着色、悬停、参数提示，看服务退没退。退了就把那一处和崩溃的栈打出来，换一个新的进程接着试。

    python -X utf8 tools/check/lsp_typing.py selfhost/ide std/core --exe build/win-debug/basalt-b88.exe --n 30 --seed 1

--n 每个文件试几处；--show 崩溃的栈打几行。2026-12-28 加的：一天里碰巧撞上两处（没装进来的包没有编号、单写一个 std.），
都是编辑器里一敲就退、命令行的检查查不出的。
"""
import argparse
import concurrent.futures
import pathlib
import random
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import lsp_coverage as cov

ROOT = pathlib.Path(__file__).resolve().parents[2]
HALF = """std. std.core. std.core.mem. # #fields( #field( #type_name #expect( @ @allow(. @derive( . .. ... .{ .{. .{.a= [ [_] []const []* * & ? ! !? ?. .! ?? ( ) { }
| || |x| |*x |x,  => = == += -> : ; , \" \"\"\" $\" $\"{ $\"{x: ' // /// //* \\\\ 0x 1. 1e 1_ .5 -1 as is in not and or try catch orelse defer errdefer
if if( if(true) else while( while(true) for for. for.x.in for.x.in[0.. switch switch( switch(x){ switch(x){.a=> return break continue comptime comptime{ inline
fn fn( fn.f( pub pub.const const const.x const.x: const.x= var var.x:.*u8= struct struct{ enum enum(u8){ union union(enum){ interface{ error error. error{ type opaque
import import.std import.std. import.std.core.{ import.. test test.\"a\"{ extern extern.fn asm Fn( Fn(u32) *const *anyopaque distinct where noalias Self Self. self self.
undefined null true @like( @tag(. @flags operator== .*. .? .! .[ .( [0..].len .items.items[0]. .get(1). (). (.) {.} [.] <T> a.b.c.d. a?.b?. a[b[c[ f(f(f( comptime.x
impl impl.X{ use.std::x mod.x; package.x using.X; type.X='a'|'b' type.X= #[derive(X)] #[ enum{a(u8)} enum{a{b:u8} add(x:u32):bool{ add(x){ n=1; {it*2} .map{it} .map{x->x}
.a|v|=> .a.|v|=>.v &x.in for.&x.in await.x `${x}` `${ 'ab' ' 0u8 [0;4] [0u8; private public: constructor( class.X{ interface.X{ int.x=1; List<u8>.x= new.X() x.y:z?""".split()


def spots(text, n, rng):
    """在哪、插什么、这一行后面留不留"""
    marks = [m.start() for m in re.finditer(r"\b|(?<=[^\w\s])", text)] or [0]
    for _ in range(n):
        at = rng.choice(marks)
        half = " ".join(rng.choice(HALF).replace(".", " ") if rng.random() < 0.15 else rng.choice(HALF)
                        for _ in range(rng.choice([1, 1, 1, 2])))
        half = re.sub(r"(?<=[a-z])\.(?=[a-z*\"])", " ", half) if half.split(".")[0] in KEYWORDS else half
        kind = rng.choice(["insert", "tail", "tail", "cut"])
        end = at if kind == "insert" else text.find("\n", at) if kind == "tail" else min(len(text), at + rng.randrange(1, 40))
        yield at, half if kind != "cut" else "", len(text) if end < 0 else end


KEYWORDS = {"for", "fn", "pub", "const", "var", "import", "test", "extern", "comptime"}


def one(job):
    path, seed, a = job
    rng = random.Random(f"{seed}{path.name}")
    text = path.read_text(encoding="utf-8")
    log = ROOT / "basalt-out" / "typing" / f"{path.stem}-{abs(hash(path)) % 9999}.log"
    log.parent.mkdir(parents=True, exist_ok=True)
    uri, bad, tried, lsp, version = path.as_uri(), [], 0, None, 1
    for at, half, end in spots(text, a.n, rng):
        now = text[:at] + half + text[end:]
        caret = at + len(half)
        line = now.count("\n", 0, caret)
        pos = {"textDocument": {"uri": uri}, "position": {"line": line, "character": caret - (now.rfind("\n", 0, caret) + 1)}}
        tried += 1
        try:
            if lsp is None:
                out = open(log, "wb")
                lsp = cov.Lsp([str(a.exe), "lsp"], out, {})
                lsp.open(uri, text)
                version = 1
            version += 1
            lsp.send("textDocument/didChange", {"textDocument": {"uri": uri, "version": version},
                                                "contentChanges": [{"text": now}]}, notify=True)
            lsp.batch([("textDocument/completion", pos), ("textDocument/semanticTokens/full", {"textDocument": {"uri": uri}}),
                       ("textDocument/signatureHelp", pos), ("textDocument/hover", pos),
                       ("textDocument/documentSymbol", {"textDocument": {"uri": uri}})])
        except RuntimeError:
            lsp = None
            why = log.read_text(encoding="utf-8", errors="replace").splitlines()
            start = next((i for i, l in enumerate(why) if l.startswith("panic") or "crash" in l.lower()), 0)
            shown = now.split("\n")[line].strip()[:100]
            bad.append(f"{path}:{line + 1}: typing {half!r} there ends the server\n    {shown}\n"
                       + "\n".join("    " + l[:170] for l in why[start:start + a.show]))
    if lsp is not None:
        try:
            lsp.close()
        except RuntimeError:
            pass
    return tried, bad


def main():
    p = argparse.ArgumentParser()
    p.add_argument("where", nargs="+")
    p.add_argument("--root", type=pathlib.Path, default=ROOT)
    p.add_argument("--exe", type=pathlib.Path, required=True)
    p.add_argument("--n", type=int, default=20)
    p.add_argument("--files", type=int, default=40, help="每个路径最多挑几个文件")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--show", type=int, default=12)
    p.add_argument("--jobs", type=int, default=6)
    a = p.parse_args()
    cov.WORKSPACE = a.root.resolve()
    a.exe = a.exe.resolve()
    files = []
    for w in a.where:
        at = (a.root / w).resolve()
        found = [at] if at.is_file() else sorted(f for f in at.rglob("*.bsl") if "basalt-out" not in f.parts)
        random.Random(a.seed).shuffle(found)
        files += found[:a.files]
    tried, bad = 0, []
    with concurrent.futures.ThreadPoolExecutor(a.jobs) as pool:
        for n, b in pool.map(one, [(f, a.seed, a) for f in files]):
            tried += n
            for x in b:
                print(x, flush=True)
            bad += b
    print(f"{len(files)} files, {tried} edits, the server went down {len(bad)} times")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
