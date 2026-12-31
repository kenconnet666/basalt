"""std.core.xml 对着 W3C 的符合性用例集（XML Test Suite 20130923）量：格式良好的读得成，不良好的报错。

    curl -L https://www.w3.org/XML/Test/xmlts20130923.tar.gz | tar xz -C C:/code/refs/xmlts
    python -X utf8 tools/check/xml_suite.py --exe build/win-debug/basalt.exe [--suite C:/code/refs/xmlts/xmlconf]

说好不做的不算错：DTD 自己的语法（expat 在 DOCTYPE 里面报的错）、在别的文件里的实体和 DTD、
有 BOM 又写着别的编码的（以 BOM 为准）；XML 1.1 和只归旧版的用例跳过。
2026-12-31 写 XML 时加的。用例集不进仓库。
"""
import argparse
import os
import pathlib
import re
import subprocess
import sys
import xml.parsers.expat as expat

PROGRAM = """
import std.core.mem;
import std.core.xml;
import std.heap;
import std.io;
import std.io.process;

pub fn main() !void {
    const args = (try process.args(heap.gpa())).list;
    const list = try io.read_file(io.blocking(), heap.gpa(), args[1]);
    for path in list.lines() {
        var arena = mem.Arena.init(heap.gpa());
        defer arena.deinit();
        const a = arena.allocator();
        const text = try io.read_file(io.blocking(), a, path);
        var d = xml.Diagnostic{};
        if (xml.parse_diag(a, text, .{}, &d)) |root| {
            const once = try xml.to_text(a, root); // 写出去再读回来要一样
            const again = xml.parse_diag(a, once, .{}, &d) catch { io.println($"{path}\\tthe text written back: {&d}"); continue; };
            io.println($"{path}\\t{if (try xml.to_text(a, again) == once) "ok" else "written differently the second time"}");
        } else |_| io.println($"{path}\\terror {&d}");
    }
}
"""

# rmt-e2e-61：写着 UTF-16、其实是 UTF-8 的照念（.NET 的 StringWriter 写出来就是这样；读进来的人转过编码、没改头一行的也是）
BY_BOM = {"hst-lhs-007", "hst-lhs-008", "rmt-e2e-61"}  # 有 BOM 又写着别的编码


def cases(suite: pathlib.Path):
    seen = {}
    for top, _, files in os.walk(suite):
        for name in files:
            if not name.endswith(".xml"):
                continue
            text = (pathlib.Path(top) / name).read_text(encoding="utf-8", errors="replace")
            if "<TEST " not in text:
                continue
            text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
            for m in re.finditer(r"<TEST\s+([^>]*?)>", text, flags=re.S):
                at = {k: a or b for k, a, b in re.findall(r"""(\w+)\s*=\s*(?:"([^"]*)"|'([^']*)')""", m.group(1))}
                path = pathlib.Path(top) / at.get("URI", "")
                version = at.get("VERSION", "1.0") + at.get("RECOMMENDATION", "")
                if not path.is_file() or "1.1" in version or "5" not in at.get("EDITION", "5").split():
                    continue
                seen[path.as_posix()] = at
    return seen


def error_in_dtd(path: str) -> bool:
    data = pathlib.Path(path).read_bytes()
    parser = expat.ParserCreate()
    ended = []
    parser.EndDoctypeDeclHandler = lambda: ended.append(1)
    try:
        parser.Parse(data, True)
        return True  # expat 也没报：错在它没读的别的文件里
    except expat.ExpatError:
        return b"<!DOCTYPE" in data and not ended


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--exe", required=True)
    ap.add_argument("--suite", default="C:/code/refs/xmlts/xmlconf")
    o = ap.parse_args()
    root = pathlib.Path(__file__).resolve().parents[2]
    out = root / "basalt-out" / "xml_suite"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.bsl").write_text(PROGRAM, encoding="utf-8", newline="\n")
    all_cases = cases(pathlib.Path(o.suite))
    (out / "list.txt").write_text("\n".join(all_cases), encoding="utf-8", newline="\n")
    env = dict(os.environ, BASALT_HOME=str(root), BASALT_DAEMON="0")
    exe = out / ("suite.exe" if os.name == "nt" else "suite")
    subprocess.run([o.exe, "build", str(out / "main.bsl"), "-o", str(exe)], check=True, env=env, stdin=subprocess.DEVNULL)
    got = subprocess.run([str(exe), str(out / "list.txt")], capture_output=True, encoding="utf-8", stdin=subprocess.DEVNULL)
    said = dict(line.split("\t", 1) for line in got.stdout.split("\n") if "\t" in line)
    wrong = outside = 0
    for path, at in all_cases.items():
        r = said.get(path, "crashed: " + got.stderr[-300:])
        if r.startswith("error"):
            if at["TYPE"] in ("not-wf", "error"):
                continue
            if "isn't read" in r or "the DTD's other files" in r:
                outside += 1
                continue
        elif r == "ok" and (at["TYPE"] != "not-wf" or at.get("RECOMMENDATION", "").startswith("NS")
                            or at["ID"] in BY_BOM or error_in_dtd(path)):
            continue
        wrong += 1
        print(f"{at['ID']} ({at['TYPE']}) {path}: {r}")
    print(f"{len(all_cases)} files, {wrong} wrong, {outside} need files that are never read")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
