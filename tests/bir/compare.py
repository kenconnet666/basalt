"""同一份 HIR 经原路径与 BIR 生成程序，比较指令语义、实际结果和溢出位置。"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

SOURCE = Path(__file__).with_name("integers.bsl").resolve()
EXPECTED = """normal 42 42
wrap -2147483648
sat 2147483647
checked 42
unsigned 4294967295
flow 13 1 42 3 3
"""


def run(*cmd, code=0, stdin=None):
    p = subprocess.run(cmd, env={**os.environ, "BASALT_DAEMON": "0"}, text=True,
                       encoding="utf-8", errors="replace", capture_output=True, input=stdin, timeout=180)
    result = p.stdout + p.stderr
    if p.returncode != code:
        raise RuntimeError(f"{cmd} returned {p.returncode}, expected {code}\n{result[-3000:]}")
    return result


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def check_ir(path, release):
    ir = path.read_text(encoding="utf-8")
    operations = {
        "plain": "add nsw i32" if release else "llvm.sadd.with.overflow.i32",
        "unsigned_plain": "add nuw i32" if release else "llvm.uadd.with.overflow.i32",
        "wrapped": "add i32",
        "saturated": "llvm.sadd.sat.i32",
        "unsigned_sat": "llvm.uadd.sat.i32",
        "checked": "llvm.sadd.with.overflow.i32",
        "unsigned_checked": "llvm.uadd.with.overflow.i32",
    }
    for name, op in operations.items():
        fn = re.search(rf"^define [^\n]*@integers\.{name}\(.*?^\}}", ir, re.M | re.S)
        require(fn and op in fn[0], f"{path}: expected {op} in {name}\n{fn[0] if fn else ''}")


def trace(output):
    functions = re.findall(r"^bir fn integers\.(\w+) ", output, re.M)
    expected = {"plain", "unsigned_plain", "wrapped", "saturated", "checked",
                "unsigned_checked", "unsigned_sat", "accumulate", "early"}
    require(set(functions) == expected and len(functions) == len(expected), output)
    for needle in ("llvm fn integers.fallback (operation)", "llvm fn integers.main (signature)",
                   "add.plain ", "add.wrap ", "add.sat ", "add.checked ", "branch ", "jump "):
        require(needle in output, output)
    return output[output.index("bir fn integers."):output.index("llvm fn integers.main")]


def check(compiler, root, release):
    mode = "release" if release else "debug"
    opts = ["--release"] if release else []
    lines = SOURCE.read_text(encoding="utf-8").splitlines()
    overflow = [i for i, line in enumerate(lines, 1) if line.strip() == "return a + b;"][:2]
    results = []
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        cmd = [compiler, "build", SOURCE, *opts, f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe]
        if bir:
            cmd.append("--bir")
        log = run(*cmd, "--emit-llvm")
        if bir:
            # 即使上一次产物可以复用，也要对本次转换做验证，输出稳定的文本。
            diagnostic = trace(log)
            require(diagnostic == trace(run(*cmd)), "unstable BIR diagnostics")
        else:
            require("bir fn " not in log, log)
        check_ir(out / "obj" / mode / "integers.ll", release)
        output = run(exe)
        require(output == EXPECTED, output)
        results.append(output)
        if not release:
            location = next(i for i, line in enumerate(lines, 1) if "sum +%= i" in line)
            stop = run(compiler, "debug", "--exe", exe, "--batch",
                       stdin=f"b integers.bsl:{location}\nc\nlocals\ndelete 1\nc\n")
            for text in (f"integers.bsl:{location}", "param n: i32 = 4", "local sum: i32 = 6",
                         "local i: i32 = 3", "exited with code 0"):
                require(text in stop, stop)
            for count, line in enumerate(overflow, 1):
                panic = run(exe, *(["overflow"] * count), code=101)
                require("panic: integer overflow" in panic and f"integers.bsl:{line}\n" in panic, panic)
    require(results[0] == results[1], f"{mode}: paths disagree")
    print(f"BIR {mode}: 9 functions, 129 loop cases, direct and BIR outputs agree")
    return diagnostic


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="basalt-bir-") as tmp:
        debug = check(sys.argv[1], Path(tmp), False)
        release = check(sys.argv[1], Path(tmp), True)
        require(debug == release, "BIR changed with optimization level")
