"""std.xlsx 和 calamine（Rust，Python 的包）对着读一批真的 .xlsx：每一格的种类和值都要一样。

    uv run --no-project --with python-calamine python -X utf8 tools/check/xlsx_same.py --exe build/win-debug/basalt.exe [文件夹 …] [--only 片段]

不给文件夹时读 C:/code/refs/calamine/tests、C:/code/refs/rust_xlsxwriter（两个项目自己的用例，不在仓库里）。
calamine 的 Python 版把错误的格子（#N/A）给成空的，这一样不算。KNOWN 里的是看过的：我们认得、它不认或者读错了。
2026-12-31：1250 份，不一样的都在 KNOWN 里。
"""
import argparse
import datetime
import glob
import os
import shutil
import subprocess
import sys
import warnings
from pathlib import Path

import python_calamine as pc

warnings.simplefilter("ignore")
ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "basalt-out/xlsx_same"
KNOWN = {"bool_cell_values.xlsx", "cell_cdata.xlsx", "cell_ext_lst.xlsx", "oversized_sparse_range.xlsx", "zip_local_header_mismatch.xlsx",
         "zip_time_mismatch.xlsx"}
DUMP = r"""
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.io;
import std.io.process;
import std.xlsx;

fn one(@arena a: mem.Allocator, fs: io.Io, path: []const u8, out: *List(u8)) !void {
    const book = try xlsx.open(a, try io.read_file(fs, a, path));
    for *s in book.sheets {
        out.print($"== {s.name}\n");
        const rows = s.rows(a) catch |e| { out.print($"!! {e}\n"); continue; };
        for r, i in rows, [1 as usize..) { for c, k in r, [0..) {
            switch (c) {
                .empty => {},
                .text => |x| out.print($"{i} {k} s {x:?}\n"),
                .number => |x| out.print($"{i} {k} n {x}\n"),
                .flag => |x| out.print($"{i} {k} b {x}\n"),
                .fault => |x| out.print($"{i} {k} e {x}\n"),
                .time => |x| out.print($"{i} {k} t {x.to_unix_ms()}\n"),
                .span => |x| out.print($"{i} {k} d {x.ns / 1000000}\n"),
            }
        } }
    }
}

pub fn main() !void {
    const c = mem.c_allocator();
    const fs = io.blocking();
    const args = try process.args(c);
    const list = try io.read_file(fs, c, args.list[1]);
    for path, i in list.lines(), [0..) {
        var arena = mem.Arena.init(c);
        defer arena.deinit();
        const a = arena.allocator();
        var out = List(u8).init(a);
        one(a, fs, path, &out) catch |e| { out.clear(); out.print($"!! {e}\n"); };
        try io.write_file(fs, io.path.join(a, args.list[2], fmt.alloc_print(a, $"{i}.txt")), out.items);
    }
}
"""
EPOCH = datetime.datetime(1970, 1, 1)


def value(v):
    if v is None or v == "":
        return None
    if isinstance(v, bool):
        return "b", v
    if isinstance(v, (int, float)):
        return "n", float(v)
    if isinstance(v, datetime.datetime):
        return "t", round((v - EPOCH).total_seconds() * 1000)
    if isinstance(v, datetime.date):
        return "t", (v - EPOCH.date()).days * 86400000
    if isinstance(v, datetime.time):
        return "d", round(((v.hour * 60 + v.minute) * 60 + v.second) * 1000 + v.microsecond / 1000)
    if isinstance(v, datetime.timedelta):
        return "d", round(v.total_seconds() * 1000)
    return "s", v


def unquoted(v):
    out, j = "", 0
    while j < len(v):
        if v[j] != "\\":
            out += v[j]
            j += 1
            continue
        n = v[j + 1]
        if n == "x":
            out += chr(int(v[j + 2:j + 4], 16))
            j += 4
        elif n == "u":
            e = v.index("}", j)
            out += chr(int(v[j + 3:e], 16))
            j = e + 1
        else:
            out += {"n": "\n", "t": "\t", "r": "\r"}.get(n, n)
            j += 2
    return out


def ours(i):
    out, sheet = {}, None
    for line in open(OUT / f"{i}.txt", encoding="utf-8", newline="\n").read().split("\n"):
        if line.startswith("== "):
            sheet = out.setdefault(line[3:], {})
        elif line.startswith("!! "):
            if sheet is None:
                return line[3:]
            sheet["!"] = line[3:]
        elif line:
            r, c, k, v = line.split(" ", 3)
            sheet[(int(r) - 1, int(c))] = (k, float(v) if k == "n" else int(v) if k in "td" else v == "true" if k == "b" else unquoted(v[1:-1])
                                           if k == "s" else v)
    return out


def theirs(path):
    try:
        book = pc.CalamineWorkbook.from_path(path)
    except Exception as e:
        return f"!{e}"
    out = {}
    for name in book.sheet_names:
        try:
            s = book.get_sheet_by_name(name)
            top = s.start or (0, 0)
            out[name] = {(top[0] + r, top[1] + c): value(v) for r, row in enumerate(s.to_python(skip_empty_area=True))
                         for c, v in enumerate(row) if value(v) is not None}
        except Exception as e:
            out[name] = f"!{e}"
    return out


def alike(x, y):
    if x == y or (y is None and x[0] == "e"):
        return True
    if x is None or y is None or x[0] != y[0]:
        return False
    if x[0] == "n":
        return abs(x[1] - y[1]) <= 1e-12 * max(1, abs(y[1]))
    return x[0] in "td" and abs(x[1] - y[1]) <= 1


def differences(a, b):
    if isinstance(a, str) or isinstance(b, str):
        return [] if isinstance(a, str) and isinstance(b, str) else [f"opening: ours {a if isinstance(a, str) else 'ok'}, calamine {b if isinstance(b, str) else 'ok'}"]
    out = [f"sheets: {sorted(a)} / {sorted(b)}"] if set(a) != set(b) else []
    for name in set(a) & set(b):
        x, y = a[name], b[name]
        if isinstance(y, str) or "!" in x:
            if not (isinstance(y, str) and "!" in x):
                out.append(f"{name}: ours {x.get('!', 'ok')}, calamine {y if isinstance(y, str) else 'ok'}")
            continue
        out += [f"{name} {k}: ours {x.get(k)}, calamine {y.get(k)}" for k in sorted(set(x) | set(y)) if not alike(x.get(k), y.get(k))]
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("dirs", nargs="*", default=["C:/code/refs/calamine/tests", "C:/code/refs/rust_xlsxwriter"])
    p.add_argument("--exe", default=str(ROOT / "build/win-debug/basalt.exe"))
    p.add_argument("--only", default="")
    o = p.parse_args()
    files = sorted(f.replace("\\", "/") for d in o.dirs for f in glob.glob(f"{d}/**/*.xls[xm]", recursive=True) if o.only in f)
    shutil.rmtree(OUT, ignore_errors=True)
    OUT.mkdir(parents=True)
    (OUT / "dump.bsl").write_text(DUMP, encoding="utf-8", newline="\n")
    (OUT / "list.txt").write_text("\n".join(files), encoding="utf-8", newline="\n")
    exe = OUT / "dump.exe"
    env = {**os.environ, "BASALT_HOME": str(ROOT), "BASALT_DAEMON": "0"}
    subprocess.run([os.path.abspath(o.exe), "build", str(OUT / "dump.bsl"), "--release", "--checks", "-o", str(exe)], env=env, check=True,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
    subprocess.run([str(exe), str(OUT / "list.txt"), str(OUT)], check=True, stdin=subprocess.DEVNULL)
    wrong = known = 0
    for i, f in enumerate(files):
        d = differences(ours(i), theirs(f))
        if not d:
            continue
        if Path(f).name in KNOWN:
            known += 1
            continue
        wrong += 1
        print(f"{f}: {len(d)} different\n    " + "\n    ".join(x[:200] for x in d[:4]))
    print(f"{len(files)} files, {wrong} wrong, {known} known differences")
    return 1 if wrong else 0


if __name__ == "__main__":
    sys.exit(main())
