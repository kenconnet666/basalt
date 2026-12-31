"""std.html 对着 html5lib 的用例集量：分词的（tokenizer/*.test）、造树的（tree-construction/*.dat）；
选择器对着 cascadia 带着的 W3C 的那份（和它自己的）。

    git clone https://github.com/html5lib/html5lib-tests C:/code/refs/html5lib-tests
    python -X utf8 tools/check/html_suite.py --exe build/win-debug/basalt.exe [--suite 文件夹] [--only 名字片段] [--show 10]

    git clone https://github.com/andybalholm/cascadia C:/code/refs/cascadia

Go 的 x/net/html 里带着一份（html/testdata/html5lib-tests），两份都能用。用例集不进仓库。
说好不一样的写在 EXPECTED 里，每条带一句为什么。2026-12-31 写 std.html 时加的。
"""
import argparse
import json
import os
import pathlib
import re
import subprocess
import sys

PROGRAM = r'''
import std.core.collections.{List};
import std.core.json;
import std.core.mem;
import std.heap;
import std.html;
import std.io;
import std.io.process;

const Case = struct { input: []const u8, inside: []const u8 = "", scripting: bool = false, tokens: bool = false, raw: []const u8 = "", cdata: bool = false,
    select: ?[]const u8 = null, ids: bool = false };

pub fn main() !void {
    const args = (try process.args(heap.gpa())).list;
    const list = try io.read_file(io.blocking(), heap.gpa(), args[1]);
    var buf: [65536]u8 = undefined;
    var out = io.BufferedWriter.init(io.stdout(), &buf);
    for line in list.lines() {
        var arena = mem.Arena.init(heap.gpa());
        defer arena.deinit();
        const a = arena.allocator();
        const c = try json.parse(Case, a, line);
        var said = List(u8).init(a);
        if (c.select) |css| {
            const doc = html.parse(a, if (c.ids) try io.read_file(io.blocking(), a, c.input) else c.input);
            if (html.Selector.parse(css)) |sel| {
                var all = sel.all(doc);
                while (all.next()) |n| {
                    said.append_slice(if (c.ids) n.attr("id") ?? "" else n.outer_html(a));
                    said.push('\n');
                }
            } else |_| said.print($"wrong: {html.problem(css).!.what}\n");
        } else if (c.tokens) {
            var t = html.Tokenizer{ .a, .s = c.input, .raw_tag = c.raw, .cdata = c.cdata };
            while (t.next()) |k| {
                said.print($"{k.kind}\t{k.name}\t{try json.to_text(a, k.data)}\t{k.closed}");
                for x in k.attrs { said.print($"\t{try json.to_text(a, x.name)}={try json.to_text(a, x.value)}"); }
                said.push('\n');
            }
        } else {
            const doc = if (c.inside.len != 0) html.fragment(a, c.input, c.inside, .{ .scripting = c.scripting })
                else html.parse(a, c.input, .{ .scripting = c.scripting });
            dump(&said, doc, 0);
        }
        try out.writer().write(try json.to_text(a, said.items));
        try out.writer().write("\n");
    }
    try out.flush();
}

fn dump(out: *List(u8), n: *const html.Node, depth: usize) void {
    var x = n.first;
    while (x) |k| : (x = k.next) {
        pad(out, depth);
        const space = switch (k.space) { .html => "", .svg => "svg ", .math => "math " };
        switch (k.kind) {
            .element => {
                out.print($"<{space}{k.name}>\n");
                k.attrs.sort_by_key(|x| => x.name); // 用例里按名字排着
                for at in k.attrs {
                    pad(out, depth + 1);
                    if (at.space.len != 0) out.print($"{at.space} ");
                    out.print($"{at.name}=\"{at.value}\"\n");
                }
                const inner = k.tag == .template;
                if (inner) { pad(out, depth + 1); out.append_slice("content\n"); }
                dump(out, k, depth + (if (inner) 2 else 1));
            },
            .text => out.print($"\"{k.data}\"\n"),
            .comment => out.print($"<!-- {k.data} -->\n"),
            .doctype => {
                out.print($"<!DOCTYPE {k.name}");
                if (k.attrs.len != 0) out.print($" \"{k.attr("public") ?? ""}\" \"{k.attr("system") ?? ""}\"");
                out.append_slice(">\n");
            },
            .document => {},
        }
    }
}

fn pad(out: *List(u8), depth: usize) void {
    out.append_slice("| ");
    out.push_n(' ', depth * 2);
}
'''

STATES = {"Data state": "", "PLAINTEXT state": "plaintext", "RCDATA state": "rcdata", "RAWTEXT state": None,
          "Script data state": None, "CDATA section state": "cdata"}

# 用例（文件:行 或者 文件:说明）→ 为什么不一样
EXPECTED = {
    "escapeFlag.test:Commented entities in RCDATA [RCDATA state]": "<xmp> 里的实体从来不解（用例借它的名字测别的状态）",
    "select: :empty pseudo-class selector, matching empty p elements": "只有空白的不算空：浏览器都这样，Selectors 4 想改、没人改",
    "select: :empty pseudo-class selector, matching all empty elements": "同上",
}


def unescape(x):
    if isinstance(x, str):
        return re.sub(r"\\u([0-9a-fA-F]{4})", lambda m: chr(int(m.group(1), 16)), x)
    if isinstance(x, list):
        return [unescape(y) for y in x]
    if isinstance(x, dict):
        return {unescape(k): unescape(v) for k, v in x.items()}
    return x


def encodable(s: str) -> bool:
    try:
        s.encode("utf-8")
        return True
    except UnicodeEncodeError:
        return False


def token_cases(folder: pathlib.Path):
    for f in sorted(folder.glob("*.test")):
        for t in json.loads(f.read_text(encoding="utf-8")).get("tests", []):
            text, want = t["input"], t["output"]
            if t.get("doubleEscaped"):
                text, want = unescape(text), unescape(want)
            if not encodable(text):  # 落单的代理项：UTF-8 里写不出来
                continue
            for state in t.get("initialStates", ["Data state"]):
                raw = STATES[state]
                last = t.get("lastStartTag", "")
                if raw is None or (raw == "rcdata" and last):
                    raw = last or "plaintext"
                case = {"input": text, "tokens": True, "raw": raw}
                if raw == "cdata":
                    case |= {"input": "<![CDATA[" + text, "raw": "", "cdata": True}
                yield f"{f.name}:{t['description']} [{state}]", case, simple(want)


def simple(want):  # 连着的字并起来
    out = []
    for w in want:
        if w == "ParseError":
            continue
        if w[0] == "Character" and out and out[-1][0] == "Character":
            out[-1] = ["Character", out[-1][1] + w[1]]
        elif w[0] == "StartTag":
            out.append([w[0], w[1], w[2], len(w) > 3])
        elif w[0] == "DOCTYPE":
            out.append([w[0], w[1] or "", w[2], w[3], w[4]])
        else:
            out.append(list(w))
    return out


def as_tokens(said: str):
    out = []
    for line in said.split("\n")[:-1]:
        kind, name, data, closed, *attrs = line.split("\t")
        data, closed = json.loads(data), closed == "true"
        pairs = {}
        for x in attrs:
            k, end = json.JSONDecoder().raw_decode(x)
            pairs[k] = json.loads(x[end + 1:])
        if kind == "start":
            out.append(["StartTag", name, pairs, closed])
        elif kind == "end":
            out.append(["EndTag", name])
        elif kind == "comment":
            out.append(["Comment", data])
        elif kind == "doctype":
            out.append(["DOCTYPE", name, pairs.get("public"), pairs.get("system"), not closed])
        elif out and out[-1][0] == "Character":
            out[-1][1] += data
        elif data:
            out.append(["Character", data])
    return out


def tree_cases(folder: pathlib.Path):  # scripted/ 里的要真的跑 JavaScript，不看
    for f in sorted(folder.glob("*.dat")):
        text = f.read_text(encoding="utf-8", newline="")
        line = 1
        for block in re.split(r"(?:^|\n\n)(?=#data\n)", text):
            if not block.startswith("#data\n"):
                line += block.count("\n") + 2
                continue
            parts = re.split(r"(?:^|\n)#(data|errors|new-errors|document-fragment|script-off|script-on|document)(?=\n)", block)
            at = dict(zip(parts[1::2], (p[1:] for p in parts[2::2])))
            if "<selectedcontent>" in at["data"]:  # 浏览器把选中的 <option> 抄一份进去：是跑起来的行为，不归解析管
                line += block.count("\n") + 2
                continue
            want = at["document"].rstrip("\n") + "\n"
            for script in ([False] if "script-off" in at else [True] if "script-on" in at else [False, True]):
                case = {"input": at["data"], "inside": at.get("document-fragment", ""), "scripting": script}
                yield f"{f.name}:{line}{' (scripts on)' if script else ''}", case, want
            line += block.count("\n") + 2


# cascadia 自己加的写法（[a!=b]、正则、:containsOwn、:haschild）、不分大小写的 :contains，伪元素，“没有命名空间的”，
# 和人在干什么有关的（:hover、:visited、:target）：说好不做；<select disabled> 里的 <option> 照标准不算 :disabled
NOT_OURS = re.compile(r"""!=|#=|containsOwn|haschild|:matches|:after|-namespace |contains\("(a zone|école|end)|:before|:first-l|:visited|:target|:focus|:input|^option:(dis|en)abled""", re.I)


def select_cases(folder: pathlib.Path):
    if not folder.is_dir():
        return
    res = folder / "test_resources"
    page = (res / "content.xhtml").as_posix()
    for t in json.loads((res / "valid_selectors.json").read_text(encoding="utf-8")):
        if "document" in t.get("exclude", []) or NOT_OURS.search(t["selector"]):
            continue
        want = "".join(x + "\n" for x in t.get("expect") or [])
        yield f"select: {t['name']}", {"input": page, "select": t["selector"], "ids": True}, want
    for t in json.loads((res / "invalid_selectors.json").read_text(encoding="utf-8")):
        yield f"select, invalid: {t['name']}", {"input": "", "select": t["selector"]}, "wrong"
    go = (folder / "selector_test.go").read_text(encoding="utf-8")
    go = go[go.index("var selectorTests = "):go.index("\n}\n", go.index("var selectorTests = "))]
    text = r'(?:`[^`]*`|"(?:[^"\\]|\\.)*")'
    for m in re.finditer(r"\n\t\{\s*(" + text + r"),\s*(" + text + r"),\s*\[\]string\{(.*?)\},\s*\},", go, re.S):
        page, css, all_ = m.groups()
        str_ = lambda x: x[1:-1] if x[0] == "`" else json.loads(x)  # noqa: E731
        want = "".join(str_(x) + "\n" for x in re.findall(text, all_))
        want = want.replace("/>", ">")
        if NOT_OURS.search(str_(css)):
            continue
        yield f"select, cascadia: {str_(css)} in {str_(page)[:60]!r}", {"input": str_(page), "select": str_(css)}, want


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--exe", required=True)
    ap.add_argument("--suite", default="C:/code/refs/golang-net/html/testdata/html5lib-tests")
    ap.add_argument("--cascadia", default="C:/code/refs/cascadia")
    ap.add_argument("--only", default="")
    ap.add_argument("--show", type=int, default=10)
    o = ap.parse_args()
    root = pathlib.Path(__file__).resolve().parents[2]
    out = root / "basalt-out" / "html_suite"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.bsl").write_text(PROGRAM, encoding="utf-8", newline="\n")
    suite = pathlib.Path(o.suite)
    cases = [c for c in [*token_cases(suite / "tokenizer"), *tree_cases(suite / "tree-construction"),
                         *select_cases(pathlib.Path(o.cascadia))] if o.only in c[0]]
    (out / "cases.txt").write_text("\n".join(json.dumps(c[1], ensure_ascii=False) for c in cases), encoding="utf-8", newline="\n")
    env = dict(os.environ, BASALT_HOME=str(root), BASALT_DAEMON="0")
    exe = out / ("suite.exe" if os.name == "nt" else "suite")
    subprocess.run([str(pathlib.Path(o.exe).resolve()), "build", str(out / "main.bsl"), "-o", str(exe)], check=True, env=env,
                   stdin=subprocess.DEVNULL)
    got = subprocess.run([str(exe), str(out / "cases.txt")], capture_output=True, stdin=subprocess.DEVNULL)
    lines = got.stdout.decode("utf-8").split("\n")[:-1]
    if len(lines) != len(cases):
        print(f"stopped after {len(lines)} of {len(cases)}: {cases[len(lines)] if len(lines) < len(cases) else ''}")
        print(got.stderr.decode("utf-8", "replace")[-1500:])
        return 1
    wrong, by_file = 0, {}
    for (name, case, want), line in zip(cases, lines):
        said = json.loads(line)
        said = as_tokens(said) if case.get("tokens") else said
        if said == want or name in EXPECTED or (want == "wrong" and said.startswith("wrong: ")):
            continue
        wrong += 1
        by_file[name.split(":")[0]] = by_file.get(name.split(":")[0], 0) + 1
        if wrong <= o.show:
            print(f"== {name}\n{case['input']!r} {case.get('inside', '') or case.get('raw', '') or case.get('select', '')}")
            if case.get("tokens"):
                print(f"want {want}\ngot  {said}")
            else:
                print(f"want\n{want}got\n{said}")
    if by_file:
        print(by_file)
    print(f"{len(cases)} cases, {wrong} wrong")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
