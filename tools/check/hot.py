"""验证 run --hot 真实进程的连续存盘、错误恢复和退出。耗时只记录，不作为通过门槛。"""
import argparse
import os
from pathlib import Path
import queue
import statistics
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
PROGRAM = """import std.io;
import std.thread;
import std.core.time;

var hooks: u32 = 0;

pub fn on_reload() void {
    _ = #atomic_rmw(&hooks, .add, 1, .release);
}

fn value() u32 { return 100; }
fn extra() u32 { return 0; }

pub fn main() void {
    var last: u32 = 0;
    var changes: u32 = 0;
    for i in [0..30000) {
        if (i % 100 == 0 and io.exists(io.blocking(), "stop")) return;
        const v = value() + extra();
        if (v != last) {
            changes += 1;
            io.println($"seen {v} {changes}");
            io.stdout().flush() catch return;
            last = v;
            if (v == 999) {
                // 入口更新以后，回调可能还在另一个线程上运行。
                for _ in [0..400) {
                    if (#atomic_load(&hooks, .acquire) >= changes - 1) break;
                    thread.sleep(time.Duration.from_ms(5));
                }
                if (#atomic_load(&hooks, .acquire) != changes - 1) #panic("unexpected reload count");
                return;
            }
        }
        thread.sleep(time.Duration.from_ms(5));
    }
}
"""


def exercise(compiler, root, samples):
    src = root / "live.bsl"
    src.write_text(PROGRAM, encoding="utf-8")
    env = dict(os.environ, BASALT_HOME=str(ROOT), BASALT_STD=str(ROOT / "std/core"))
    invalid = root / "bad_reload.bsl"
    invalid.write_text("pub fn on_reload(n: u32) void { _ = n; }\npub fn main() void {}\n", encoding="utf-8")
    bad_hook = subprocess.run([compiler, "run", invalid.name, "--hot", "--out-dir=out"],
                              cwd=root, env=env, capture_output=True, timeout=60)
    if not bad_hook.returncode or b"fn on_reload() void" not in bad_hook.stderr:
        raise RuntimeError(f"invalid reload callback accepted or wrong diagnostic: {bad_hook.stderr!r}")
    lines = queue.Queue()
    log = []
    child = subprocess.Popen([compiler, "run", src.name, "--hot", "--out-dir=out"],
                             cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    # 程序和编译器是两个进程。分开读取，避免同一行混入另一进程的分段输出。
    def read(stream):
        for raw in stream:
            lines.put((time.monotonic(), raw.decode(errors="replace").strip()))
        if stream is child.stdout:
            lines.put((time.monotonic(), None))

    def expect(fragment):
        end = time.monotonic() + 60
        while True:
            when, line = lines.get(timeout=max(0.01, end - time.monotonic()))
            if line is None:
                raise RuntimeError(f"early exit waiting for {fragment}")
            log.append(line)
            if line == fragment or (not fragment.startswith("seen ") and fragment in line):
                return when
            if line.startswith("seen ") or "didn't take the patch" in line or when >= end:
                raise RuntimeError(f"expected {fragment}, got {line}")

    def update(n):
        return PROGRAM.replace("return 100;", f"return {n};")

    def patch(number, action):
        path, = root.rglob(f"patch-{number}.txt")
        lines = path.read_text(encoding="utf-8").splitlines()
        actual = [line for line in lines if line.startswith(("fn ", "revert "))]
        if actual != [action] or any(line.startswith("dll ") for line in lines) != action.startswith("fn "):
            raise RuntimeError(f"unexpected patch {number}: {lines}")

    readers = [threading.Thread(target=read, args=(stream,), daemon=True)
               for stream in (child.stdout, child.stderr)]
    for reader in readers:
        reader.start()
    try:
        expect("seen 100 1")
        # 旧的 main 仍会调 value。即使位宽相同，返回类型变化也要拒绝。
        bad = update(900).replace("value() u32", "value() i32").replace("value() + extra()", "(value() as u32) + extra()")
        time.sleep(0.25)
        src.write_text(bad, encoding="utf-8")
        expect("changed the signature of live.value")
        time.sleep(0.25)
        src.write_text(PROGRAM, encoding="utf-8")
        expect("no code changed (inputs unchanged)")
        if list(root.rglob("patch-*.txt")):
            raise RuntimeError("rejected input published a patch")
        timings = []
        pauses = (0.36, 0.46, 0.52, 0.61, 0.38, 0.54, 0.68)
        for i in range(samples):
            time.sleep(pauses[i % len(pauses)])
            start = time.monotonic()
            src.write_text(update(101 + i), encoding="utf-8")
            timings.append((expect(f"seen {101+i} {2+i}") - start) * 1000)
        if timings:
            print(f"{samples} saves, median {statistics.median(timings):.1f} ms, "
                  f"range {min(timings):.1f}..{max(timings):.1f} ms", flush=True)

        # 保存失败以后恢复。空改动和编译错误均不应占用运行时请求序号。
        time.sleep(0.25)
        src.write_text("pub fn main( ", encoding="utf-8")
        expect("not patched")
        temp = root / "write.tmp"
        temp.write_text(PROGRAM + "\n", encoding="utf-8")
        temp.replace(src)
        if samples:
            expect(f"seen 100 {samples+2}")
            count = samples + 2
        else:
            expect("no code changed")
            count = 1

        if samples:
            time.sleep(0.25)
            src.write_text(PROGRAM, encoding="utf-8")
            expect("no code changed")

        # 文件原子替换、连续的两次写入，以及新增依赖的后续修改。
        time.sleep(0.25)
        temp.write_text(update(901), encoding="utf-8")
        temp.replace(src)
        expect(f"seen 901 {count+1}")
        patch(count, "fn live.value")
        # 源码完全相同时跳过生成，只有末尾空白变化时仍须比较指纹。两者都不应链接。
        for suffix, message in (("", "no code changed (inputs unchanged)"), ("\n", "no code changed")):
            time.sleep(0.25)
            src.write_text(update(901) + suffix, encoding="utf-8")
            expect(message)
            if list(root.rglob(f"patch-{count+1}.*")):
                raise RuntimeError("unchanged functions produced a patch")
        # 第二个入口改变时沿用第一个补丁。再让 value 调已经替换过的 extra，随后只还原 extra。
        time.sleep(0.25)
        src.write_text(update(901).replace("return 0;", "return 3;"), encoding="utf-8")
        expect(f"seen 904 {count+2}")
        patch(count+1, "fn live.extra")
        both = PROGRAM.replace("return 100;", "return 910 + extra();")
        time.sleep(0.25)
        src.write_text(both.replace("return 0;", "return 3;"), encoding="utf-8")
        expect(f"seen 916 {count+3}")
        patch(count+2, "fn live.value")
        time.sleep(0.25)
        src.write_text(both, encoding="utf-8")
        expect(f"seen 910 {count+4}")
        patch(count+3, "revert live.extra")
        time.sleep(0.25)
        lib = root / "sub" / "data.bsl"
        lib.parent.mkdir()
        asset = lib.with_name("seed.bin")
        asset.write_bytes(b"\x00\x00")
        number = 'pub fn number() u32 { return 902 + (#embed_file("seed.bin")[1] as u32); }\n'
        lib.write_text(number, encoding="utf-8")
        with src.open("w", encoding="utf-8") as out:
            out.write("import .sub.data;\n")
            out.flush()
            time.sleep(0.004)
            out.write(PROGRAM.replace("return 100;", "return data.number();"))
        expect(f"seen 902 {count+5}")
        time.sleep(0.25)
        # 新模块里的函数同样会被旧补丁引用，必须记住首次成功安装时的签名。
        lib.write_text("pub fn number() u8 { return 1; }\n", encoding="utf-8")
        expect("changed the signature of")
        time.sleep(0.25)
        lib.write_text(number, encoding="utf-8")
        expect("no code changed (inputs unchanged)")
        time.sleep(0.25)
        asset.write_bytes(b"\x00\x04")
        expect(f"seen 906 {count+6}")
        time.sleep(0.25)
        lib.write_text("pub fn number() u32 { return 999; }\n", encoding="utf-8")
        expect(f"seen 999 {count+7}")
        if child.wait(timeout=6) != 0:
            raise RuntimeError(f"exit code {child.returncode}")
        print("hot: signatures, incremental patches, recovery, imports, embedded bytes and reload count ok")
    except Exception:
        print("\n".join(log[-20:]))
        raise
    finally:
        if child.poll() is None:
            (root / "stop").touch()
            try:
                child.wait(timeout=5)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
        for reader in readers:
            reader.join(timeout=2)
        child.stdout.close()
        child.stderr.close()


TWIN = """import std.core.collections.{List};
import std.core.time;
import std.heap;
import std.io;
import std.thread;

const Piece = struct { n: [SIZE]u32 };

fn value() u32 {
    var xs = List(Piece).init(heap.gpa());
    defer xs.deinit();
    for i in [0 as u32..50) { xs.push(.{ .n = #splat([SIZE]u32, i) }); }
    var sum: u32 = 0;
    for *x in xs.items { for n in x.n { sum += n; } }
    return sum + 100;
}

pub fn main() void {
    var last: u32 = 0;
    for i in [0..30000) {
        if (i % 100 == 0 and io.exists(io.blocking(), "stop")) return;
        const v = value();
        if (v != last) { io.println($"NAME {v}"); io.stdout().flush() catch return; last = v; }
        thread.sleep(time.Duration.from_ms(5));
    }
}
"""


def twins(compiler, root, turns=6):
    """同一个包里两个程序同时热重载、同时改：标准库的同名模块（List 的实例不一样）各是各的，不互相盖（2027-01-02）"""
    (root / "package.jsonc").write_text('{ "name": "twins" }\n', encoding="utf-8")
    env = dict(os.environ, BASALT_HOME=str(ROOT), BASALT_STD=str(ROOT / "std/core"))
    both = []
    for name, size in (("one", 3), ("two", 40)):
        text = TWIN.replace("SIZE", str(size)).replace("NAME", name)
        path = root / f"{name}.bsl"
        path.write_text(text, encoding="utf-8")
        child = subprocess.Popen([compiler, "run", path.name, "--hot", "--out-dir=out"], cwd=root, env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        lines = queue.Queue()
        threading.Thread(target=lambda c=child, q=lines: [q.put(x.decode(errors="replace").strip()) for x in c.stdout] + [q.put(None)],
                         daemon=True).start()
        both.append((name, size, text, path, child, lines, []))

    def expect(one, n):
        name, size, _, _, _, lines, log = one
        want, end = f"{name} {1225 * size + n}", time.monotonic() + 60
        while True:
            line = lines.get(timeout=max(0.01, end - time.monotonic()))
            log.append(line)
            if line == want:
                return
            if line is None or line.startswith(name) or "didn't take the patch" in line or "error" in line:
                raise RuntimeError(f"{name}: expected {want!r}, got {log[-6:]}")

    try:
        for one in both:
            expect(one, 100)
        for turn in range(turns):
            time.sleep(0.4)
            for one in both:  # 紧挨着存
                one[3].write_text(one[2].replace("sum + 100", f"sum + {101 + turn}"), encoding="utf-8")
            for one in both:
                expect(one, 101 + turn)
        print(f"two at once, {turns} saves each", flush=True)
    finally:
        (root / "stop").write_text("", encoding="utf-8")
        for one in both:
            try:
                one[4].wait(timeout=10)
            except subprocess.TimeoutExpired:
                one[4].kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--samples", type=int, default=0)
    args = parser.parse_args()
    if not 0 <= args.samples <= 30:
        parser.error("samples must be in [0, 30]")
    with tempfile.TemporaryDirectory(prefix="basalt-hot-") as tmp:
        exercise(args.compiler.resolve(), Path(tmp), args.samples)
    with tempfile.TemporaryDirectory(prefix="basalt-hot-") as tmp:
        twins(args.compiler.resolve(), Path(tmp))


if __name__ == "__main__":
    main()
