"""拿用例里的程序随机改几处（删、重复、调换、换成别的文件里的词），交给 basalt check：崩了的、卡住的留下来，按崩的地方归类。
编辑器里打字打到一半就是这种残缺的程序，编译器崩一次语言服务就断一次（2026-12-29 头一批九百个翻出三处）。

    python -X utf8 tools/check/mutate.py build/win-debug/basalt.exe 2000 [种子] [--jobs=28] [--from=文件夹] [--lsp=1]

--lsp=1：走语言服务的那条路（basalt dump index：没人用到的泛型也拿占位的类型查），比 check 多查出一批。
出事的放在 basalt-out/mutate/：bad_<种子>_<第几个>.bsl 和它的输出 .txt；同一个种子每次改的一样。
"""
import os, random, re, subprocess, sys, concurrent.futures as cf, pathlib, time
flags = dict(a[2:].split('=', 1) for a in sys.argv[1:] if a.startswith('--') and '=' in a)
args = [a for a in sys.argv[1:] if not a.startswith('--')]
exe, n, seed = os.path.abspath(args[0]), int(args[1]), int(args[2]) if len(args) > 2 else 1
root = pathlib.Path(__file__).resolve().parents[2]
out = root / 'basalt-out/mutate'; out.mkdir(parents=True, exist_ok=True)
files = sorted(p for p in pathlib.Path(flags.get('from', root / 'tests/cases')).glob('**/*.bsl') if p.stat().st_size < 12000)
tok = re.compile(r'"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'|[A-Za-z_]\w*|#\w+|@\w+|\d[\w.]*|//[^\n]*|\s+|.', re.S)
words = []
for p in files[::max(1, len(files) // 200)]:
    words += [t for t in tok.findall(p.read_text(encoding='utf-8')) if not t.isspace() and not t.startswith('//')]
way = ['dump', 'index'] if 'lsp' in flags else ['check']
env = {**os.environ, 'BASALT_DAEMON': '0', 'BASALT_HOME': str(root).replace('\\', '/')}

def one(i):
    r = random.Random(seed * 1000003 + i)
    src = r.choice(files)
    ts = tok.findall(src.read_text(encoding='utf-8'))
    for _ in range(r.choice([1, 1, 2, 3, 5, 9])):
        at = [k for k, t in enumerate(ts) if not t.isspace() and not t.startswith('//')]
        if len(at) < 5: break
        k = r.choice(at); how = r.randrange(7)
        if how == 0: ts[k] = ''
        elif how == 1: ts[k] = ts[k] + ' ' + ts[k]
        elif how == 2: j = r.choice(at); ts[k], ts[j] = ts[j], ts[k]
        elif how == 3: ts[k] = r.choice(words)
        elif how == 4: ts[k] = ts[k] + ' ' + r.choice(words)
        elif how == 5:
            j = min(len(ts), k + r.randrange(2, 30)); ts[k:j] = []
        elif r.random() < 0.4: ts[k:] = [] # 从上往下打到这里
        else: ts[k] = ts[k][:r.randrange(0, len(ts[k]) + 1)] # 这个词只打了一半
    text = ''.join(ts)
    f = out / f'm{i % 64}_{os.getpid()}_{i}.bsl'
    f.write_text(text, encoding='utf-8')
    t = time.time()
    try:
        p = subprocess.run([exe, *way, str(f)], capture_output=True, env=env, timeout=40)
        bad = p.returncode not in (0, 1) or re.search(rb'(^|\n)(panic|crash)[: ]', p.stderr) is not None
        why = f'exit {p.returncode}'
    except subprocess.TimeoutExpired:
        bad, why, p = True, 'timeout', None
    if not bad:
        f.unlink(); return None
    keep = out / f'bad_{seed}_{i}.bsl'
    f.replace(keep)
    said = (p.stdout + b'\n--\n' + p.stderr) if p else b'timeout'
    keep.with_suffix('.txt').write_bytes(said)
    if not p:
        return 'timeout', keep.name
    # 归类：崩的那句话，和栈上头一个编译器自己的地方
    lines = said.decode('utf-8', 'replace').splitlines()
    what = next((l for l in lines if re.match(r'(panic|crash)[: ]', l)), f'exit {p.returncode}')
    at = next((l for l in lines if re.match(r'\s+#\d+ basalt\.', l)), '')
    return what[:90] + '  ' + re.sub(r'^\s+#\d+ ', '', at).replace(str(root).replace('\\', '/') + '/', ''), keep.name


with cf.ThreadPoolExecutor(int(flags.get('jobs', '28'))) as ex:
    found = {}
    for r in ex.map(one, range(n)):
        if r:
            found.setdefault(r[0], []).append(r[1])
print(f'{n} programs, {sum(map(len, found.values()))} bad, {len(found)} places')
for k, v in sorted(found.items(), key=lambda x: -len(x[1])):
    print(f'{len(v):4}  {k}\n        {" ".join(v[:4])}')
sys.exit(1 if found else 0)
