"""在 WSL 里跑一个给 Linux 编的程序：test-cases --target=i686-linux "--runner=python tools/dev/in_wsl.py"，退出码、输出照原样交回。
标准库的测试一样：basalt test std/io --target=x86_64-linux "--runner=…"（别用 WSL 里装着的旧编译器编新的标准库）。
32 位的排法和 64 位不一样（i686 的 u64 只按 4 字节对齐），只查不跑看不出来（r729：一条用例写死了 16，CI 上才红）。"""
import os
import pathlib
import subprocess
import sys

program = pathlib.Path(sys.argv[1]).resolve()
os.environ["WSLENV"] = ":".join(filter(None, [os.environ.get("WSLENV"), "BASALT_NO_URING"]))  # 换事件循环的后端也带进去
inside = lambda p: "/mnt/" + p.drive[0].lower() + p.as_posix()[2:]
sys.exit(subprocess.run(["wsl", "-d", "Debian", "--cd", inside(pathlib.Path.cwd()), "--exec", inside(program), *sys.argv[2:]]).returncode)
