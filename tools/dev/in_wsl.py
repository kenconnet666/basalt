"""在 WSL 里跑一个给 Linux 编的程序：test-cases --target=i686-linux "--runner=python tools/dev/in_wsl.py"，退出码、输出照原样交回。
标准库的测试一样：basalt test std/io --target=x86_64-linux "--runner=…"（别用 WSL 里装着的旧编译器编新的标准库）。
32 位的排法和 64 位不一样（i686 的 u64 只按 4 字节对齐），只查不跑看不出来（r729：一条用例写死了 16，CI 上才红）。

跑的是自己拷的一份：程序在 Windows 的盘上、WSL 经 9p 一页页地读，正跑着时另一次构建把它换掉，读进来的就一半旧一半新——
段错误（退出码 11），一个字都不留（2027-01-01 三个构建同时跑，42 次里崩 5 次）。"""
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

program = pathlib.Path(sys.argv[1]).resolve()
os.environ["WSLENV"] = ":".join(filter(None, [os.environ.get("WSLENV"), "BASALT_NO_URING"]))  # 换事件循环的后端也带进去
inside = lambda p: "/mnt/" + p.drive[0].lower() + p.as_posix()[2:]
with tempfile.TemporaryDirectory(prefix="basalt-wsl-", ignore_cleanup_errors=True) as own:
    mine = pathlib.Path(shutil.copy2(program, pathlib.Path(own).resolve() / program.name))
    code = subprocess.run(["wsl", "-d", "Debian", "--cd", inside(pathlib.Path.cwd()), "--exec", inside(mine), *sys.argv[2:]]).returncode
sys.exit(code)
