"""独立自举（toolchain.md 的 ⑦）：没有 clang、没有 LLVM、没有 basalt.dll 的环境里，拿给定的编译器（种子）编 selfhost（debug 档，自己的后端和链接器）出第一级，
第一级按 release 档（--backend=x64）编出第二级，第二级、第三级再各编一遍：第三级和第四级逐字节一样，第四级编得出、跑得起程序。
用法：python tools/check/bootstrap.py <种子编译器（basalt-core）> [仓库的根]（build.ps1 -Test 里跑；Linux 上编译器要动态链 glibc，等自己的链接器做了动态链接再加进 build.sh）"""
import os, shutil, subprocess, sys, tempfile, time, hashlib
from pathlib import Path

def main():
    seed = Path(sys.argv[1]).resolve()
    repo = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else Path(__file__).resolve().parents[2]
    windows = os.name == "nt"
    ext = ".exe" if windows else ""
    with tempfile.TemporaryDirectory(prefix="basalt-bootstrap-") as tmp:
        root = Path(tmp)
        exe = root / ("seed" + ext)
        shutil.copy2(seed, exe)
        if windows:  # 正式的编译器预载 mimalloc；basalt.dll、LLVM 不带
            for name in ("mimalloc.dll", "mimalloc-redirect.dll"):
                if (seed.parent / name).exists():
                    shutil.copy2(seed.parent / name, root / name)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("BASALT_", "DYLD_", "LD_"))}
        for key in ("USERPROFILE", "LOCALAPPDATA", "APPDATA", "HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"):
            env[key] = str(root)
        env.update(BASALT_HOME=str(repo), BASALT_TOOLCHAIN_DIR=str(root / "empty"), BASALT_CACHE=str(root / "cache"),
                   BASALT_DAEMON="0", PATH=str(Path(os.environ["SystemRoot"]) / "System32") if windows else "/usr/bin:/bin")

        # 每一级都编到同一个目录、同一个名字（PDB 的路径、按它算的 GUID 在产物里：名字不同就不会逐字节一样），编完拷出来
        def build(compiler, out, *extra):
            t0 = time.time()
            made = root / "work" / ("basalt-core" + ext)
            r = subprocess.run([compiler, "build", "selfhost/main.bsl", f"--out-dir={root / 'work'}", "-o", str(made), *extra],
                               cwd=repo, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=900)
            if r.returncode != 0:
                raise SystemExit(f"{compiler.name} {' '.join(extra)} -> {out.name} failed ({r.returncode}):\n{(r.stdout + r.stderr)[-3000:]}")
            shutil.copy2(made, out)
            print(f"{out.name}: {time.time() - t0:.1f} s, {out.stat().st_size / 1e6:.1f} MB")
            return out

        s1 = build(exe, root / ("stage1" + ext))
        s2 = build(s1, root / ("stage2" + ext), "--release", "--backend=x64")
        s3 = build(s2, root / ("stage3" + ext), "--release", "--backend=x64")
        s4 = build(s3, root / ("stage4" + ext), "--release", "--backend=x64")
        h3 = hashlib.sha256(s3.read_bytes()).hexdigest()
        h4 = hashlib.sha256(s4.read_bytes()).hexdigest()
        print(f"stage3 {h3[:16]}  stage4 {h4[:16]}  same: {h3 == h4}")
        hello = root / "hello.bsl"
        hello.write_text('import std.io;\npub fn main() void { io.println("bootstrapped"); }\n', encoding="utf-8")
        prog = root / ("hello" + ext)
        r = subprocess.run([s4, "build", str(hello), "-o", str(prog)], cwd=root, env=env, capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"stage4 can't build a program:\n{r.stdout}{r.stderr}")
        out = subprocess.run([prog], env=env, capture_output=True, text=True, timeout=30).stdout.strip()
        print(f"stage4's program: {out}")
        if h3 != h4 or out != "bootstrapped":
            raise SystemExit(1)

main()
