"""核对运行时链接清单，按需对拍发布种子和自举编译器生成的目标文件。"""
import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
# 头文件以外的双向入口。自举目标文件还带一个供调试器读取的全局符号。
EXTRA = {"bs_co_after_panic", "bs_sym_lookup", "bs_sym_unwind",
         "bs_test_main", "bs_debug_error_names"}
WIDE = {"__divti3", "__modti3", "__udivti3", "__umodti3"}
SYMBOL = r"(?:bs_\w+|__u?(?:div|mod)ti3)"


def inventory():
    header = (ROOT / "runtime/basalt_rt.h").read_text(encoding="utf-8")
    header = re.sub(r"//[^\n]*|/\*.*?\*/", "", header, flags=re.S)
    names = set(re.findall(r"\b(bs_\w+)\s*(?=\(|;)", header)) - {"bs_err"}
    expected = {}
    for line in (ROOT / "docs/toolchain.md").read_text(encoding="utf-8").splitlines():
        cells = [v.strip() for v in line.strip("|").split("|")]
        if len(cells) != 5 or not re.match(rf"`{SYMBOL}`", cells[1]):
            continue
        states = [value.split("/") for value in cells[2:4]]
        if any(len(pair) != 2 or not set(pair) <= {"D", "U", "—"} for pair in states):
            raise ValueError(f"invalid ABI status: {line}")
        for name in re.findall(rf"`({SYMBOL})`", cells[1]):
            if name in expected:
                raise ValueError(f"duplicate ABI entry: {name}")
            expected[name] = states
    if delta := (names | EXTRA | WIDE) ^ expected.keys():
        raise ValueError(f"header and inventory disagree: {sorted(delta)}")
    return expected


def inspect(nm, folder):
    objects = sorted(folder.glob("*.o"))
    if not objects:
        raise ValueError(f"no object files in {folder}")
    external, defined = set(), set()
    # 目录名可能很长。只传文件名并分批，避免超过 Windows 的命令行长度。
    for i in range(0, len(objects), 48):
        output = subprocess.check_output(
            [nm, "-g", "-P", *(p.name for p in objects[i:i + 48])],
            cwd=folder, text=True, encoding="utf-8", errors="replace")
        for name, kind in re.findall(rf"^({SYMBOL})\s+([A-Za-z])\b", output, re.M):
            if kind in {"U", "w", "v"}:
                external.add(name)
            else:
                defined.add(name)
    return {name: "D" if name in defined else "U" for name in external | defined}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--nm", default="llvm-nm")
    parser.add_argument("--target", choices=["windows", "linux"])
    parser.add_argument("--seed", type=Path)
    parser.add_argument("--current", type=Path)
    args = parser.parse_args()
    if bool(args.target) != bool(args.seed or args.current):
        parser.error("supply --target together with --seed or --current")
    entries = inventory()
    nm = str(Path(args.nm).resolve()) if Path(args.nm).is_file() else args.nm
    print(f"runtime ABI: {len(entries)} entries")
    failed = False
    for i, folder in enumerate((args.seed, args.current)):
        if not folder:
            continue
        found = inspect(nm, folder)
        for name in sorted(found.keys() | entries.keys()):
            want = entries[name][i][int(args.target == "linux")] if name in entries else "—"
            got = found.get(name, "—")
            if got != want:
                print(f"{folder}: {name}: expected {want}, found {got}", file=sys.stderr)
                failed = True
        print(f"{folder}: {len(found)} symbols, {list(found.values()).count('U')} unresolved")
    return int(failed)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"runtime ABI: {error}")
