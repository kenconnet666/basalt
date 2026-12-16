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

ROOT = Path(__file__).resolve().parents[1]
PROGRAM = """import std.io;
import std.thread;
import std.core.time;

var hooks: u32 = 0;

pub fn on_reload() void {
    _ = #atomic_rmw(&hooks, .add, 1, .release);
}

fn value() u32 { return 100; }

pub fn main() void {
    var last: u32 = 0;
    var changes: u32 = 0;
    for i in [0..30000) {
        if (i % 100 == 0 and io.exists(io.blocking(), "stop")) return;
        const v = value();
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
    lines = queue.Queue()
    log = []
    child = subprocess.Popen([compiler, "run", src.name, "--hot", "--out-dir=out"],
                             cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def read():
        for raw in child.stdout:
            lines.put((time.monotonic(), raw.decode(errors="replace").strip()))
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

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    try:
        expect("seen 100 1")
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
        # 已经打过补丁时再存相同内容，不能第二次触发 on_reload。
        time.sleep(0.25)
        src.write_text(update(901) + "\n", encoding="utf-8")
        expect("no code changed")
        time.sleep(0.25)
        lib = root / "sub" / "data.bsl"
        lib.parent.mkdir()
        lib.write_text("pub fn number() u32 { return 902; }\n", encoding="utf-8")
        with src.open("w", encoding="utf-8") as out:
            out.write("import .sub.data;\n")
            out.flush()
            time.sleep(0.004)
            out.write(PROGRAM.replace("return 100;", "return data.number();"))
        expect(f"seen 902 {count+2}")
        time.sleep(0.25)
        lib.write_text("pub fn number() u32 { return 999; }\n", encoding="utf-8")
        expect(f"seen 999 {count+3}")
        if child.wait(timeout=6) != 0:
            raise RuntimeError(f"exit code {child.returncode}")
        print("hot: edits, recovery, replacement, imported file, reload count and exit ok")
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
        reader.join(timeout=2)
        child.stdout.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("--samples", type=int, default=0)
    args = parser.parse_args()
    if not 0 <= args.samples <= 30:
        parser.error("samples must be in [0, 30]")
    with tempfile.TemporaryDirectory(prefix="basalt-hot-") as tmp:
        exercise(args.compiler.resolve(), Path(tmp), args.samples)


if __name__ == "__main__":
    main()
