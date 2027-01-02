"""std.core.yaml 对着官方的用例集（github.com/yaml/yaml-test-suite 的 data 分支）量：该读得成的读成一样的 JSON，该报错的报错；
读得成的再写出去、读回来要一样。

    git clone --depth 1 -b data https://github.com/yaml/yaml-test-suite C:/code/refs/yaml-test-data
    python -X utf8 tools/check/yaml_suite.py --exe build/win-debug/basalt.exe [--suite C:/code/refs/yaml-test-data]

2027-01-01 写 YAML 时加的。用例集不进仓库。拿列表、映射当键的没有 JSON 可比，单独数着。
"""
import argparse
import json
import os
import pathlib
import subprocess
import sys

PROGRAM = """
import std.core.json;
import std.core.mem;
import std.core.yaml;
import std.heap;
import std.io;
import std.io.process;

// 一份一行：! 开头的是没读成，~ 开头的是写出去读回来变了，别的是各份的 JSON
pub fn main() !void {
    const args = (try process.args(heap.gpa())).list;
    const list = try io.read_file(io.blocking(), heap.gpa(), args[1]);
    for path in list.lines() {
        var arena = mem.Arena.init(heap.gpa());
        defer arena.deinit();
        const a = arena.allocator();
        const text = try io.read_file(io.blocking(), a, path);
        const docs = yaml.parse_all(json.Value, a, text, .{ .merge = false }) catch |e| { io.println($"! {e}"); continue; };
        const back = yaml.parse(json.Value, a, try yaml.to_text(a, docs), .{ .merge = false }) catch |e| { io.println($"~ {e}"); continue; };
        io.println($"{if (back == json.Value{ .array = docs }) "" else "~ "}{try json.to_text(a, docs)}");
    }
}
"""

# 有意和用例不一样的
ON_PURPOSE = {
    "2JQS": "两个空的键：重复的键是错误（用例只管语法）",
}


def documents(text):  # 一份接一份的 JSON
    out, at, d = [], 0, json.JSONDecoder()
    while text[at:].strip():
        while text[at].isspace():
            at += 1
        v, at = d.raw_decode(text, at)
        out.append(v)
    return out


def same(want, got):
    if isinstance(want, dict):
        return isinstance(got, dict) and want.keys() == got.keys() and all(same(want[k], got[k]) for k in want)
    if isinstance(want, list):
        return isinstance(got, list) and len(want) == len(got) and all(map(same, want, got))
    return type(want) is type(got) and want == got or {type(want), type(got)} == {int, float} and want == got


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--exe", required=True)
    p.add_argument("--suite", default="C:/code/refs/yaml-test-data")
    p.add_argument("--show", type=int, default=20)
    o = p.parse_args()
    root = pathlib.Path(__file__).resolve().parents[2]
    out = root / "basalt-out" / "yaml_suite"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.bsl").write_text(PROGRAM, encoding="utf-8")
    env = dict(os.environ, BASALT_DAEMON="0")
    env.setdefault("BASALT_HOME", str(root))
    exe = out / "suite.exe"
    r = subprocess.run([o.exe, "build", str(out / "main.bsl"), "--release", "-o", str(exe)], env=env, capture_output=True, text=True, encoding="utf-8")
    if r.returncode:
        sys.exit(r.stderr + r.stdout)
    suite = pathlib.Path(o.suite)
    # name/、tags/ 是指向别的用例的链接（Windows 上取出来是文件或者重的一份）
    cases = sorted(p.parent for p in suite.rglob("in.yaml") if p.relative_to(suite).parts[0] not in ("name", "tags"))
    if not cases:
        sys.exit(f"no cases under {suite}")
    (out / "list.txt").write_text("\n".join(str(c / "in.yaml") for c in cases), encoding="utf-8")
    r = subprocess.run([str(exe), str(out / "list.txt")], capture_output=True, encoding="utf-8")
    lines = r.stdout.split("\n")
    if r.returncode or len(lines) - 1 != len(cases):
        sys.exit(f"the program stopped at {cases[len(lines) - 1]}: {r.stderr[-2000:]}")
    bad, good, apart = [], 0, 0
    for case, line in zip(cases, lines):
        name = "/".join(case.relative_to(suite).parts)
        refused, want = line.startswith("! "), case / "in.json"
        if (case / "error").exists():
            if refused:
                good += 1
            else:
                bad.append(f"accepted {name}: {line[:160]}")
        elif line.startswith("~ "):
            bad.append(f"written back differently {name}: {line[:200]}")
        elif refused and "unsupported_key" in line or not refused and not want.exists():
            apart += 1
        elif refused:
            if name.split("/")[0] in ON_PURPOSE:
                apart += 1
            else:
                bad.append(f"refused {name}: {line}")
        elif same(documents(want.read_text(encoding="utf-8")), json.loads(line)):
            good += 1
        else:
            bad.append(f"differs {name}: {line[:200]}")
    for b in bad[: o.show]:
        print(b)
    print(f"{len(cases)} cases, {good} right, {len(bad)} wrong, {apart} without JSON to compare")
    sys.exit(1 if bad else 0)


main()
