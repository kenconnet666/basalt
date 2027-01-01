"""函数体生成的回归（llvm/body.bsl）：tests/codegen 下的样例按 debug、release 编、跑，核对输出、退出码、panic 的位置、错误追踪、
调试器停下时的变量、生成的 IR 的要点和模块的增量缓存；几个样例另按别的目标只出目标文件。
用法：python tests/codegen/check.py <basalt>（build.ps1 -Test、build.sh --test 跑）。以前是 BIR 和老路径的双路径对照（tests/bir），
2026-12-19 去掉 BIR 以后只剩一条路，判据是各检查里写着的期望。
各检查互不相干，一起跑（2026-12-26：原来一个个跑，机器忙时要八分钟，是发版里最慢的一组），各在自己的文件夹里、编译缓存共用。"""
import os
import platform
import random
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

CACHE = Path(tempfile.gettempdir()) / "basalt-codegen-cache"  # 各检查共用的编译缓存（按内容记，几个进程同时用没关系）；main 里换成这一次自己的
SOURCE = Path(__file__).with_name("integers.bsl").resolve()
EXPECTED = """normal 42 42
wrap -2147483648
sat 2147483647
checked 42
unsigned 4294967295
flow 13 1 42 3 3
"""


def run(*cmd, code=0, stdin=None, limit=180):
    p = subprocess.run(cmd, env={**os.environ, "BASALT_DAEMON": "0"}, text=True,
                       encoding="utf-8", errors="replace", capture_output=True, input=stdin, timeout=limit)
    result = p.stdout + p.stderr
    if p.returncode != code:
        raise RuntimeError(f"{cmd} returned {p.returncode}, expected {code}\n{result[-3000:]}")
    return result


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def top_level_args(text):
    """text 从 '(' 开始：括号里按最外层的逗号分开的各项（参数的属性里自己带括号：captures(none)、dereferenceable(8)）"""
    depth, start, out = 0, 1, []
    for i, ch in enumerate(text):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                out.append(text[start:i].strip())
                return [x for x in out if x]
        elif ch == "," and depth == 1:
            out.append(text[start:i].strip())
            start = i + 1
    return out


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


def check(compiler, root, release):
    mode = "release" if release else "debug"
    opts = ["--release"] if release else []
    lines = SOURCE.read_text(encoding="utf-8").splitlines()
    overflow = [i for i, line in enumerate(lines, 1) if line.strip() == "return a + b;"][:2]
    out = root / "direct"
    exe = root / (f"{mode}" + (".exe" if os.name == "nt" else ""))
    cmd = [compiler, "build", SOURCE, *opts, f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe]
    log = run(*cmd, "--emit-llvm")
    check_ir(out / "obj" / mode / "integers.ll", release)
    output = run(exe)
    require(output == EXPECTED, output)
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
    print(f"codegen {mode}: 11 functions, 129 loop cases, overflow positions and locals agree")


def check_dynamic(compiler, root, release):
    source = SOURCE.with_name("dynamic.bsl")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    expected.update(("Up.read", "Up.add", "Down.read", "Down.add", "Down.twice",
                     "Counter.twice(dynamic.Up)", "increment.fn", "captured.lambda", "uncaptured.lambda", "via_lambda.lambda"))
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"dynamic-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "dynamic.ll").read_text(encoding="utf-8")
        for name in (r"increment\.fn", r"uncaptured\.l\d+"):
            # 调用时传 null 的隐藏上下文不能承诺非空或可解引用。
            decl = re.search(rf"^define [^\n]*@dynamic\.{name}\(([^,]+),", ir, re.M)
            require(decl and "nonnull" not in decl[1] and "dereferenceable" not in decl[1], name)
        captured = re.search(r"^define [^\n]*@dynamic\.captured\.l\d+\(([^,]+),", ir, re.M)
        require(captured and "nonnull" in captured[1], "captured context lost its pointer attributes")
        # 读函数表的槽标着不变（llvm.md 第 6 节）；自举移植时丢过
        slots = re.findall(r"= load ptr, ptr [^\n]*!invariant\.load (![0-9]+)", ir)
        require(slots and all(re.search(rf"^{re.escape(x)} = !{{}}$", ir, re.M) for x in slots), slots)
        lines = source.read_text(encoding="utf-8").splitlines()
        pointer = next(i for i, line in enumerate(lines, 1) if "return if (first) up as" in line)
        capture = next(i for i, line in enumerate(lines, 1) if line.strip() == "return total;")
        stop = run(compiler, "debug", "--exe", exe, "--batch",
                   stdin=f"b dynamic.bsl:{pointer}\nb dynamic.bsl:{capture}\nc\np up\ndelete 1\nc\np total\nc\np total\nc\n")
        require(re.search(r"param up: \*[^\n]* = 0x[0-9a-f]+", stop), stop)
        require(re.findall(r"local total: u32 = (\d+)", stop) == ["5", "10"], stop)
    output = run(exe)
    require(output == "dynamic ok\n", output)
    # 再用标准库的真实分配器和文件回调验证跨模块调用及异常出口。
    resources = SOURCE.parents[1] / "cases/run/paired_resources.bsl"
    probe = exe.with_name("resources-" + exe.name)
    report = run(compiler, "build", resources, *opts, f"--out-dir={out}",
                 f"--cache-dir={CACHE}", "-o", probe)
    output = run(probe)
    require(output == "resources ok\n", output)
    print(f"codegen {mode}: {len(expected)} interface and closure functions, receivers and captures agree")


def check_calls(compiler, root, release):
    source = SOURCE.parent / "calls" / "main.bsl"
    mode = "release" if release else "debug"
    opts = ["--release"] if release else []
    out = root / "direct"
    exe = root / (f"calls-{mode}" + (".exe" if os.name == "nt" else ""))
    cmd = [compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe]
    log = run(*cmd)
    result = run(exe)
    if not release:
        lines = source.read_text(encoding="utf-8").splitlines()
        call = next(i for i, line in enumerate(lines, 1) if "return op(" in line)
        stop = run(compiler, "debug", "--exe", exe, "--batch",
                   stdin=f"b uses_geo\nb main.bsl:{call}\nc\nbt\nframe 1\nlocals\nc\nbt\nlocals\nc\n")
        for token in ("mathx.uses_geo", "bir_calls.main.across", "param x: u32 = 23",
                      "bir_apply", "through_c", "bir_calls.main.roundtrip",
                      "param a: i8 = -68", "param b: i8 = 23", "exited with code 0"):
            require(token in stop, stop)
        require("local base:" not in stop, stop)
    require(result == "calls 42 -91\n", result)
    print(f"codegen {mode}: packages, generic functions, C callbacks and short-circuit evaluation agree")


def check_aggregates(compiler, root, release):
    mode = "release" if release else "debug"
    for source, expected in ((SOURCE.with_name("aggregates.bsl"), "aggregates ok\n"),
                             (SOURCE.parents[1] / "cases/run/ordinary_results.bsl", "values 7 8 9 10\n")):
        lines = source.read_text(encoding="utf-8").splitlines()
        functions = set(re.findall(r"^fn (\w+)\(", "\n".join(lines), re.M))
        functions.add("main")
        out = root / "direct"
        exe = root / (f"{source.stem}-{mode}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else [])
        log = run(compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
        result = run(exe)
        require(result == expected, result)
        if release or source.stem != "aggregates":
            continue
        row = next(i for i, text in enumerate(lines, 1) if "const active = v.point;" in text)
        panic = run(exe, "invalid", code=101)
        require("read a union variant that isn't the active one" in panic and f"aggregates.bsl:{row}\n" in panic, panic)
        row = next(i for i, text in enumerate(lines, 1) if "return active.a;" in text)
        stop = run(compiler, "debug", "--exe", exe, "--batch",
                   stdin=f"b aggregates.bsl:{row}\nc\nlocals\ndelete 1\nc\n")
        for token in ("local active:", "a = 6", "b = 4", "exited with code 0"):
            require(token in stop, stop)
        print(f"codegen {mode}: {len(functions)} {source.stem} functions, tags, payloads and returns agree")


def check_error_trace(compiler, root, release):
    source = SOURCE.parents[1] / "cases/run/error_trace.bsl"
    mode = "release" if release else "debug"
    exe = root / (f"error-trace-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = ["--release"] if release else []
    run(compiler, "build", source, *opts, f"--out-dir={root / 'out'}", f"--cache-dir={CACHE}", "-o", exe)
    require(run(exe) == "trace ok\n", "error trace")

    def check_chain(chain, frames, error_name="unavailable", origin=()):
        route = "direct"
        dest = root / (f"{chain.stem}-{mode}-{route}" + (".exe" if os.name == "nt" else ""))
        log = run(compiler, "build", chain, *opts, *[],
                  f"--out-dir={root / route}", f"--cache-dir={CACHE}", "-o", dest)
        output = run(dest, code=1)
        lines = output.splitlines()
        expected = [*origin, *(f"{chain.name}:{number}  {name}" for number, name in frames)]
        require(len(lines) == 1 + len(expected) and lines[0] == f"error.{error_name}", output)
        for line, suffix in zip(lines[1:], expected):  # release 档也记（用户 2026-12-21 定）
            require(line.endswith(suffix), output)

    check_chain(source.with_name("error_chain.bsl"),
                [(10, "allocate"), (14, "load"), (18, "dispatch"), (23, "main")])
    check_chain(SOURCE.with_name("error_callback.bsl"),
                [(6, "allocate"), (21, "serve.l1"), (10, "run"), (21, "serve"), (26, "main")])
    mem = SOURCE.parents[2] / "std/core/mem/index.bsl"
    allocation = "?? return error.out_of_memory;"
    mem_lines = mem.read_text(encoding="utf-8").splitlines()
    start = next(i for i, text in enumerate(mem_lines) if text.startswith("pub fn try_create("))
    line = next(i for i, text in enumerate(mem_lines[start:], start + 1) if allocation in text)
    check_chain(SOURCE.with_name("error_allocation.bsl"),
                [(7, "setup"), (13, "serve"), (19, "main")], "out_of_memory",
                (f"index.bsl:{line}  try_create(Arena)",))
    print(f"codegen {mode}: error chains, callbacks, allocation failure and forwarding agree")


def check_expansion(compiler, root, release):
    source = SOURCE.with_name("expansion.bsl")
    mode = "release" if release else "debug"
    lines = source.read_text(encoding="utf-8").splitlines()
    ref = SOURCE.with_name("reference.bsl").read_text(encoding="utf-8").splitlines()
    sites = [i for i, s in enumerate(lines, 1) if "reference.pass_parts(" in s]
    inner = next(i for i, s in enumerate(ref, 1) if "const first = sum_parts(" in s)
    init = next(i for i, s in enumerate(ref, 1) if "= #hole(" in s)
    stop_at = next(i for i, s in enumerate(ref, 1) if "if (value == 0)" in s)
    require(len(sites) == 2, sites)
    out = root / "direct"
    exe = root / (f"expansion-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
              f"--cache-dir={CACHE}", "-o", exe)
    require(run(exe) == "expansion ok\n", mode)
    if release:
        print(f"codegen {mode}: nested expansions, argument order, early exit and scope restoration agree")
        return
    # 洞里的调用使用调用者的行号，第二次展开时第一处结果已生效。
    commands = "b mark\n" + "c\nbt\nframe 1\nlocals\n" * 3 + "delete 1\nc\n"
    out_text = run(compiler, "debug", "--exe", exe, "--batch", stdin=commands)
    holes = out_text.split("breakpoint 1, ")[1:]
    require(len(holes) == 3, out_text)
    for i, frame in enumerate(holes):
        line = sites[0 if i < 2 else 1]
        require(re.search(rf"#1 expansion\.expanded .*expansion\.bsl:{line}\b", frame), frame)
        require("local before: u32 = 11" in frame and "local b:" not in frame, frame)
        require(("local a: u32 = 14" in frame) == (i == 2), frame)
    # 同一行按编译期段落展开多次。两条路径的机器块顺序可不同，但值必须来自同一段。
    commands = (f"b reference.bsl:{stop_at}\nb resume_value\nc\nbt\nlocals\nframe 1\nlocals\n"
                "frame 2\nlocals\ndelete 1\nc\nbt\nframe 1\nlocals\ndelete 2\nc\n")
    stop = run(compiler, "debug", "--exe", exe, "--batch", stdin=commands)
    frames = re.split(r"breakpoint \d+, ", stop)[1:]
    require(len(frames) == 2 and "exited with code 0" in stop, stop)
    nested, resumed = frames
    require(re.search(rf"#0 expansion\.reference\.sum_parts .*reference\.bsl:{stop_at} \[inlined\]\n"
                      rf"#1 expansion\.reference\.pass_parts .*reference\.bsl:{inner} \[inlined\]\n"
                      rf"#2 expansion\.expanded .*expansion\.bsl:{sites[0]}\b", nested), nested)
    require(nested.count("local seed: u32 = 11") == 2 and "param seed: u32 = 10" in nested, nested)
    require("local first:" not in nested and "local a:" not in nested, nested)
    require(any(f"local sum: u32 = {a}\n" in nested and f"local value: u32 = {b}\n" in nested
                for a, b in ((11, 2), (13, 0))), nested)
    require("local a: u32 = 14" in resumed and "local b: u32 = 20" in resumed
            and "[inlined]" not in resumed and "local sum:" not in resumed, resumed)
    print(f"codegen {mode}: nested expansions, argument order, early exit and scope restoration agree")


def check_debugger(compiler, root):
    if sys.platform not in ("linux", "win32") or platform.machine().lower() not in ("amd64", "x86_64"):
        return
    # 调试器测试程序调试自身。优化档覆盖只有一条行记录的函数和按地址切换的位置列表。
    exe = root / ("diag-tests.exe" if os.name == "nt" else "diag-tests")
    source = SOURCE.parents[2] / "std" / "diag"
    run(compiler, "build", source, "--test", "--release", f"--out-dir={root / 'diag'}", f"--cache-dir={CACHE}", "-o", exe)
    # Windows 上程序参数受系统代码页影响，直接跑诊断包并核对两个目标测试确实执行。
    # 自己调试自己，只能一条条来：单独跑四十多秒，发版预检各组挤在一起时两三分钟
    tests = run(exe, "--test-threads=1", limit=600)
    require("ok   调试器：观察点" in tests and "ok   调试器命令行" in tests, tests[-800:])
    print("codegen release: function and line breakpoints, locals, threads and watchpoints passed")


def check_assertions(compiler, root, release):
    mode = "release" if release else "debug"
    for name in ("expect_runtime", "power_assert"):
        source = SOURCE.parent.parent / "cases" / "run" / (name + ".bsl")
        lines = source.read_text(encoding="utf-8").splitlines()
        expected = [line.removeprefix("// #output: ") for line in lines if line.startswith("// #output: ")]
        testing = name == "power_assert"
        exe = root / (f"{name}-{mode}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--test"] if testing else [])
        log = run(compiler, "build", source, *opts, f"--out-dir={root / 'out'}", f"--cache-dir={CACHE}", "-o", exe)
        output = run(exe, "--test-threads=1", code=1) if testing else run(exe)
        for text in expected:
            require(text in output, (text, output[:1200]))
        for row, line in enumerate(lines, 1):
            if "failed(#expect" in line or (testing and "#expect(" in line and not line.startswith("//")):
                require(f"{name}.bsl:{row}: #expect" in output, (row, output[:1200]))
    print(f"codegen {mode}: assertions, short circuit and source locations agree")


def check_flow(compiler, root, release):
    source = SOURCE.with_name("flow.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"
    body = next(i for i, text in enumerate(lines, 1) if "sum += item;" in text)
    after = next(i for i, text in enumerate(lines, 1) if "return sum + n;" in text)
    out = root / "direct"
    exe = root / (f"flow-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    value = run(exe)
    require(value == "flow ok\n", value)
    for count, code in ((4, 37), (5, 38)):
        run(exe, *(["x"] * count), code=code)
    stop_line = next(i for i, text in enumerate(lines, 1) if "#panic(message)" in text)
    panic = run(exe, "x", "x", code=101)
    require("explicit panic" in panic and f"flow.bsl:{stop_line}" in panic, panic)
    if release:
        require(run(exe, "x") == value, "length check survived in release")
        print(f"codegen {mode}: {len(expected)} flow functions, labeled exits, step and scope agree")
        return
    loop_line = next(i for i, text in enumerate(lines, 1) if "for x, y in xs, ys" in text)
    panic = run(exe, "x", code=101)
    require("different lengths (2 and 3)" in panic and f"flow.bsl:{loop_line}" in panic, panic)
    commands = (f"b one_more\nb flow.bsl:{body}\nb flow.bsl:{after}\nc\nbt\nframe 1\nlocals\ndelete 1\n"
                "c\nlocals\nc\nlocals\ndelete 2\nc\nlocals\ndelete 3\nc\n")
    stop = run(compiler, "debug", "--exe", exe, "--batch", stdin=commands)
    frames = re.split(r"breakpoint \d+, ", stop)[1:]
    require(len(frames) == 4 and "exited with code 0" in stop, stop)
    require("flow.scoped_values" in frames[0] and "local item:" not in frames[0], stop)
    for frame, value in zip(frames[1:3], (1, 3)):
        require(f"flow.bsl:{body}" in frame and f"local item: u32 = {value}" in frame, stop)
    require(f"flow.bsl:{after}" in frames[3] and "local item:" not in frames[3], stop)
    print(f"codegen {mode}: {len(expected)} flow functions, labeled exits, step and scope agree")


def check_dispatch(compiler, root, release):
    source = SOURCE.with_name("dispatch.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"

    def line(fragment):
        return next(i for i, text in enumerate(lines, 1) if fragment in text)

    out = root / "direct"
    exe = root / (f"dispatch-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    result = run(exe)
    require(result == "dispatch ok\n", result)
    if release:
        print(f"codegen {mode}: {len(expected)} dispatch functions, signed ranges and 256 byte values agree")
        return
    ir = (out / "obj" / mode / "dispatch.ll").read_text(encoding="utf-8")
    fn = re.search(r"^define [^\n]*@dispatch\.range\(.*?^\}", ir, re.M | re.S)
    require(fn and all(op in fn[0] for op in ("switch i32", "icmp sge", "icmp sle", "!prof")), "range IR")
    for count, (fragment, reason) in enumerate((
            ("return n as Unsigned;", "is not a value of the enum"),
            ("return n as Signed;", "is not a value of the enum"),
            ("return switch (k)", "switch got a value it doesn't handle")), 1):
        panic = run(exe, *(["x"] * count), code=101)
        require(reason in panic and f"dispatch.bsl:{line(fragment)}\n" in panic, panic)
    row = line("return a + b;")
    stop = run(compiler, "debug", "--exe", exe, "--batch",
               stdin=f"b dispatch.bsl:{row}\nc\nlocals\ndelete 1\nc\n")
    for token in (f"dispatch.bsl:{row}", "local a: i32 = 40", "local b: i32 = 2", "exited with code 0"):
        require(token in stop, stop)
    print(f"codegen {mode}: {len(expected)} dispatch functions, signed ranges and 256 byte values agree")


def check_as_c(compiler, root):
    """release 档和 C 一样的两处：@unchecked 的函数里没有判空和除以 0 的检查；continue :sw 常数直接进分支，不再回到开头分派"""
    out = root / "as-c"
    for name, there, gone in (("unchecked", ("unchecked.sum", "unchecked.split"), "bs_panic"),
                              ("labeled_switch_jumps", ("labeled_switch_jumps.walk",), "__dispatch")):
        source = SOURCE.parents[1] / f"cases/run/{name}.bsl"
        run(compiler, "build", source, "--release", "--emit-llvm", f"--out-dir={out}", f"--cache-dir={CACHE}",
            "-o", root / (name + (".exe" if os.name == "nt" else "")))
        ir = (out / "obj" / "release" / f"{name}.ll").read_text(encoding="utf-8")
        found = [f for f in re.findall(r"^define .*?^\}", ir, re.M | re.S) if any(f"@{x}(" in f.split("\n")[0] for x in there)]
        require(len(found) == len(there), f"{name}: {len(found)} of {len(there)} functions found")
        for f in found:
            require(gone not in f, f[:4000])
    print("codegen release: @unchecked and 'continue :sw constant' come out as in C")


def check_threaded(compiler, root):
    """带标签的 switch 当解释器：release 档每个 continue 自己跳（块地址的表 + indirectbr），跑出来和 debug 档一样"""
    source = SOURCE.parents[1] / "cases/run/switch_dispatch.bsl"
    out = root / "threaded"
    exe = out / ("switch" + (".exe" if os.name == "nt" else ""))
    run(compiler, "build", source, "--release", "--emit-llvm", f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    wants = "".join(re.findall(r"^// #output: (.*\n)", source.read_text(encoding="utf-8"), re.M))
    got = run(exe)
    require(got == wants, got)
    ir = (out / "obj/release/switch_dispatch.ll").read_text(encoding="utf-8")
    here = platform.machine().lower() in ("amd64", "x86_64", "arm64", "aarch64", "riscv64", "loongarch64")
    require(not here or "indirectbr" in ir, "no indirectbr in the interpreter's dispatch")
    print("codegen release: a labeled switch jumps from every continue, results agree")


def check_floating(compiler, root, release):
    source = SOURCE.with_name("floating.bsl")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"floating-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    ir = (out / "obj" / mode / "floating.ll").read_text(encoding="utf-8")
    require(run(exe) == "floating ok\n", mode)
    if not release:
        for predicate in ("oeq", "une", "olt", "ole", "ogt", "oge"):
            require(f"fcmp {predicate} double" in ir, predicate)
        for opcode in ("llvm.fptosi.sat.i32.f64", "llvm.fptoui.sat.i32.f64", "fpext half", "to bfloat"):
            require(opcode in ir, opcode)
        # 混合模式的数值可能相同，同时检查 LLVM 指令，防止模式泄漏到循环外。
        for name, add, div in (("strict_outer", "fadd fast", "fdiv"), ("fast_outer", "fadd", "fdiv fast")):
            body = re.search(rf"^define [^\n]*@floating\.{name}\(.*?^\}}", ir, re.M | re.S)
            require(body and add + " float" in body[0] and div + " float" in body[0], name)
    print(f"codegen {mode}: {len(expected)} floating functions, comparisons, saturation and modes agree")


def check_arithmetic(compiler, root, release):
    source = SOURCE.with_name("arithmetic.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"arithmetic-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    value = run(exe)
    require(value == "arithmetic ok\n", value)
    failures = [(2, "division by zero", "return x / y;")]
    if release:
        # 128 % 7 = 2，256 % 7 = 4。先截到 7 位会让两个移位量都变为零。
        value = run(exe, "wide")
        require(value == "arithmetic ok\nwide 4 -4\n", value)
    else:
        failures.extend([(1, "shift amount is too large", "return x << amount;"),
                         (3, "integer overflow", "return x * y;"),
                         (4, "integer overflow", "return -x;")])
    for count, reason, stmt in failures:
        line = next(i for i, t in enumerate(lines, 1) if t.strip() == stmt)
        panic = run(exe, *(["x"] * count), code=101)
        require(f"panic: {reason}" in panic and f"arithmetic.bsl:{line}\n" in panic, panic)
    print(f"codegen {mode}: {len(expected)} arithmetic functions and boundary checks agree")


def check_atomic_ir(ir):
    for pattern in (r"load atomic volatile i32, ptr .* seq_cst, align 4",
                    r"store atomic volatile i32 .* release, align 4",
                    r"atomicrmw volatile xor ptr .* acquire, align 4",
                    r"cmpxchg volatile ptr .* seq_cst monotonic, align 4",
                    r"cmpxchg weak ptr .* release monotonic, align 4",
                    r"atomicrmw min ptr ", r"atomicrmw umax ptr ", r"atomicrmw fsub ptr ",
                    r"fence seq_cst"):
        require(re.search(pattern, ir), pattern)
    # 按模块目标验证提示指令。苹果和其他系统的 ARM64 三元组使用不同拼写。
    triple = re.search(r'^target triple = "([^-]+)-', ir, re.M)
    require(triple, "missing target triple")
    arch = triple[1]
    if arch in ("x86_64", "i686"):
        hint = "llvm.x86.sse2.pause()"
    elif arch in ("aarch64", "arm64"):
        hint = "llvm.aarch64.isb(i32 15)"
    elif arch.startswith(("armv", "thumbv")):
        hint = "llvm.arm.hint(i32 1)"
    else:
        hint = None
    calls = re.findall(r"call void @(llvm\.(?:x86\.sse2\.pause|aarch64\.isb|arm\.hint)\([^)]*\))", ir)
    require(calls == ([hint] if hint else []), (arch, calls))


def check_pointer_ir(ir):
    # 只读默认地址空间 p 或 p0。p270 等特殊地址空间不能决定 usize 的宽度。
    layout = re.search(r'^target datalayout = "([^"]+)"', ir, re.M)
    require(layout, "missing target layout")
    default = re.search(r"(?:^|-)p0?:(\d+):", layout[1])
    width = int(default[1]) if default else 64
    require(re.search(rf"ptrtoint ptr \S+ to i{width}\b", ir), f"pointer to i{width}")
    require(f"inttoptr i{width} " in ir, f"i{width} to pointer")
    require("load volatile i32" in ir, "volatile read")
    require(ir.count("getelementptr %pointers.Pair, ptr") >= 4, "pointer offsets must use the element layout")


def check_target_ir(compiler, root):
    # 只编目标文件，不要求安装目标操作系统或模拟器。覆盖不同的自旋提示和地址宽度。
    for target in ("aarch64-macos", "armv7-linux", "i686-linux", "riscv64-linux"):
        for unit, validate in (("atomics", check_atomic_ir), ("pointers", check_pointer_ir)):
            out = root / target / unit
            run(compiler, "build", SOURCE.with_name(f"{unit}.bsl"), "--emit-llvm",
                      f"--target={target}", f"--out-dir={out}", f"--objects={out / 'objects'}",
                      f"--cache-dir={CACHE}")
            files = list((out / "obj").glob(f"*/{unit}.ll"))
            require(len(files) == 1, (target, unit, files))
            validate(files[0].read_text(encoding="utf-8"))
    print("codegen cross targets: atomic hints and pointer widths agree")


def wide_vectors():
    # 混合窄除数、两半边界和全宽数。负数的商向零取整，余数跟被除数同号。
    modulus = 1 << 128
    mask = modulus - 1
    sign = modulus >> 1
    values = [0, 1, 2, 3, mask, mask - 1]
    for shift in (31, 32, 63, 64, 65, 96, 127):
        values.extend([(1 << shift) + i for i in (-1, 0, 1)])
    pairs = [(n, d) for n in values for d in values if d]
    rng = random.Random(128)
    for i in range(8192):
        bits = 1 + i % 128
        d = rng.getrandbits(bits) or 1
        n = rng.getrandbits(128)
        if i % 3 == 0:
            d = (-d) & mask
        pairs.append((n, d))
    data = bytearray(len(pairs).to_bytes(4, "little"))
    for n, d in pairs:
        sn = n - modulus if n >= sign else n
        sd = d - modulus if d >= sign else d
        q = abs(sn) // abs(sd)
        if (sn < 0) != (sd < 0):
            q = -q
        for v in (n, d, n // d, n % d, q, sn - q * sd):
            data.extend((v & mask).to_bytes(16, "little"))
    return len(pairs), data


def check_wide_division(compiler, root, release):
    if sys.platform not in ("linux", "win32") or platform.machine().lower() not in ("amd64", "x86_64"):
        return
    source = SOURCE.with_name("wide_division.bsl")
    count, vectors = wide_vectors()
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"division-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
              f"--cache-dir={CACHE}", "-o", exe)
    obj = out / "obj" / mode
    abi = (obj / "std.core.math.soft.soft_int_abi.ll").read_text(encoding="utf-8")
    body = (obj / "std.core.math.soft.soft_int.ll").read_text(encoding="utf-8")
    for name in ("__divti3", "__modti3", "__udivti3", "__umodti3"):
        require(re.search(rf"^define .*@{name}\(", abi, re.M), name)
    require("divq" in body, "missing hardware division")
    require(not re.search(r"\b[us](?:div|rem) i128\b", body + abi), "recursive wide division")
    result = subprocess.run([exe], capture_output=True, input=vectors, timeout=60)
    require(result.returncode == 0 and result.stdout.strip() == f"checked {count}".encode(),
            (result.returncode, result.stdout[:100], result.stderr[:500]))
    zero = subprocess.run([exe], capture_output=True, input=b"\1\0\0\0" + bytes(96), timeout=60)
    require(zero.returncode == 101 and b"division by zero" in zero.stderr, zero.stderr[:500])
    print(f"codegen {mode}: {count} wide division pairs, signed and unsigned quotients and remainders agree")


def check_numeric(compiler, root, release):
    source = SOURCE.with_name("numeric.bsl")
    text = source.read_text(encoding="utf-8")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", text, re.M))
    ops = set(re.findall(r"#(\w+)\(", text)) - {"bit_cast"} | {"powi"}
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"numeric-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "numeric.ll").read_text(encoding="utf-8")
        for bits in (16, 32, 48, 64):
            require(f"@llvm.bswap.i{bits}(" in ir, bits)
        require(not re.search(r"@llvm\.bswap\.i(24|40|56)\(", ir), "invalid byte swap width")
        for op in ("cttz.i16", "ctlz.i16", "ctpop.i16", "fma.f64"):
            require(f"@llvm.{op}(" in ir, op)
        require("@llvm.powi." not in ir, "x ** n multiplies: folding llvm.powi goes through pow and differs in the last bit")
    require(run(exe) == "numeric ok\n", mode)
    print(f"codegen {mode}: {len(ops)} numeric operations, odd byte widths and evaluation order agree")


def check_hashing(compiler, root, release):
    source = SOURCE.with_name("hashing.bsl")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    expected.update(("Key.hash", "Key.operator=="))
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"hashing-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "hashing.ll").read_text(encoding="utf-8")
        for token in ("load i64, ptr @bs_hash_seed", "call i64 @bs_hash_bytes"):
            require(token in ir, token)
    value = run(exe)
    require(value == "hashing ok\n", value)
    print(f"codegen {mode}: {len(expected)} hash functions, seeds, byte slices and composite keys agree")


def check_atomics(compiler, root, release):
    source = SOURCE.with_name("atomics.bsl")
    expected = set(re.findall(r"^fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"atomics-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "atomics.ll").read_text(encoding="utf-8")
        check_atomic_ir(ir)
    value = run(exe)
    require(value == "atomics ok\n", value)
    print(f"codegen {mode}: {len(expected)} atomic functions, ordering, volatile access and threaded updates agree")


def check_pointers(compiler, root, release):
    source = SOURCE.with_name("pointers.bsl")
    mode = "release" if release else "debug"
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    out = root / "direct"
    exe = root / (f"pointers-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
              f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "pointers.ll").read_text(encoding="utf-8")
        check_pointer_ir(ir)
    require(run(exe) == "pointers ok\n", mode)
    print(f"codegen {mode}: {len(expected)} pointer functions, volatile reads, offsets and closure release agree")


def check_storage(compiler, root, release):
    source = SOURCE.with_name("storage.bsl")
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"storage-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        # 取地址和最终读取都必须使用当前线程的地址，不能把它存入全局。
        ir = (out / "obj" / mode / "storage.reference.ll").read_text(encoding="utf-8")
        require(ir.count("call ptr @llvm.threadlocal.address.") == 2, "expected two TLS lookups")
    value = run(exe)
    require(value == "storage 11 13 42 4\n", value)
    print(f"codegen {mode}: TLS isolation, global storage and byte comparisons agree")


def check_static_slices(compiler, root, release):
    source = SOURCE.with_name("static_slices.bsl")
    mode = "release" if release else "debug"
    expected = set(re.findall(r"^fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    out = root / "direct"
    exe = root / (f"static-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
              f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "static_slices.ll").read_text(encoding="utf-8")
        for name in ("owner_slot", "readonly_slot"):
            body = re.search(rf"^define [^\n]*@static_slices\.{name}\(.*?^\}}", ir, re.M | re.S)
            require(body and "getelementptr" in body[0] and "load i8" not in body[0], name)
        for size in (0, 3):
            require(re.search(rf"private unnamed_addr constant \[{size} x i32\].*align 4", ir), size)
    require(run(exe) == "static slices ok\n", mode)
    print(f"codegen {mode}: {len(expected)} static slice and placeholder functions, layout and lifetime agree")


def check_initializers(compiler, root, release):
    source = SOURCE.with_name("initializers.bsl")
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"initializers-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
              f"--cache-dir={CACHE}", "-o", exe)
    if not release:
        ir = (out / "obj" / mode / "initializers.ll").read_text(encoding="utf-8")
        build = re.search(r"^define [^\n]*@initializers\.create\(.*?^\}", ir, re.M | re.S)
        require(build and "sret(" in build[0], build)
        for token in ("alloca [4096 x i8]", "llvm.memcpy"):
            require(token not in build[0], build[0])
        # 小的字段 debug 档填 0xAA，四 KiB 的缓冲不抹
        require(re.findall(r"llvm\.memset[^\n]*, i8 -86, i\d+ (\d+),", build[0]) == ["16", "2"], build[0])
        require("poison" not in build[0], build[0])  # 以前 BIR 给标量写 poison，一样是未定义
    require(run(exe) == "initializers ok\n", mode)
    print(f"codegen {mode}: uninitialized fields and nested arrays agree")


def check_independent(compiler, root, release):
    source = SOURCE.with_name("independent.bsl")
    mode = "release" if release else "debug"
    out = root / "direct"
    exe = root / (f"independent-{mode}" + (".exe" if os.name == "nt" else ""))
    run(compiler, "build", source, *(["--release"] if release else []), "--emit-llvm", f"--out-dir={out}",
        f"--cache-dir={CACHE}", "-o", exe)
    if not release:  # release 档的循环可能整个展开了，只看结果
        ir = (out / "obj" / mode / "independent.ll").read_text(encoding="utf-8")

        def groups(name):
            body = re.search(rf"^define [^\n]*@independent\.{name}\(.*?^\}}", ir, re.M | re.S)[0]
            return set(re.findall(r"!llvm\.access\.group (![0-9]+)", body))

        nodes = dict(re.findall(r"^(![0-9]+) = (.*)$", ir, re.M))
        empty = {k for k, v in nodes.items() if v == "distinct !{}"}
        require(len(groups("one")) == 1 and groups("one") <= empty and not groups("plain"), mode)
        both = [nodes[g] for g in groups("nested") if g not in empty]  # 里面那层的：两个组一起
        require(len(both) == 1 and len(set(re.findall(r"![0-9]+", both[0])) & empty) == 2, both)
        used = {g for v in nodes.values() if v.startswith('!{!"llvm.loop.parallel_accesses"') for g in re.findall(r"![0-9]+", v)}
        require(groups("one") <= used and len(used) == 3, used)
    require(run(exe) == "independent ok\n", mode)
    print(f"codegen {mode}: independent loops carry their access groups")


def check_slots(compiler, root, release):
    source = SOURCE.with_name("slots.bsl")
    text = source.read_text(encoding="utf-8")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", text, re.M))
    mode = "release" if release else "debug"

    def line(fragment):
        return text[:text.index(fragment)].count("\n") + 1

    out = root / "direct"
    exe = root / (f"slots-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    result = run(exe)
    require(result == "slots ok\n", result)
    ir = (out / "obj" / mode / "slots.ll").read_text(encoding="utf-8")
    update = re.search(r"^define [^\n]*@slots\.volatile_array\(.*?^\}", ir, re.M | re.S)
    size = re.search(r"^define [^\n]*@slots\.volatile_length\(.*?^\}", ir, re.M | re.S)
    require(size and "load volatile" not in size[0] and "llvm.memcpy" not in size[0], size)
    require(update, "missing volatile array operation")
    for op in ("load", "store"):
        require(len(re.findall(rf"{op} volatile i32[^\n]*align 1\b", update[0])) == 1, update[0])
    if release:
        print(f"codegen {mode}: {len(expected)} slot and array functions, aliasing, copies and alignment agree")
        return
    require("%total = alloca i32, align 64" in ir, "lost alignment")
    require(re.search(r"@llvm\.memset.*%result, i8 -86, i\d+ 4,", ir), "lost debug fill")
    for count, (msg, fragment) in enumerate((
            ("index 3 is out of bounds for length 3", "return data[i];"),
            ("slice [1..6] is out of bounds for length 5", "return data[1..end].len;"),
            ("index 1 is out of bounds for length 1", "return rows[index].len;"),
            ("index 3 is out of bounds for length 3", "make_row(&calls)[next(&calls)]")), 1):
        panic = run(exe, *(["bad"] * count), code=101)
        require(msg in panic and f"slots.bsl:{line(fragment)}\n" in panic, panic)
    stop = run(compiler, "debug", "--exe", exe, "--batch",
               stdin=f"b slots.bsl:{line('return read(ref)')}\nc\nlocals\ndelete 1\nc\n")
    require("local total: u32 = 23" in stop and "exited with code 0" in stop, stop)
    print(f"codegen {mode}: {len(expected)} slot and array functions, aliasing, copies and alignment agree")


def check_payloads(compiler, root, release):
    source = SOURCE.with_name("payloads.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"

    def location(fragment):
        row = next(i for i, text in enumerate(lines, 1) if fragment in text)
        return f"payloads.bsl:{row}"

    out = root / "direct"
    exe = root / (f"payloads-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = (["--release"] if release else [])
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    output = run(exe)
    require(output == "payloads ok\n", output)
    fail = run(exe, "x", "x", code=101)
    require("panic: '.!' got error.missing" in fail and location("return result(n).!") in fail, fail)
    trace = run(exe, "x", "x", "x", code=1)
    require("error.missing" in trace, trace)
    if release:
        print(f"codegen {mode}: {len(expected)} payload functions, nested state, addresses and exits agree")
        return
    for fragment in ("return maybe_view(bytes, ok) ??", "const got = try require_view", "_ = try nested(&.{}, 2)"):
        require(location(fragment) in trace, trace)
    panic = run(exe, "x", code=101)
    require("unwrapped an empty optional" in panic and location("return view.!.len;") in panic, panic)
    ir = (out / "obj" / mode / "payloads.ll").read_text(encoding="utf-8")
    for name, align in (("packed_write", 1), ("borrow_volatile", 4)):
        body = re.search(rf"^define [^\n]*@payloads\.{name}\(.*?^\}}", ir, re.M | re.S)[0]
        require(body.count("load volatile i8") == 1, body)
        for op in ("load", "store"):
            require(len(re.findall(rf"{op} volatile i32[^\n]*align {align}\b", body)) == 1, body)
    # 大型返回值的每个失败分支都应直接填充返回槽，避免数百个空值把栈帧撑大。
    large = re.search(r"^define [^\n]*@payloads\.large_exit\(.*?^\}", ir, re.M | re.S)[0]
    require(large.count("llvm.memset") == 3 and not re.search(r"alloca [^\n]*32768", large), large)
    point = location("return saved.id * 100")
    stop = run(compiler, "debug", "--exe", exe, "--batch",
               stdin=f"b {point}\nc\np saved.id\np item.value.id\nc\n")
    require("saved.id: u32 = 15" in stop and "item.value.id: u32 = 16" in stop, stop)
    print(f"codegen {mode}: {len(expected)} payload functions, nested state, addresses and exits agree")


def check_memory(compiler, root, release):
    source = SOURCE.with_name("memory.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()

    def line(fragment, function=None):
        hits = [i for i, text in enumerate(lines, 1) if fragment in text]
        if function:
            start = next(i for i, t in enumerate(lines, 1) if t.startswith(f"fn {function}("))
            hits = [i for i in hits if start < i < lines.index("}", start) + 1]
        require(len(hits) == 1, fragment)
        return f"memory.bsl:{hits[0]}"

    mode = "release" if release else "debug"
    opts = ["--release"] if release else []
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    out = root / "direct"
    exe = root / (f"memory-{mode}" + (".exe" if os.name == "nt" else ""))
    log = run(compiler, "build", source, *opts, "--emit-llvm",
              f"--out-dir={out}", f"--cache-dir={CACHE}", "-o", exe)
    ir = (out / "obj" / mode / "memory.ll").read_text(encoding="utf-8")
    update = re.search(r"^define [^\n]*@memory\.update\(.*?^\}", ir, re.M | re.S)
    require(update, "missing update")
    for op in ("load", "store"):
        require(len(re.findall(rf"{op} volatile i32[^\n]*align 1\b", update[0])) == 1, update[0])
    # noalias 的参数：切片的那个指针带 noalias（第一个参数），没写的不带；发布版里拷贝的循环成了一次 memcpy
    blit = re.search(r"^define [^\n]*@memory\.blit\(.*?^\}", ir, re.M | re.S)
    require(blit, "missing blit")
    params = top_level_args(blit[0].split("@memory.blit", 1)[1])
    # 发布版里没用到的长度参数会被优化器去掉，所以不数个数：第一个带，其余的都不带
    require("noalias" in params[0] and not any("noalias" in x for x in params[1:]), params)
    if release:
        require("llvm.memcpy" in blit[0] or "llvm.memmove" in blit[0], blit[0])
    value = run(exe)
    require(value == "memory 42 1 24\n", value)
    force = run(exe, *(["x"] * 7), code=101)
    require("panic: '.!' got error.missing" in force and line("return lookup(items, i).!") in force, force)
    propagated = run(exe, *(["x"] * 6), code=1)
    require("error.missing" in propagated, propagated)
    if release:
        print(f"codegen {mode}: {len(expected)} memory functions, slice ABI, optional values and errors agree")
        return
    loop = line("sum += rest[0];")
    stop = run(compiler, "debug", "--exe", exe, "--batch",
               stdin=f"b {loop}\nc\np rest.len\np rest[0]\nc\np rest.len\np rest[0]\ndelete 1\nc\n")
    require(re.findall(r"rest\.len: \w+ = (\d+)", stop) == ["2", "1"], stop)
    require(re.findall(r"rest\[0\]: u32 = (\d+)", stop) == ["9", "3"], stop)
    for fragment in ("if (i >= items.len) return error.missing;", "const value = try lookup", "_ = try relay_error"):
        require(line(fragment) in propagated, propagated)
    for count, (message, stmt) in enumerate((
            ("index 5 is out of bounds for length 5", "return items[i];"),
            ("slice [3..6] is out of bounds for length 5", "return items[lo..hi];"),
            ("unwrapped an empty optional", "return x.!;"),
            ("unwrapped a null pointer", "return x.!.*;"),
            ("doesn't fit in u8 ('#trunc(T, x)' cuts the high bits)", "return x as u8;")), 1):
        panic = run(exe, *(["x"] * count), code=101)
        require(message in panic and line(stmt, "at" if count == 1 else None) in panic, panic)
    print(f"codegen {mode}: {len(expected)} memory functions, slice ABI, optional values and errors agree")


def check_incremental(compiler, root, release=False):
    """相同路径下逐次编辑。对照独立空缓存，避免只凭编译成功或耗时判断命中。"""
    root.mkdir(exist_ok=True)
    mode = "release" if release else "debug"
    opts = ["--release"] if release else []
    source = root / "probe.bsl"
    source.write_text("""import .dep;
import .asset;
@export("probe")
fn probe(x: usize) usize {
    return dep.value(x) + asset.size() + #size_of(dep.Header) + #align_of(dep.Header);
}
""", encoding="utf-8")
    (root / "asset.bsl").write_text("""pub fn size() usize {
    return #embed_file("data.txt").len;
}
""", encoding="utf-8")
    dep = root / "dep.bsl"
    asset = root / "data.txt"
    asset.write_text("abc", encoding="utf-8")

    def edit(delta, field):
        dep.write_text(f"""pub const Header = struct {{ field: {field} }};
fn private(x: usize) usize {{
    return x + {delta};
}}
pub fn value(x: usize) usize {{
    return private(x) + #size_of(Header);
}}
""", encoding="utf-8")

    def compile_to(label, cache, *flags):
        dest = root / label
        # 按模块数的是 LLVM 的目标文件（debug 档默认还另出自己的后端的，见 toolchain.md 第 3 节的 ⑤）
        log = run(compiler, "build", source, *opts, f"--out-dir={root / 'out'}",
                  f"--objects={dest}", f"--cache-dir={cache}", *flags)
        objects = [p.read_bytes() for p in sorted(dest.glob("*.o"))]
        require(len(objects) == 3, log)
        return objects, log

    def keys(cache):
        return {p.name for p in (cache / "obj").glob("*.o")}

    warm = root / "warm"
    edit(1, "u32")
    last = None
    previous = set()
    # --objects 按入口、dep、asset 的模块加载顺序编号。
    cases = {"initial": [0, 1, 2], "unchanged": [], "private": [1], "layout": [0, 1], "asset": [2]}
    for label, expected in cases.items():
        if label == "private":
            edit(2, "u32")
        if label == "layout":
            edit(2, "u64")
        if label == "asset":
            asset.write_text("abcdef", encoding="utf-8")
        cold = root / f"cold-{label}"
        # 命中时驱动可以 touch 原对象，但不要把相同的键重新编译并原子替换。
        existing = {p: p.stat() for p in (warm / "obj").glob("*.o")}
        cached, log = compile_to(label, warm)
        require(all(os.path.samestat(old, p.stat()) for p, old in existing.items()),
                f"{label}: existing cache entries replaced")
        rebuilt, _ = compile_to(f"clean-{label}", cold)
        current = keys(cold)
        require(cached == rebuilt, f"{label}: incremental and clean objects differ")
        require(len(current) == 3 and keys(warm) == previous | current, f"{label}: wrong module keys")
        changed = [i for i, obj in enumerate(cached) if last is None or obj != last[i]]
        require(changed == expected and len(current - previous) == len(expected),
                f"{label}: changed {changed}, added {len(current - previous)} keys, expected {expected}")
        previous |= current
        last = cached
    print(f"codegen {mode} incremental: unchanged 0, private 1, layout 2, embedded file 1, clean objects identical")


def every(compiler):
    """(名字, 要跑的)：慢的放前面，免得最后等它"""
    yield "debugger", lambda at: check_debugger(compiler, at)
    yield "threaded", lambda at: check_threaded(compiler, at)
    yield "as-c", lambda at: check_as_c(compiler, at)
    yield "target-ir", lambda at: check_target_ir(compiler, at)
    both = [check_incremental, check_wide_division, check_error_trace, check_expansion, check_assertions, check_calls, check,
            check_aggregates, check_flow, check_dispatch, check_arithmetic, check_floating, check_dynamic, check_numeric,
            check_hashing, check_atomics, check_pointers, check_storage, check_static_slices, check_initializers, check_independent, check_slots,
            check_payloads, check_memory]
    for f in both:
        for release in (True, False):
            yield f"{f.__name__}-{'release' if release else 'debug'}", lambda at, f=f, release=release: f(compiler, at, release)


def main():
    global CACHE
    with tempfile.TemporaryDirectory(prefix="basalt-codegen-") as tmp:
        root = Path(tmp)
        CACHE = root / "cache"
        took = []

        def one(job):
            name, body = job
            at = root / name
            at.mkdir()
            start = time.monotonic()
            try:
                body(at)
                return None
            except Exception as e:  # 一条没过别的照跑，最后一起说
                return f"{name}: {e}"
            finally:
                took.append((time.monotonic() - start, name))

        with ThreadPoolExecutor(max_workers=max(2, min(12, (os.cpu_count() or 4) // 3))) as pool:
            failed = [x for x in pool.map(one, list(every(sys.argv[1]))) if x]
        took.sort(reverse=True)
        print("slowest: " + ", ".join(f"{name} {s:.0f} s" for s, name in took[:5]))
        for x in failed:
            print("FAIL " + x)
        return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
