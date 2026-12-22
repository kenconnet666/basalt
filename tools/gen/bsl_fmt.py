"""生成器写完 .bsl 以后过一遍 basalt fmt：格式只在 selfhost/syntax/format.bsl 里定一份，生成器不用自己凑。"""
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]


def fmt(*paths):
    exe = next((p for p in (ROOT / 'build/win-debug/basalt-core.exe', ROOT / 'build/linux-debug/basalt-core') if p.exists()), None)
    if exe is None:
        sys.exit('no basalt built in this checkout: run build.ps1 first, then "basalt fmt" on ' + ', '.join(map(str, paths)))
    subprocess.run([str(exe), 'fmt', *map(str, paths)], check=True)
