"""拿用例里的程序随机改几处（删、重复、调换、换成别的文件里的词），交给 basalt check：崩了的、卡住的留下来，按崩的地方归类。
编辑器里打字打到一半就是这种残缺的程序，编译器崩一次语言服务就断一次（2026-12-29 头一批九百个翻出三处）。

    python -X utf8 tools/check/mutate.py build/win-debug/basalt.exe 2000 [种子] [--jobs=28] [--from=文件夹] [--lsp=1]

--lsp=1：走语言服务的那条路（basalt dump index：没人用到的泛型也拿占位的类型查），比 check 多查出一批。
--packages=1：改用例里的包（几个文件、index.bsl、package.jsonc、依赖），每次改其中一个文件再查整个包——import 绕圈、
转出写错这些单个文件的程序里没有（2026-12-31：index.bsl 里 pub import .写错的; 栈溢出，单文件的翻了几千个也碰不到）。
出事的放在 basalt-out/mutate/：bad_<种子>_<第几个>.bsl 和它的输出 .txt；同一个种子每次改的一样。
"""
import os, queue, random, re, shutil, subprocess, sys, concurrent.futures as cf, pathlib, time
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

# 人会从别的语言带过来的写法：插在一个记号后面；整行的从 newcomer、syntax 那些用例里抄
foreign = ['...', ', ...', '<T>', ' -> i32', ' => ', '::', '?.', '++', ' && ', ' || ', ' async ', ' new ', ': int', ' await ', '!', '?', ' ? 1 : 0',
    ' = {}', ' {}', '();', ' where T: Ord', ' throws', ' const', ' mut ', "'a'", '`x`', '$', ' as? ', ' instanceof ', '[]', '[:]', '[1:2]', ' else if', ' in ',
    ' is not ', ' ..= ', '@', '#', ' comptime ', ' struct { ', ' }', ' (', ' )', ' |x| ', ' catch |e| ', ' ?? return', ' while (true) {', '/*', '*/', '"']
lines = [x for f in sorted((root / 'tests/cases/sema').glob('newcomer*.bsl')) + sorted((root / 'tests/cases/syntax').glob('*.bsl'))
    for x in f.read_text(encoding='utf-8').splitlines() if x.strip() and not x.strip().startswith('//')]


def changed(r, text):
    ts = tok.findall(text)
    for _ in range(r.choice([1, 1, 2, 3, 5, 9])):
        at = [k for k, t in enumerate(ts) if not t.isspace() and not t.startswith('//')]
        if len(at) < 5: break
        k = r.choice(at); how = r.randrange(9)
        if how == 0: ts[k] = ''
        elif how == 1: ts[k] = ts[k] + ' ' + ts[k]
        elif how == 2: j = r.choice(at); ts[k], ts[j] = ts[j], ts[k]
        elif how == 3: ts[k] = r.choice(words)
        elif how == 4: ts[k] = ts[k] + ' ' + r.choice(words)
        elif how == 7: ts[k] = ts[k] + r.choice(foreign) # 别的语言的写法
        elif how == 8: # 另一个文件里的一行（多半是故意写错的）插在行尾
            while k < len(ts) and '\n' not in ts[k]: k += 1
            if k < len(ts): ts[k] += r.choice(lines) + '\n'
        elif how == 5:
            j = min(len(ts), k + r.randrange(2, 30)); ts[k:j] = []
        elif r.random() < 0.4: ts[k:] = [] # 从上往下打到这里
        else: ts[k] = ts[k][:r.randrange(0, len(ts[k]) + 1)] # 这个词只打了一半
    return ''.join(ts)


# 每个线程一份用例的包（连着它们的依赖），改一个文件、查、改回去
jobs = int(flags.get('jobs', '28'))
slots = queue.Queue()
packages = []
if 'packages' in flags:
    for kind in ('run', 'sema'):
        for d in sorted((root / 'tests/cases' / kind).iterdir()):
            if d.is_dir() and not d.name.startswith(('_', 'engine_')) and any(d.glob('**/*.bsl')): packages.append((kind, d.name))
    shutil.rmtree(out / 'trees', ignore_errors=True)
    for k in range(jobs):
        t = out / 'trees' / str(k)
        for kind, name in packages + [(k2, '_deps') for k2 in ('run', 'sema')]:
            src = root / 'tests/cases' / kind / name
            if src.exists(): shutil.copytree(src, t / kind / name, ignore=shutil.ignore_patterns('basalt-out'))
        slots.put(t)


def one_package(i):
    r = random.Random(seed * 1000003 + i)
    tree = slots.get()
    kind, name = r.choice(packages)
    try:
        top = tree / kind / name
        inside = sorted(p for p in [*top.glob('**/*.bsl'), *top.glob('**/package.jsonc')])
        uses = (top / 'package.jsonc').exists() and '_deps' in (top / 'package.jsonc').read_text(encoding='utf-8')
        if uses and r.random() < 0.3: inside = sorted((tree / kind / '_deps').glob('**/*.bsl')) or inside
        small = [p for p in inside if p.stat().st_size < 20000] or inside
        # 说自己转出什么、依赖什么的那几个多改一些
        heads = [p for p in small if p.name in ('index.bsl', 'package.jsonc')]
        f = r.choice(heads) if heads and r.random() < 0.5 else r.choice(small)
        was = f.read_bytes()
        text = was.decode('utf-8')
        if f.suffix == '.bsl' and r.random() < 0.25: # 添一条转出：名字是瞎写的、也许就是旁边的
            text = f"{r.choice(['pub ', ''])}import {r.choice(['.', '..', ''])}{r.choice([r.choice(words), *[q.stem for q in inside]])};\n" + text
        else: text = changed(r, text)
        try:
            f.write_text(text, encoding='utf-8', newline='\n')
            said, why = look(top)
            if not why: return None
            keep = out / f'bad_{seed}_{i}'
            shutil.rmtree(keep, ignore_errors=True)
            shutil.copytree(tree / kind, keep, ignore=lambda at, names: [
                n for n in names if pathlib.Path(at) == tree / kind and n not in (name, '_deps')])
            (keep / 'said.txt').write_bytes(said)
            return why, f'{keep.name}/{name} ({f.relative_to(tree / kind).as_posix()})'
        finally:
            f.write_bytes(was)
    finally:
        slots.put(tree)


def one(i):
    r = random.Random(seed * 1000003 + i)
    f = out / f'm{i % 64}_{os.getpid()}_{i}.bsl'
    f.write_text(changed(r, r.choice(files).read_text(encoding='utf-8')), encoding='utf-8')
    said, why = look(f)
    if not why:
        f.unlink(); return None
    keep = out / f'bad_{seed}_{i}.bsl'
    f.replace(keep)
    keep.with_suffix('.txt').write_bytes(said)
    return why, keep.name


# 查一遍：说了什么、坏在哪（没坏是空的）
def look(f):
    try:
        p = subprocess.run([exe, *way, str(f)], capture_output=True, env=env, timeout=40)
    except subprocess.TimeoutExpired:
        return b'timeout', 'timeout'
    if p.returncode in (0, 1) and re.search(rb'(^|\n)(panic|crash)[: ]', p.stderr) is None: return b'', ''
    said = p.stdout + b'\n--\n' + p.stderr
    # 归类：崩的那句话，和栈上头一个编译器自己的地方
    lines = said.decode('utf-8', 'replace').splitlines()
    what = next((l for l in lines if re.match(r'(panic|crash)[: ]', l)), f'exit {p.returncode}')
    at = next((l for l in lines if re.match(r'\s+#\d+ basalt\.', l)), '')
    return said, what[:90] + '  ' + re.sub(r'^\s+#\d+ ', '', at).replace(str(root).replace('\\', '/') + '/', '')


with cf.ThreadPoolExecutor(jobs) as ex:
    found = {}
    for r in ex.map(one_package if packages else one, range(n)):
        if r:
            found.setdefault(r[0], []).append(r[1])
print(f'{n} programs, {sum(map(len, found.values()))} bad, {len(found)} places')
for k, v in sorted(found.items(), key=lambda x: -len(x[1])):
    print(f'{len(v):4}  {k}\n        {" ".join(v[:4])}')
sys.exit(1 if found else 0)
