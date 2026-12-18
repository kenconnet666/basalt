"""隔离安装目录，检查每条命令实际要求的组件。只使用临时目录，不移动用户工具链。"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def check(core, root):
    windows = os.name == "nt"
    exe = root / ("basalt-core.exe" if windows else "basalt-core")
    shutil.copy2(core, exe)
    if windows:
        # 正式的编译器预载 mimalloc。这个阶段不能带入 basalt.dll、LLVM 或 libclang。
        for name in ("mimalloc.dll", "mimalloc-redirect.dll"):
            shutil.copy2(core.parent / name, root / name)

    repo = Path(__file__).resolve().parents[2]
    env = os.environ.copy()
    for key in list(env):
        if key.startswith(("BASALT_", "ANDROID_NDK_", "DYLD_", "LD_")):
            del env[key]
    for key in ("USERPROFILE", "LOCALAPPDATA", "APPDATA", "HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"):
        env[key] = str(root)
    env.update(BASALT_HOME=str(root), BASALT_STD=str(repo / "std" / "core"),
               BASALT_TOOLCHAIN_DIR=str(root / "empty"), BASALT_CACHE=str(root / "cache"),
               BASALT_DAEMON="0", PATH=str(Path(os.environ["SystemRoot"]) / "System32") if windows else "/usr/bin:/bin")

    def run(*args, expected=0, contains="", stdin="", changes=None):
        result = subprocess.run([exe, *args], cwd=root, env={**env, **(changes or {})},
                                capture_output=True, text=True, encoding="utf-8", errors="replace",
                                input=stdin, timeout=90)
        combined = result.stdout + result.stderr
        if result.returncode != expected or contains not in combined:
            raise RuntimeError(f"{args} exited {result.returncode}, expected {expected} and {contains!r}\n{combined[:2000]}")
        return result.stdout

    def source(path, text):
        (root / path).write_bytes(text.encode("utf-8"))

    source("simple.bsl", "pub fn main() void {}\n")
    source("api.bsl", "extern fn work(x: u32) u32;\nexport fn invoke(x: u32) u32 { return work(x); }\n")
    source("bad.bsl", "pub fn main() void { const x: u32 = false; _ = x; }\n")
    info = json.loads(run("env"))
    if "runtime" in info or "clang" in info or "lldb_formatters" in info:
        raise RuntimeError(f"unexpected installed components: {info}")
    if sys.platform != "darwin" and ("lldb" in info or "lldb_dap" in info):
        raise RuntimeError(f"unexpected debugger tools: {info}")
    run("check", "simple.bsl")
    run("fmt", "--check", "simple.bsl")
    run("check", "simple.bsl", "--time-trace", expected=1, contains="--time-trace needs LLVM")
    run("check", "api.bsl", "--deny-warnings")
    run("check", "simple.bsl", "--target=aarch64-android")
    run("check", "bad.bsl", expected=1, contains="S002")
    run("symbols", "api.bsl", contains="invoke")
    run("dump", "c-import", "api.bsl", contains="imports no C module")
    full = json.loads(subprocess.check_output([core, "env"], cwd=repo, text=True, encoding="utf-8"))
    # x86_64 的 Windows、Linux 上 debug 档由自己的后端和链接器编（toolchain.md 的 ⑦）：没有 clang、没有 LLVM 也编得出、跑得起来；
    # 别的目标链接要 clang、生成要 LLVM
    own = full["target"].startswith(("x86_64-w64-windows", "x86_64-linux"))
    if own:
        simple = root / ("simple-own.exe" if windows else "simple-own")
        run("build", "simple.bsl", "-o", str(simple))
        subprocess.run([simple], env=env, cwd=root, check=True, timeout=10)
    else:
        run("build", "simple.bsl", expected=1, contains="needs the clang toolchain")

    (root / "cheader").mkdir()
    source("cheader/package.jsonc", '{"name":"sample","c":{"modules":{"probe":{"headers":["probe.h"]}}}}')
    source("cheader/probe.h", "int from_header(int x);\n")
    source("cheader/main.bsl", "import probe;\npub fn main() void { _ = probe.from_header(1); }\n")
    # 常用声明子集自己读（cinterop/cdecl.bsl）：没有 libclang 也行
    run("check", "cheader/main.bsl")
    run("dump", "c-import", "cheader/main.bsl", contains="from_header")
    # static inline 要 C 包装：还要 libclang
    (root / "cinline").mkdir()
    source("cinline/package.jsonc", '{"name":"sample","c":{"modules":{"probe":{"headers":["probe.h"]}}}}')
    source("cinline/probe.h", "static inline int twice(int x) { return x * 2; }\n")
    source("cinline/main.bsl", "import probe;\npub fn main() void { _ = probe.twice(1); }\n")
    run("check", "cinline/main.bsl", expected=1, contains="C001")
    run("dump", "c-import", "cinline/main.bsl", expected=1, contains="reading C headers needs the clang toolchain")

    # 从实际安装中只恢复指定能力。原仓库的 runtime/ 不在临时安装目录及其祖先里。
    clang_root = Path(full["clang"]).resolve().parents[2]
    with_clang = {"BASALT_TOOLCHAIN_DIR": str(clang_root)}
    with_runtime = {"BASALT_HOME": str(repo)}
    if "clang" not in json.loads(run("env", changes=with_clang)):
        raise RuntimeError("clang discovery depends on runtime sources")
    if "runtime" not in json.loads(run("env", changes=with_runtime)):
        raise RuntimeError("runtime discovery depends on clang")
    # 运行时都在 std 里，不再要 runtime/：只有 clang 时缺的是生成代码要的 LLVM 库（这个临时安装里没有；自己的后端用不到）
    if not own:
        run("build", "simple.bsl", expected=1, contains="can't load LLVM", changes=with_clang)
    run("check", "cinline/main.bsl", "--target=aarch64-android", expected=1,
        contains="ANDROID_NDK_HOME", changes=with_clang)
    if sys.platform != "darwin" and "dap" not in info:
        raise RuntimeError("native DAP path is missing")
    if "dap" in info and sys.platform != "darwin":
        # 目标程序事先由完整工具链编译，调试时子进程只看到最小目录。
        target = root / ("example.exe" if windows else "example")
        subprocess.run([core, "build", repo / "tests/debug/hello.bsl", "-o", target,
                        f"--out-dir={root / 'compiled'}"], cwd=repo, check=True, timeout=120, capture_output=True)
        run("debug", "--batch", "--exe", target, stdin="b add\nc\np b\ndelete 1\nc\n",
            contains="param b: i32 = 0")

    # 加回 LLVM 后可以生成目标文件，不需要 clang 可执行文件和 C 运行时源码。
    if windows:
        # 和 CMakeLists.txt 的部署清单一致。读头的 libclang.dll 单独从 SDK 载入。
        libs = ["libLLVM-23.dll", "libc++.dll", "libunwind.dll", "basalt.dll"]
    else:
        libs = ["libbasalt.dylib" if sys.platform == "darwin" else "libbasalt.so"]
    for name in libs:
        shutil.copy2(core.parent / name, root / name)
    run("build", "simple.bsl", "--objects=objects")
    empty_ir = run("dump", "llvm", "simple.bsl", contains="define ")
    if "__udivti3.impl" in empty_ir:
        raise RuntimeError("empty program pulled in wide division")
    if full["target"].startswith(("x86_64-w64-windows", "x86_64-linux")):
        # 只有泛型实例的复合赋值需要宽除法，源码不出现 u128。此时尚无 clang 或 C 运行时。
        source("wide.bsl", """const Word = #Int(.unsigned, 128);
fn quotient(x: $T, d: T) T {
    var value = x;
    value /= d;
    return value;
}
pub fn main() void {
    if (quotient(100 as Word, 3) != 33) unreachable;
}
""")
        run("dump", "llvm", "wide.bsl", contains="__udivti3.impl")
        # 最终的辅助定义由宿主提供，供别的程序链接的库不带这一组导出。
        source("library.bsl", "export fn divide(x: u128, y: u128) u128 { return x / y; }\n")
        run("build", "library.bsl", "--objects=library-objects", "--emit-llvm", "--out-dir=library-out")
        parts = list((root / "library-out").rglob("*.ll"))
        if not parts:
            raise RuntimeError("missing IR for the object library")
        if any("__udivti3.impl" in p.read_text(encoding="utf-8") for p in parts):
            raise RuntimeError("object library exported the host division runtime")
    # 声明和调用点都应保留实际可读大小，不能对不透明指针或零大小值承诺零字节。
    source("attr_test.bsl", """const Empty = struct {};
@inline(.never)
fn use_ptr(raw: *anyopaque, item: *const u32, empty: Empty) u32 {
    _ = raw;
    _ = empty;
    return item.*;
}

pub fn main() void {
    var n: u32 = 1;
    _ = use_ptr(&n, &n, .{});
}
""")
    ir = run("dump", "llvm", "attr_test.bsl", contains="define ")
    sites = [line for line in ir.splitlines() if "@attr_test.use_ptr(" in line]
    if len(sites) != 2 or any(line.count("dereferenceable(4)") != 1 for line in sites) or "dereferenceable(0)" in ir:
        raise RuntimeError(f"unexpected pointer attributes: {sites}")
    if not any((root / "objects").glob("*.o")):
        raise RuntimeError("missing objects")
    run("dump", "c-import", "cheader/main.bsl", contains="from_header", changes=with_clang)
    if sys.platform == "linux" and Path("/usr/lib/x86_64-linux-musl/libc.a").is_file():
        # 直接 build 没有 run / test 子进程的 BASALT_LIB，仍应使用这次构建选定的 clang。
        run("build", "simple.bsl", "--target=x86_64-linux-musl", "-o", "simple-musl",
            changes={**with_clang, **with_runtime})
        subprocess.run([root / "simple-musl"], env=env, cwd=root, check=True, timeout=10)
    print("components: isolated check, symbols, C imports and object generation passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="basalt-components-") as temp:
        check(Path(sys.argv[1]).resolve(), Path(temp))
