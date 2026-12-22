"""生成器写完 .bsl 以后过一遍 basalt fmt：格式只在 selfhost/syntax/format.bsl 里定一份，生成器不用自己凑。"""
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]


def fmt(*paths):
    # 工作树里可能有好几个（basalt-core、试编的 basalt-r121……）：用最新的，旧的排版规则可能过时了
    made = [p for d in ('build/win-debug', 'build/linux-debug') for p in (ROOT / d).glob('basalt*') if p.suffix in ('.exe', '') and p.is_file()]
    exe = max(made, key=lambda p: p.stat().st_mtime, default=None)
    if exe is None:
        sys.exit('no basalt built in this checkout: run build.ps1 first, then "basalt fmt" on ' + ', '.join(map(str, paths)))
    subprocess.run([str(exe), 'fmt', *map(str, paths)], check=True)
