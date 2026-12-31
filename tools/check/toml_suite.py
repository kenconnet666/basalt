"""std.core.toml 对着 TOML 官方的用例集（github.com/toml-lang/toml-test，照 1.1 的那份单子）量：该读得成的读成一样的树，该报错的报错。

    git clone --depth 1 https://github.com/toml-lang/toml-test C:/code/refs/toml-test
    python -X utf8 tools/check/toml_suite.py --exe build/win-debug/basalt.exe [--suite C:/code/refs/toml-test/tests]

2026-12-31 写 TOML 时加的。用例集不进仓库。
"""
import argparse
import json
import math
import os
import pathlib
import subprocess
import sys

PROGRAM = """
import std.core.json;
import std.core.mem;
import std.core.toml;
import std.heap;
import std.io;
import std.io.process;

fn show(w: io.Writer, v: toml.Value) !void {
    switch (v) {
        .table => |t| {
            try w.write("{");
            var first = true;
            for k, e in t.items {
                if (!first) try w.write(",");
                first = false;
                try json.write_string(w, k);
                try w.write(":");
                try show(w, e.value);
            }
            return w.write("}");
        },
        .array => |xs| {
            try w.write("[");
            for x, i in xs, [0..) { if (i != 0) try w.write(","); try show(w, x); }
            return w.write("]");
        },
        .string => |s| { try w.write("{\\"type\\":\\"string\\",\\"value\\":"); try json.write_string(w, s); return w.write("}"); },
        .integer => |x| return w.print($"{{\\"type\\":\\"integer\\",\\"value\\":\\"{x}\\"}}"),
        .float => |x| return w.print($"{{\\"type\\":\\"float\\",\\"value\\":\\"{x}\\"}}"),
        .boolean => |x| return w.print($"{{\\"type\\":\\"bool\\",\\"value\\":\\"{x}\\"}}"),
        .time => |t| return w.print($"{{\\"type\\":\\"{switch (t.kind) { .offset => "datetime", .local => "datetime-local", .date => "date-local", .time => "time-local" }}\\",\\"value\\":\\"{t.text}\\"}}"),
    }
}

pub fn main() !void {
    const args = (try process.args(heap.gpa())).list;
    const list = try io.read_file(io.blocking(), heap.gpa(), args[1]);
    for path in list.lines() {
        var arena = mem.Arena.init(heap.gpa());
        defer arena.deinit();
        const a = arena.allocator();
        const text = try io.read_file(io.blocking(), a, path);
        var d = toml.Diagnostic{};
        if (toml.parse_table(a, text, &d)) |t| {
            try show(io.stdout(), .{ .table = t });
            io.println("");
        } else |e| io.println($"! {e} {&d}");
    }
}
"""


def same(want, got):
    if isinstance(want, dict) and set(want) == {"type", "value"} and isinstance(want["type"], str):
        if not isinstance(got, dict) or got.get("type") != want["type"]:
            return False
        w, g = want["value"], got["value"]
        if want["type"] == "float":
            w, g = float(w), float(g)
            return math.isnan(w) and math.isnan(g) or w == g
        if want["type"].startswith(("datetime", "time")):
            return moment(w) == moment(g)
        return w == g
    if isinstance(want, dict):
        return isinstance(got, dict) and set(want) == set(got) and all(same(want[k], got[k]) for k in want)
    if isinstance(want, list):
        return isinstance(got, list) and len(want) == len(got) and all(map(same, want, got))
    return want == got


def moment(s):  # 秒能不写、小数末尾的 0、大小写、Z 和 +00:00
    s = s.upper().replace(" ", "T").replace("Z", "+00:00")
    day, clock = s.split("T") if "T" in s else ("", s)
    zone = ""
    for sign in "+-":
        if sign in clock:
            at = clock.index(sign)
            clock, zone = clock[:at], clock[at:]
    if clock.count(":") == 1:
        clock += ":00"
    if "." in clock:
        clock = clock.rstrip("0").rstrip(".")
    return day, clock, zone


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--exe", required=True)
    p.add_argument("--suite", default="C:/code/refs/toml-test/tests")
    p.add_argument("--show", type=int, default=20)
    o = p.parse_args()
    root = pathlib.Path(__file__).resolve().parents[2]
    out = root / "basalt-out" / "toml_suite"
    out.mkdir(parents=True, exist_ok=True)
    (out / "main.bsl").write_text(PROGRAM, encoding="utf-8")
    env = dict(os.environ, BASALT_DAEMON="0")
    env.setdefault("BASALT_HOME", str(root))
    exe = out / "suite.exe"
    r = subprocess.run([o.exe, "build", str(out / "main.bsl"), "--release", "-o", str(exe)], env=env, capture_output=True, text=True, encoding="utf-8")
    if r.returncode:
        sys.exit(r.stderr + r.stdout)
    suite = pathlib.Path(o.suite)
    names = [n for n in (suite / "files-toml-1.1.0").read_text().split() if n.endswith(".toml")]
    (out / "list.txt").write_text("\n".join(str(suite / n) for n in names), encoding="utf-8")
    r = subprocess.run([str(exe), str(out / "list.txt")], capture_output=True, encoding="utf-8")
    lines = r.stdout.split("\n")
    bad = []
    if r.returncode or len(lines) - 1 != len(names):
        sys.exit(f"the program stopped at {names[len(lines) - 1]}: {r.stderr[-2000:]}")
    for name, line in zip(names, lines):
        if name.startswith("invalid/"):
            if not line.startswith("!"):
                bad.append(f"accepted {name}: {line[:120]}")
        elif line.startswith("!"):
            bad.append(f"refused {name}: {line}")
        elif not same(json.loads((suite / name).with_suffix(".json").read_text(encoding="utf-8")), json.loads(line)):
            bad.append(f"differs {name}: {line[:200]}")
    for b in bad[: o.show]:
        print(b)
    print(f"{len(names)} files, {len(bad)} wrong")
    sys.exit(1 if bad else 0)


main()
