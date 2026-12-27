# 核对文档里的例子：README.md、docs/tour.md 里写成 ```zig run / ```zig test 的代码块都是完整的程序，编出来跑；
# ```zig check 的只检查不跑（一直开着的服务、要窗口的）；
# 紧跟着的 ```text 块是它该打出来的（一字不差，行尾的空白不算）。例子过时了这里就挂（2026-12-26：README 里还留着删掉半个月的 async fn）。
# 用法：python tools/check/snippets.py build/win-debug/basalt.exe [文件…] [--dep=包名=文件夹 …]（在仓库根目录跑）；有问题时退出码是 1。
# --dep：例子依赖的包（别的仓库的 README 用：basalt-query 的例子要 query、query.sqlite、sqlite），写成那个程序的 package.jsonc
import json, os, pathlib, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

exe = os.path.abspath(sys.argv[1])
files = [x for x in sys.argv[2:] if not x.startswith('--dep=')] or ['README.md', 'docs/tour.md']
deps = {n: {'path': os.path.abspath(d).replace('\\', '/')} for n, d in (x[len('--dep='):].split('=', 1) for x in sys.argv[2:] if x.startswith('--dep='))}
BLOCK = re.compile(r'^```zig (run|test|check)\n(.*?)^```\n(?:\n*^```text\n(.*?)^```\n)?', re.S | re.M)


def tidy(s):
    return '\n'.join(x.rstrip() for x in s.replace('\r\n', '\n').strip().split('\n'))


def check(job):
    path, line, kind, code, want = job
    with tempfile.TemporaryDirectory(prefix='basalt-snippet', ignore_cleanup_errors=True) as d:
        (pathlib.Path(d) / 'main.bsl').write_text(code, encoding='utf-8', newline='\n')
        if deps:
            (pathlib.Path(d) / 'package.jsonc').write_text(json.dumps({'name': 'snippet', 'deps': deps}), encoding='utf-8')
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
