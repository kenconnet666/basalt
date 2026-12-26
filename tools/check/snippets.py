# 核对文档里的例子：README.md、docs/tour.md 里写成 ```zig run / ```zig test 的代码块都是完整的程序，编出来跑；
# 紧跟着的 ```text 块是它该打出来的（一字不差，行尾的空白不算）。例子过时了这里就挂（2026-12-26：README 里还留着删掉半个月的 async fn）。
# 用法：python tools/check/snippets.py build/win-debug/basalt.exe [文件…]（在仓库根目录跑）；有问题时退出码是 1。
import os, pathlib, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

exe = os.path.abspath(sys.argv[1])
files = sys.argv[2:] or ['README.md', 'docs/tour.md']
BLOCK = re.compile(r'^```zig (run|test)\n(.*?)^```\n(?:\n*^```text\n(.*?)^```\n)?', re.S | re.M)


def tidy(s):
    return '\n'.join(x.rstrip() for x in s.replace('\r\n', '\n').strip().split('\n'))


def check(job):
    path, line, kind, code, want = job
    with tempfile.TemporaryDirectory(prefix='basalt-snippet') as d:
        (pathlib.Path(d) / 'main.bsl').write_text(code, encoding='utf-8', newline='\n')
        r = subprocess.run([exe, kind, 'main.bsl'], cwd=d, capture_output=True, stdin=subprocess.DEVNULL, timeout=300)
    out, err = r.stdout.decode('utf-8', 'replace'), r.stderr.decode('utf-8', 'replace')
    if r.returncode != 0 or re.search(r'\b(warning|error)\[', err):
        return '%s:%d: exit code %d\n%s%s' % (path, line, r.returncode, out, err)
    if want is not None and kind == 'run' and tidy(out) != tidy(want):
        return '%s:%d: prints\n%s\nwant\n%s' % (path, line, tidy(out), tidy(want))
    return None


jobs = []
for path in files:
    text = pathlib.Path(path).read_text(encoding='utf-8')
    for m in BLOCK.finditer(text):
        jobs.append((path, text.count('\n', 0, m.start()) + 1, m.group(1), m.group(2), m.group(3)))
if not jobs:
    sys.exit('no runnable examples in ' + ', '.join(files))
with ThreadPoolExecutor(max_workers=os.cpu_count()) as pool:
    problems = [p for p in pool.map(check, jobs) if p]
for p in problems:
    print(p)
print('snippets: %d examples, %d problems' % (len(jobs), len(problems)))
sys.exit(1 if problems else 0)
