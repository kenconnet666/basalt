"""同一份 HIR 经原路径与 BIR 生成程序，比较指令语义、实际结果和溢出位置。"""
import os
import platform
import random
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
                "unsigned_checked", "unsigned_sat", "accumulate", "early", "product", "main"}
    require(set(functions) == expected and len(functions) == len(expected), output)
    for needle in ("mul.plain ", "bir fn integers.main -> anyerror!void",
                   "add.plain ", "add.wrap ", "add.sat ", "add.checked ", "branch ", "jump "):
        require(needle in output, output)
    return output[output.index("bir fn integers."):output.index("bir fn integers.main ")]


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
    print(f"BIR {mode}: 11 functions, 129 loop cases, direct and BIR outputs agree")
    return diagnostic


def check_dynamic(compiler, root, release):
    source = SOURCE.with_name("dynamic.bsl")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    expected.update(("Up.read", "Up.add", "Down.read", "Down.add", "Down.twice",
                     "Counter.twice(dynamic.Up)", "increment.fn", "captured.lambda", "uncaptured.lambda", "via_lambda.lambda"))
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"dynamic-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = {re.sub(r"\.l\d+$", ".lambda", name)
                         for name in re.findall(r"^bir fn dynamic\.(\S+) ->", log, re.M)}
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in ("iface %", "method %", "invoke %", "closure dynamic.captured.l",
                          "closure dynamic.increment.fn", "closure dynamic.via_lambda.l"):
                require(" = " + token in log, token)
        if not release:
            ir = (out / "obj" / mode / "dynamic.ll").read_text(encoding="utf-8")
            for name in (r"increment\.fn", r"uncaptured\.l\d+"):
                # 调用时传 null 的隐藏上下文不能承诺非空或可解引用。
                decl = re.search(rf"^define [^\n]*@dynamic\.{name}\(([^,]+),", ir, re.M)
                require(decl and "nonnull" not in decl[1] and "dereferenceable" not in decl[1], name)
            captured = re.search(r"^define [^\n]*@dynamic\.captured\.l\d+\(([^,]+),", ir, re.M)
            require(captured and "nonnull" in captured[1], "captured context lost its pointer attributes")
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
                     f"--cache-dir={root / 'cache'}", "-o", probe)
        if bir:
            for token in ("bir fn paired_resources.allocations ->", "bir fn paired_resources.files ->",
                          "std.core.mem.Allocator.for(paired_resources.Budget)", "bir fn std.core.mem.with_arena ->"):
                require(token in report, token)
        output = run(probe)
        require(output == "resources ok\n", output)
    print(f"BIR {mode}: {len(expected)} interface and closure functions, receivers and captures agree")


def check_calls(compiler, root, release):
    source = SOURCE.parent / "calls" / "main.bsl"
    mode = "release" if release else "debug"
    opts = ["--release"] if release else []
    results = []
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"calls-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        cmd = [compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe]
        if bir:
            cmd.append("--bir")
        log = run(*cmd)
        if bir:
            for name in ("narrow", "across", "roundtrip", "logic", "choose", "loop",
                         "plus(i8)", "plus(u32)", "plus(i32)"):
                require(f"bir fn bir_calls.main.{name} ->" in log, name)
            for token in ("bir fn bir_calls.main.through_global -> u32", "global @shared_number",
                          "bir fn bir_apply -> i8", "call %0(", "fn_ref bir_calls.main.narrow",
                          "call through_c(", "bir fn bir_tail -> []u32", "call through_view(",
                          "bir fn bir_calls.main.view -> []u32", "call mathx.uses_geo(", "bir fn mathx.value ->",
                          "bir fn mathx.uses_geo ->", "call geo.area(", "bir fn geo.area -> u32"):
                require(token in log, token)
            # 各模块的日志由主线程按固定次序汇总，不能被其他模块插到半行中间。
            require(log == run(*cmd, "--jobs=1"), "parallel and serial BIR output differs")
        results.append(run(exe))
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
    require(results == ["calls 42 -91\n"] * 2, results)
    print(f"BIR {mode}: packages, generic functions, C callbacks and short-circuit evaluation agree")


def check_aggregates(compiler, root, release):
    mode = "release" if release else "debug"
    for source, expected in ((SOURCE.with_name("aggregates.bsl"), "aggregates ok\n"),
                             (SOURCE.parents[1] / "cases/run/ordinary_results.bsl", "values 7 8 9 10\n"),
                             (SOURCE.parents[1] / "cases/run/marked_catch.bsl", "catch 42 7 0 1 2 3 4 5\n"),
                             (SOURCE.parents[1] / "cases/run/error_enum.bsl", "ready missing timeout none ok\n")):
        lines = source.read_text(encoding="utf-8").splitlines()
        functions = set(re.findall(r"^fn (\w+)\(", "\n".join(lines), re.M))
        functions.add("main")
        for bir in (False, True):
            out = root / ("bir" if bir else "direct")
            exe = root / (f"{source.stem}-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
            opts = (["--release"] if release else []) + (["--bir"] if bir else [])
            log = run(compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
            if bir:
                found = set(re.findall(rf"^bir fn {source.stem}\.(\w+)(?:\(| )", log, re.M))
                if source.stem == "error_enum":
                    require(" = enum_view " in log and " = enum_name " in log, "enum error operations")
                require(found == functions, f"{mode}: {source.name} missing {functions - found}, extra {found - functions}")
                tokens = [" = variant ", " = tag %", " = project %"]
                if source.stem != "marked_catch":
                    tokens.extend([" = record(", " = field %"])
                for token in tokens:
                    require(token in log, token)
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
        print(f"BIR {mode}: {len(functions)} {source.stem} functions, tags, payloads and returns agree")


def check_error_trace(compiler, root, release):
    source = SOURCE.parents[1] / "cases/run/error_trace.bsl"
    mode = "release" if release else "debug"
    exe = root / (f"error-trace-{mode}" + (".exe" if os.name == "nt" else ""))
    opts = ["--release"] if release else []
    log = run(compiler, "build", source, *opts, "--bir", f"--out-dir={root / 'bir'}",
              f"--cache-dir={root / 'cache'}", "-o", exe)
    for name in ("read_item", "forward_item"):
        require(f"bir fn error_trace.{name} ->" in log, name)
    require(run(exe) == "trace ok\n", "error trace")

    def check_chain(chain, frames, error_name="unavailable", origin=()):
        for bir in (False, True):
            route = "bir" if bir else "direct"
            dest = root / (f"{chain.stem}-{mode}-{route}" + (".exe" if os.name == "nt" else ""))
            log = run(compiler, "build", chain, *opts, *(["--bir"] if bir else []),
                      f"--out-dir={root / route}", f"--cache-dir={root / 'cache'}", "-o", dest)
            if bir:
                for _, name in frames:
                    require(f"bir fn {chain.stem}.{name} ->" in log, name)
            output = run(dest, code=1)
            lines = output.splitlines()
            expected = [] if release else [*origin, *(f"{chain.name}:{number}  {name}" for number, name in frames)]
            require(len(lines) == 1 + len(expected) and lines[0] == f"error.{error_name}", output)
            for line, suffix in zip(lines[1:], expected):
                require(line.endswith(suffix), output)

    check_chain(source.with_name("error_chain.bsl"),
                [(10, "allocate"), (14, "load"), (18, "dispatch"), (23, "main")])
    check_chain(SOURCE.with_name("error_callback.bsl"),
                [(6, "allocate"), (21, "serve.l1"), (10, "run"), (21, "serve"), (26, "main")])
    mem = SOURCE.parents[2] / "std/core/mem/index.bsl"
    allocation = "if (p == null) return error.out_of_memory;"
    mem_lines = mem.read_text(encoding="utf-8").splitlines()
    start = next(i for i, text in enumerate(mem_lines) if text.startswith("pub fn create("))
    line = next(i for i, text in enumerate(mem_lines[start:], start + 1) if allocation in text)
    check_chain(SOURCE.with_name("error_allocation.bsl"),
                [(7, "setup"), (13, "serve"), (19, "main")], "out_of_memory",
                (f"index.bsl:{line}  create(Arena)",))
    print(f"BIR {mode}: marked errors, callbacks, allocation failure and forwarding agree")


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
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"expansion-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
                  f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            require("bir fn expansion.expanded -> u32" in log, log[:900])
            body = log.split("bir fn expansion.expanded -> u32", 1)[1].split("\nbir fn ", 1)[0]
            for name in ("pass_parts", "sum_parts"):
                require(len(re.findall(rf"inline \d+ parent \d+ {name} @", body)) == 2, body)
        require(run(exe) == "expansion ok\n", mode)
        if release:
            continue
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
        require(re.search(rf"#0 sum_parts .*reference\.bsl:{stop_at} \[inlined\]\n"
                          rf"#1 pass_parts .*reference\.bsl:{inner} \[inlined\]\n"
                          rf"#2 expansion\.expanded .*expansion\.bsl:{sites[0]}\b", nested), nested)
        require(nested.count("local seed: u32 = 11") == 2 and "param seed: u32 = 10" in nested, nested)
        require("local first:" not in nested and "local a:" not in nested, nested)
        require(any(f"local sum: u32 = {a}\n" in nested and f"local value: u32 = {b}\n" in nested
                    for a, b in ((11, 2), (13, 0))), nested)
        require("local a: u32 = 14" in resumed and "local b: u32 = 20" in resumed
                and "[inlined]" not in resumed and "local sum:" not in resumed, resumed)
        if bir:
            stop = run(compiler, "debug", "--exe", exe, "--batch",
                       stdin=f"b reference.bsl:{init}\nc\nlocals\ndelete 1\nc\n")
            require(f"reference.bsl:{init}\n" in stop and "local sum:" in stop and "local value:" not in stop, stop)
    print(f"BIR {mode}: nested expansions, argument order, early exit and scope restoration agree")


def check_selfhost(compiler, root):
    # 用测试构建覆盖编译器自身和验证器的负例。标准库仍有汇编、向量等单独跟进的回退。
    source = SOURCE.parents[2] / "selfhost" / "main.bsl"
    exe = root / ("selfhost-tests.exe" if os.name == "nt" else "selfhost-tests")
    log = run(compiler, "build", source, "--test", "--bir", f"--out-dir={root / 'selfhost'}",
              f"--cache-dir={root / 'cache'}", "-o", exe)
    fallback = re.findall(r"^llvm fn basalt_selfhost\.(.+)$", log, re.M)
    require(not fallback, f"selfhost fell back to direct code generation: {fallback[:12]}")
    selected = re.findall(r"^bir fn basalt_selfhost\.(.*?) -> ", log, re.M)
    for key in ("main.main", "bir.lower.lower", "bir.verify.verify", "codegen.bir.generate", "commands.rewrite.fmt_cmd"):
        require(key in selected, f"selfhost BIR log missing {key}")
    tests = run(exe, "BIR")
    require(re.search(r"^[1-9]\d* passed, 0 failed", tests, re.M), tests[-500:])
    print(f"BIR selfhost: {len(selected)} compiler functions, no fallback, verifier tests passed")


def check_debugger(compiler, root):
    if sys.platform not in ("linux", "win32") or platform.machine().lower() not in ("amd64", "x86_64"):
        return
    # 调试器测试程序调试自身。优化档覆盖只有一条行记录的函数和按地址切换的位置列表。
    exe = root / ("diag-tests.exe" if os.name == "nt" else "diag-tests")
    source = SOURCE.parents[2] / "std" / "diag"
    log = run(compiler, "build", source, "--test", "--release", "--bir",
              f"--out-dir={root / 'diag'}", f"--cache-dir={root / 'cache'}", "-o", exe)
    for key in ("debuggee_marker", "debuggee_two", "debuggee_three", "debuggee_thread"):
        require(f"bir fn std.diag.debugger.{key} ->" in log, f"debug target {key} fell back")
    # Windows 上程序参数受系统代码页影响，直接跑诊断包并核对两个目标测试确实执行。
    tests = run(exe, "--test-threads=1")
    require("ok   调试器：观察点" in tests and "ok   调试器命令行" in tests, tests[-800:])
    print("BIR release: function and line breakpoints, locals, threads and watchpoints passed")


def check_assertions(compiler, root, release):
    mode = "release" if release else "debug"
    for name in ("expect_runtime", "power_assert"):
        source = SOURCE.parent.parent / "cases" / "run" / (name + ".bsl")
        lines = source.read_text(encoding="utf-8").splitlines()
        expected = [line.removeprefix("// #output: ") for line in lines if line.startswith("// #output: ")]
        testing = name == "power_assert"
        for bir in (False, True):
            exe = root / (f"{name}-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
            opts = (["--release"] if release else []) + (["--bir"] if bir else []) + (["--test"] if testing else [])
            log = run(compiler, "build", source, *opts, f"--out-dir={root / 'out'}", f"--cache-dir={root / 'cache'}", "-o", exe)
            if bir:
                require(f"llvm fn {name}." not in log, f"{name}: fallback")
                if testing:
                    require(len(re.findall(r"^bir fn power_assert\.test\.", log, re.M)) == 3, "missing assertion tests")
                else:
                    require("bir fn expect_runtime.main ->" in log, "missing assertion entry")
                    for kind in ("plain", "i64_", "u64_", "f64_", "bool_", "str", "error_", "ptr", "error_union", "marked_error"):
                        require(f"assertion.{kind} %" in log, kind)
            output = run(exe, "--test-threads=1", code=1) if testing else run(exe)
            for text in expected:
                require(text in output, (text, output[:1200]))
            for row, line in enumerate(lines, 1):
                if "failed(#expect" in line or (testing and "#expect(" in line and not line.startswith("//")):
                    require(f"{name}.bsl:{row}: #expect" in output, (row, output[:1200]))
            if not bir:
                baseline = output
            else:
                require(output == baseline, f"{name} {mode}: assertion diagnostics differ\n{output[:1200]}")
    print(f"BIR {mode}: assertions, marked errors, short circuit and source locations agree")


def check_flow(compiler, root, release):
    source = SOURCE.with_name("flow.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"
    body = next(i for i, text in enumerate(lines, 1) if "sum += item;" in text)
    after = next(i for i, text in enumerate(lines, 1) if "return sum + n;" in text)
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"flow-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn flow\.(\w+) ", log, re.M))
            require(functions == expected, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            paired = log.split("bir fn flow.paired ", 1)[1].split("\nbir fn ", 1)[0]
            require((" = same_len " in paired) == (not release), paired)
            stop_if = log.split("bir fn flow.stop_if ", 1)[1].split("\nbir fn ", 1)[0]
            require("  panic %" in stop_if and "  trap " in stop_if, stop_if)
            choose = log.split("bir fn flow.choose_exit ", 1)[1].split("\nbir fn ", 1)[0]
            require("noreturn call flow.exit_code(" in choose and "noreturn call %" in choose, choose)
        value = run(exe)
        require(value == "flow ok\n", value)
        for count, code in ((4, 37), (5, 38)):
            run(exe, *(["x"] * count), code=code)
        stop_line = next(i for i, text in enumerate(lines, 1) if "#panic(message)" in text)
        panic = run(exe, "x", "x", code=101)
        require("explicit panic" in panic and f"flow.bsl:{stop_line}" in panic, panic)
        if release:
            require(run(exe, "x") == value, "length check survived in release")
            continue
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
    print(f"BIR {mode}: {len(expected)} flow functions, labeled exits, step and scope agree")


def check_dispatch(compiler, root, release):
    source = SOURCE.with_name("dispatch.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"

    def line(fragment):
        return next(i for i, text in enumerate(lines, 1) if fragment in text)

    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"dispatch-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn dispatch\.(\w+) ", log, re.M))
            require(functions == expected, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in ("enum_cast ", "enum_name ", "case -1000...-50", "case error.absent error.busy",
                          "case 7 9", " likely", " unlikely", "missing_case"):
                require(token in log, token)
        result = run(exe)
        require(result == "dispatch ok\n", result)
        if release:
            continue
        ir = (out / "obj" / mode / "dispatch.ll").read_text(encoding="utf-8")
        fn = re.search(r"^define [^\n]*@dispatch\.range\(.*?^\}", ir, re.M | re.S)
        require(fn and all(op in fn[0] for op in ("switch i32", "icmp sge", "icmp sle", "!prof")), "range IR")
        if bir:
            require(fn[0].count("phi i32") == 2, fn[0])
        for count, (fragment, reason) in enumerate((
                ("return n as Unsigned;", "the integer is not a value of the enum"),
                ("return n as Signed;", "the integer is not a value of the enum"),
                ("return switch (k)", "switch got a value it doesn't handle")), 1):
            panic = run(exe, *(["x"] * count), code=101)
            require(reason in panic and f"dispatch.bsl:{line(fragment)}\n" in panic, panic)
        row = line("return a + b;")
        stop = run(compiler, "debug", "--exe", exe, "--batch",
                   stdin=f"b dispatch.bsl:{row}\nc\nlocals\ndelete 1\nc\n")
        for token in (f"dispatch.bsl:{row}", "local a: i32 = 40", "local b: i32 = 2", "exited with code 0"):
            require(token in stop, stop)
    print(f"BIR {mode}: {len(expected)} dispatch functions, signed ranges and 256 byte values agree")


def check_floating(compiler, root, release):
    source = SOURCE.with_name("floating.bsl")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"floating-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        ir = (out / "obj" / mode / "floating.ll").read_text(encoding="utf-8")
        if bir:
            functions = set(re.findall(r"^bir fn floating\.(\w+) ", log, re.M))
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in ("int_to_float", "float_to_int_sat", "float_resize", "float 0x3c01",
                          "bit_cast", "bool_to_int", "fast add.plain", "fast div"):
                require(f" = {token} " in log, token)
            if 'target triple = "x86_64-' in ir:
                for bits in ("3ffbcccccccccccccccd", "3ffb999999999999999999999999999a"):
                    require(" = float 0x" + bits + " " in log, bits)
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
    print(f"BIR {mode}: {len(expected)} floating functions, comparisons, saturation and modes agree")


def check_arithmetic(compiler, root, release):
    source = SOURCE.with_name("arithmetic.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"arithmetic-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn arithmetic\.(\w+) ", log, re.M))
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in ("sub.wrap", "sub.sat", "sub.checked", "mul.wrap", "mul.sat", "mul.checked",
                          "div", "rem", "shl", "shr", "shl.sat", "pow", "neg", "neg_wrap", "bnot", "bxor"):
                require(f" = {token} " in log, token)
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
    print(f"BIR {mode}: {len(expected)} arithmetic functions and boundary checks agree")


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
            log = run(compiler, "build", SOURCE.with_name(f"{unit}.bsl"), "--bir", "--emit-llvm",
                      f"--target={target}", f"--out-dir={out}", f"--objects={out / 'objects'}",
                      f"--cache-dir={root / 'cache'}")
            entry = "weak_increment" if unit == "atomics" else "round_trip"
            require(f"bir fn {unit}.{entry} ->" in log, f"{target}: missing {entry}")
            files = list((out / "obj").glob(f"*/{unit}.ll"))
            require(len(files) == 1, (target, unit, files))
            validate(files[0].read_text(encoding="utf-8"))
    print("BIR cross targets: atomic hints and pointer widths agree")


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
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"division-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
                  f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            for name in ("wide_division.check", "__udivti3", "__umodti3", "__divti3", "__modti3"):
                require(f"bir fn {name} ->" in log, f"{mode}: missing wide function {name}")
        obj = out / "obj" / mode
        abi = (obj / "std.core.math.soft_int_abi.ll").read_text(encoding="utf-8")
        body = (obj / "std.core.math.soft_int.ll").read_text(encoding="utf-8")
        for name in ("__divti3", "__modti3", "__udivti3", "__umodti3"):
            require(re.search(rf"^define .*@{name}\(", abi, re.M), name)
        require("divq" in body, "missing hardware division")
        require(not re.search(r"\b[us](?:div|rem) i128\b", body + abi), "recursive wide division")
        result = subprocess.run([exe], capture_output=True, input=vectors, timeout=60)
        require(result.returncode == 0 and result.stdout.strip() == f"checked {count}".encode(),
                (result.returncode, result.stdout[:100], result.stderr[:500]))
        zero = subprocess.run([exe], capture_output=True, input=b"\1\0\0\0" + bytes(96), timeout=60)
        require(zero.returncode == 101 and b"division by zero" in zero.stderr, zero.stderr[:500])
    print(f"BIR {mode}: {count} wide division pairs, signed and unsigned quotients and remainders agree")


def check_numeric(compiler, root, release):
    source = SOURCE.with_name("numeric.bsl")
    text = source.read_text(encoding="utf-8")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", text, re.M))
    ops = set(re.findall(r"#(\w+)\(", text)) - {"bit_cast"} | {"powi"}
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"numeric-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn numeric\.(\w+) ", log, re.M))
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            actual = set(re.findall(r" = numeric\.(\w+)\(", log))
            require(not ops - actual, f"{mode}: missing {ops - actual}")
        if not release:
            ir = (out / "obj" / mode / "numeric.ll").read_text(encoding="utf-8")
            for bits in (16, 32, 48, 64):
                require(f"@llvm.bswap.i{bits}(" in ir, bits)
            require(not re.search(r"@llvm\.bswap\.i(24|40|56)\(", ir), "invalid byte swap width")
            for op in ("cttz.i16", "ctlz.i16", "ctpop.i16", "powi.f64.i32", "fma.f64"):
                require(f"@llvm.{op}(" in ir, op)
        require(run(exe) == "numeric ok\n", mode)
    print(f"BIR {mode}: {len(ops)} numeric operations, odd byte widths and evaluation order agree")


def check_hashing(compiler, root, release):
    source = SOURCE.with_name("hashing.bsl")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    expected.update(("Key.hash", "Key.operator=="))
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"hashing-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn hashing\.(\S+) ->", log, re.M))
            require(not expected - functions, f"{mode}: missing {expected - functions}")
            for op in ("hash.u64_ ", "hash.f64_ ", "hash.bytes ", "hash.mix ", "error_number "):
                require(op in log, op)
            for method in ("get", "put", "grow", "find"):
                prefix = "bir fn std.core.collections.hash_map.HashMap(hashing.Key, u32)."
                require(prefix + method + " ->" in log, method)
        if not release:
            ir = (out / "obj" / mode / "hashing.ll").read_text(encoding="utf-8")
            for token in ("load i64, ptr @bs_hash_seed", "call i64 @bs_hash_bytes"):
                require(token in ir, token)
        value = run(exe)
        require(value == "hashing ok\n", value)
    print(f"BIR {mode}: {len(expected)} hash functions, seeds, byte slices and composite keys agree")


def check_atomics(compiler, root, release):
    source = SOURCE.with_name("atomics.bsl")
    expected = set(re.findall(r"^fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"atomics-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn atomics\.(\w+) ->", log, re.M))
            require(not expected - functions, f"{mode}: missing {expected - functions}")
            require(re.search(r"^bir fn std\.thread\.thread\.spawn\(.* -> \S*!Thread\(void\)$", log, re.M),
                    "spawn with a void result did not use BIR")
            for op in ("atomic.load.acquire", "atomic.store.release", "atomic.rmw.add.relaxed",
                       "atomic.cmpxchg.weak.release.relaxed", "atomic.spin_hint()", "atomic.fence.seq_cst()"):
                require(op in log, op)
        if not release:
            ir = (out / "obj" / mode / "atomics.ll").read_text(encoding="utf-8")
            check_atomic_ir(ir)
        value = run(exe)
        require(value == "atomics ok\n", value)
    print(f"BIR {mode}: {len(expected)} atomic functions, ordering, volatile access and threaded updates agree")


def check_pointers(compiler, root, release):
    source = SOURCE.with_name("pointers.bsl")
    mode = "release" if release else "debug"
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"pointers-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
                  f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn pointers\.(\w+) ->", log, re.M))
            require(functions == expected, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in (" = ptr_cast ", " = const_cast ", " = int_from_ptr ", " = ptr_from_int ",
                          " = offset ", " = closure_ctx ", "closure pointers.boxed."):
                require(token in log, token)
        if not release:
            ir = (out / "obj" / mode / "pointers.ll").read_text(encoding="utf-8")
            check_pointer_ir(ir)
        require(run(exe) == "pointers ok\n", mode)
    print(f"BIR {mode}: {len(expected)} pointer functions, volatile reads, offsets and closure release agree")


def check_storage(compiler, root, release):
    source = SOURCE.with_name("storage.bsl")
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"storage-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            for name in ("main", "worker", "matches", "remember", "from_import", "reference.bump"):
                require(f"bir fn storage.{name} ->" in log, name)
            for token in ("tls @storage.reference.serial", "global @storage.reference.shared_value",
                          "global @storage.totals.1", "bytes 5 0x4100e99baa", "bytes 5 0x4100e586b0"):
                require(token in log, token)
        if not release:
            # 取地址和最终读取都必须使用当前线程的地址，不能把它存入全局。
            ir = (out / "obj" / mode / "storage.reference.ll").read_text(encoding="utf-8")
            require(ir.count("call ptr @llvm.threadlocal.address.") == 2, "expected two TLS lookups")
        value = run(exe)
        require(value == "storage 11 13 42 4\n", value)
    print(f"BIR {mode}: TLS isolation, global storage and byte comparisons agree")


def check_static_slices(compiler, root, release):
    source = SOURCE.with_name("static_slices.bsl")
    mode = "release" if release else "debug"
    expected = set(re.findall(r"^fn (\w+)\(", source.read_text(encoding="utf-8"), re.M))
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"static-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
                  f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn static_slices\.(\w+) ->", log, re.M))
            require(not expected - functions, f"missing {expected - functions}")
            for token in ("[]u32 = static_slice [0]u32", "[]const u32 = static_slice [3]u32",
                          "static_slice [2]Pair", "static_slice [3]Item", "void = unit"):
                require(token in log, token)
            writable = log.split("bir fn static_slices.writable ", 1)[1].split("\nbir fn ", 1)[0]
            require(" = static_slice " not in writable and " = slot " in writable, writable)
        if not release:
            ir = (out / "obj" / mode / "static_slices.ll").read_text(encoding="utf-8")
            for name in ("owner_slot", "readonly_slot"):
                body = re.search(rf"^define [^\n]*@static_slices\.{name}\(.*?^\}}", ir, re.M | re.S)
                require(body and "getelementptr" in body[0] and "load i8" not in body[0], name)
            for size in (0, 3):
                require(re.search(rf"private unnamed_addr constant \[{size} x i32\].*align 4", ir), size)
        require(run(exe) == "static slices ok\n", mode)
    print(f"BIR {mode}: {len(expected)} static slice and placeholder functions, layout and lifetime agree")


def check_initializers(compiler, root, release):
    source = SOURCE.with_name("initializers.bsl")
    mode = "release" if release else "debug"
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"initializers-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm", f"--out-dir={out}",
                  f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            for name in ("create", "rows", "consume", "main"):
                require(f"bir fn initializers.{name} ->" in log, name)
            for typ in ("[4096]u8", "[]const u8", "u16", "[2]u8"):
                require(f"{typ} = uninitialized" in log, typ)
        if not release:
            ir = (out / "obj" / mode / "initializers.ll").read_text(encoding="utf-8")
            build = re.search(r"^define [^\n]*@initializers\.create\(.*?^\}", ir, re.M | re.S)
            require(build and "sret(" in build[0], build)
            for token in ("alloca [4096 x i8]", "llvm.memcpy", "llvm.memset"):
                require(token not in build[0], build[0])
            require(re.search(r"store i(?:32|64) poison", build[0]), build[0])
            for token in ("store ptr poison", "store i16 poison"):
                require(token in build[0], build[0])
        require(run(exe) == "initializers ok\n", mode)
    print(f"BIR {mode}: uninitialized fields and nested arrays agree")


def check_slots(compiler, root, release):
    source = SOURCE.with_name("slots.bsl")
    text = source.read_text(encoding="utf-8")
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", text, re.M))
    mode = "release" if release else "debug"

    def line(fragment):
        return text[:text.index(fragment)].count("\n") + 1

    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"slots-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn slots\.(\w+) ", log, re.M))
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in ("slot total align 64", "slot input param const", "slot offset const",
                          "slot result, undefined", "array_view ", "address array ", "address slot ", "array_len ", "array_item "):
                require(token in log, token)
            loop = log.split("bir fn slots.iterations ", 1)[1].split("bir fn ", 1)[0]
            require("slot counter," in loop and "bind sum," in loop and "slot sum," not in loop, loop)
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
            continue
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
    print(f"BIR {mode}: {len(expected)} slot and array functions, aliasing, copies and alignment agree")


def check_payloads(compiler, root, release):
    source = SOURCE.with_name("payloads.bsl")
    lines = source.read_text(encoding="utf-8").splitlines()
    expected = set(re.findall(r"^(?:pub )?fn (\w+)\(", "\n".join(lines), re.M))
    mode = "release" if release else "debug"

    def location(fragment):
        row = next(i for i, text in enumerate(lines, 1) if fragment in text)
        return f"payloads.bsl:{row}"

    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"payloads-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        opts = (["--release"] if release else []) + (["--bir"] if bir else [])
        log = run(compiler, "build", source, *opts, "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn payloads\.(\w+) ", log, re.M))
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in ("address optional", "address variant", "has_at", "assume_zero_end", "freeze",
                          "widen_error", "success", "failure", "unwrap", "payload"):
                require(f" = {token} " in log, token)
        output = run(exe)
        require(output == "payloads ok\n", output)
        fail = run(exe, "x", "x", code=101)
        require("panic: '.!' got error.missing" in fail and location("return result(n).!") in fail, fail)
        trace = run(exe, "x", "x", "x", code=1)
        require("error.missing" in trace, trace)
        if release:
            continue
        for fragment in ("return maybe_view(bytes, ok) orelse", "const got = try require_view", "_ = try nested(&.{}, 2)"):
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
    print(f"BIR {mode}: {len(expected)} payload functions, nested state, addresses and exits agree")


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
    for bir in (False, True):
        out = root / ("bir" if bir else "direct")
        exe = root / (f"memory-{mode}-{int(bir)}" + (".exe" if os.name == "nt" else ""))
        log = run(compiler, "build", source, *opts, *(["--bir"] if bir else []), "--emit-llvm",
                  f"--out-dir={out}", f"--cache-dir={root / 'cache'}", "-o", exe)
        if bir:
            functions = set(re.findall(r"^bir fn memory\.(\w+) ", log, re.M))
            require(expected == functions, f"{mode}: missing {expected - functions}, extra {functions - expected}")
            for token in (" checked const", " volatile", "  ret @", "panic_error ", "unwrap ", "is_error "):
                require(token in log, token)
        ir = (out / "obj" / mode / "memory.ll").read_text(encoding="utf-8")
        update = re.search(r"^define [^\n]*@memory\.update\(.*?^\}", ir, re.M | re.S)
        require(update, "missing update")
        for op in ("load", "store"):
            require(len(re.findall(rf"{op} volatile i32[^\n]*align 1\b", update[0])) == 1, update[0])
        value = run(exe)
        require(value == "memory 42 1 24\n", value)
        force = run(exe, *(["x"] * 7), code=101)
        require("panic: '.!' got error.missing" in force and line("return lookup(items, i).!") in force, force)
        propagated = run(exe, *(["x"] * 6), code=1)
        require("error.missing" in propagated, propagated)
        if release:
            continue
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
                ("integer cast doesn't fit", "return x as u8;")), 1):
            panic = run(exe, *(["x"] * count), code=101)
            require(message in panic and line(stmt, "at" if count == 1 else None) in panic, panic)
    print(f"BIR {mode}: {len(expected)} memory functions, slice ABI, optional values and errors agree")


def check_incremental(compiler, root, release=False):
    """相同路径下逐次编辑。对照独立空缓存，避免只凭编译成功或耗时判断命中。"""
    root.mkdir()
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
        cached, log = compile_to(label, warm, "--bir")
        require(all(os.path.samestat(old, p.stat()) for p, old in existing.items()),
                f"{label}: existing cache entries replaced")
        rebuilt, _ = compile_to(f"clean-{label}", cold, "--bir")
        current = keys(cold)
        for token in ("bir fn probe ->", "bir fn probe.dep.private", "bir fn probe.dep.value",
                      "bir fn probe.asset.size", "size_of ", "align_of "):
            require(token in log, log)
        require(cached == rebuilt, f"{label}: incremental and clean objects differ")
        require(len(current) == 3 and keys(warm) == previous | current, f"{label}: wrong module keys")
        changed = [i for i, obj in enumerate(cached) if last is None or obj != last[i]]
        require(changed == expected and len(current - previous) == len(expected),
                f"{label}: changed {changed}, added {len(current - previous)} keys, expected {expected}")
        previous |= current
        last = cached
    compile_to("baseline", warm)
    require(len(keys(warm) - previous) == 3, "BIR and direct cache keys overlap")
    print(f"BIR {mode} incremental: unchanged 0, private 1, layout 2, embedded file 1, clean objects identical")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="basalt-bir-") as tmp:
        debug = check(sys.argv[1], Path(tmp), False)
        release = check(sys.argv[1], Path(tmp), True)
        require(debug == release, "BIR changed with optimization level")
        check_target_ir(sys.argv[1], Path(tmp) / "cross")
        check_selfhost(sys.argv[1], Path(tmp))
        check_debugger(sys.argv[1], Path(tmp))
        for optimized in (False, True):
            check_aggregates(sys.argv[1], Path(tmp), optimized)
            check_error_trace(sys.argv[1], Path(tmp), optimized)
            check_expansion(sys.argv[1], Path(tmp), optimized)
            check_assertions(sys.argv[1], Path(tmp), optimized)
            check_flow(sys.argv[1], Path(tmp), optimized)
            check_dispatch(sys.argv[1], Path(tmp), optimized)
            check_arithmetic(sys.argv[1], Path(tmp), optimized)
            check_floating(sys.argv[1], Path(tmp), optimized)
            check_dynamic(sys.argv[1], Path(tmp), optimized)
            check_calls(sys.argv[1], Path(tmp), optimized)
            check_numeric(sys.argv[1], Path(tmp), optimized)
            check_wide_division(sys.argv[1], Path(tmp), optimized)
            check_hashing(sys.argv[1], Path(tmp), optimized)
            check_atomics(sys.argv[1], Path(tmp), optimized)
            check_pointers(sys.argv[1], Path(tmp), optimized)
            check_storage(sys.argv[1], Path(tmp), optimized)
            check_static_slices(sys.argv[1], Path(tmp), optimized)
            check_initializers(sys.argv[1], Path(tmp), optimized)
            check_slots(sys.argv[1], Path(tmp), optimized)
            check_payloads(sys.argv[1], Path(tmp), optimized)
            check_memory(sys.argv[1], Path(tmp), optimized)
            check_incremental(sys.argv[1], Path(tmp) / f"incremental-{optimized}", optimized)
