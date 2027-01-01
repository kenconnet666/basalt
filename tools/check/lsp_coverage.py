"""basalt lsp 的覆盖：每个文件里的每个名字，着色、悬停、跳转、文档、找引用是不是都有，按编辑器的请求一样问。

    python tools/check/lsp_coverage.py std/core std/jsonrpc        # 目录或文件；默认 std
    python tools/check/lsp_coverage.py std/core --show 20          # 每个文件每样再列出前 20 个缺的
    python tools/check/lsp_coverage.py std/core --min 95           # 有文件哪一样低于 95% 时退出码 1
    python tools/check/lsp_coverage.py std/lsp --server "C:/path/to/other/basalt.exe lsp"
                                                             # 换一个服务器（比如种子，量改之前的；路径写绝对的）

起一个 basalt lsp（build/<预设>/basalt，或 --exe），--jobs 个文件同时量（一个进程：分析在服务端共用、请求并发查；
服务端同时查 --analyses 份、文件关了也留 --keep 份，后打开的文件多半直接共用。以前是每 N 个文件一个进程，各查各的，
36 个进程几十 GB 内存还慢：大半时间在重复分析；做法参考 rust-analyzer 的 analysis-stats、typescript-go 的项目和解析缓存），按词法把文件里的名字（去掉注释、字符串、关键字、
基本类型名、# 开头的内建、_）一个个问：
- 着色：semanticTokens/full 里有没有它
- 悬停：textDocument/hover 有没有东西
- 跳转：textDocument/definition 有没有去处；没有但有悬停的另列（内建的 len、builtin.os、#fields 的项这样没有声明的名字）
- 文档：跳到的声明上面紧贴着 // 注释的，悬停里要有那段注释
- 找引用：本文件里每个声明问一次 textDocument/references，跳到它的那些用处都要在里面
再查对不对（2026-12-14 加的：用户在 CLion 里看到着色、跳转、悬停、选区有不对的地方，光数“有没有”量不出来）：
- 跳对：跳到的地方是不是这个名字（那一行从那一列起就是它；跳到文件开头的是模块）
- 同色：用处的着色和它的声明一样（同一个东西各处一个颜色；只比种类，不比 declaration 这些修饰）
- 悬停对：悬停里有这个名字（说的是它）
- 选区：textDocument/selectionRange 一层层往外、每层都包着光标（每 5 个名字问一个）
- 重叠：语义着色的记号互相不盖（盖了的话编辑器里里面的名字颜色乱：2026-12-19 `try` 合成的变量记号盖住整句话）
请求一批发出去再一起收（快）。打印每个文件每样的覆盖、最常缺的名字。
"""
import argparse
import collections
import concurrent.futures
import json
import os
import pathlib

import re
import shlex
import subprocess
import sys
import threading
import time
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parents[2]
DUMP = None  # --dump：逐个名字的结果写到哪个目录
WORKSPACE = ROOT  # 编辑器打开的项目目录（--root 换：库项目、别的包里量的和 IDE 里一样）

# selfhost/syntax/lexer.bsl 的关键字表（.{ .text = "fn", .kind = .kw_fn }）
KEYWORDS = set(re.findall(r'\.text = "(\w+)", \.kind = \.kw_', (ROOT / 'selfhost/syntax/lexer.bsl').read_text(encoding='utf-8')))
BUILTIN_TYPES = {'i8', 'i16', 'i32', 'i64', 'i128', 'u8', 'u16', 'u32', 'u64', 'u128', 'usize', 'isize', 'f16', 'bf16', 'f32', 'f64', 'f80', 'f128', 'd64', 'd128', 'd256', 'd512',
                 'bool', 'void', 'noreturn', 'anyopaque', 'type', 'anyerror'}
IDENT = re.compile(r'[A-Za-z_][A-Za-z0-9_]*')
PROPERTY = 7  # 语义记号里字段的编号（selfhost/ide/queries.bsl 的 t_property）
VARIABLE = 6
ENUM_MEMBER = 8  # 枚举成员的编号（t_enum_member）
KINDS = ['token', 'hover', 'definition', 'doc', 'references', 'target', 'color', 'hovername', 'select', 'overlap']


def utf16(s):
    return len(s.encode('utf-16-le')) // 2


def string_end(s, i):
    """s[i] 是引号：给配上的那个引号的位置。插值字符串 $"…{…}…" 的洞里还可以有字符串（{if (x) "a" else "b"}），洞里的引号不算结束"""
    q = s[i]
    interp = q == '"' and i > 0 and s[i - 1] == '$'
    depth = 0
    j = i + 1
    while j < len(s):
        ch = s[j]
        if ch == '\\':
            j += 2
            continue
        if interp and ch == '{':
            if depth == 0 and j + 1 < len(s) and s[j + 1] == '{':  # {{ 是字面的 {
                j += 2
                continue
            depth += 1
        elif interp and ch == '}' and depth > 0:
            depth -= 1
        elif ch == q and depth == 0:
            return j
        elif depth > 0 and ch in '"\'':
            j = string_end(s, j)
        j += 1
    return len(s) - 1


def names(text):
    """文件里的名字：(行, 列, 名字)，行列从 0 起、列按 UTF-16（同 LSP）。插值字符串 $"…{代码}…" 洞里的代码照样算"""
    out = []
    in_doc = False
    for ln, s in enumerate(text.split('\n')):
        st = s.strip()
        if in_doc:
            if st.startswith('*//'):
                in_doc = False
            continue
        if st.startswith('//*'):
            in_doc = not st.endswith('*//') or st == '//*'
            continue
        if st.startswith('\\\\') or st.startswith('$\\\\'):  # 多行字符串的一行
            continue
        scan_code(s, 0, len(s), ln, out)
    return out


def scan_code(s, i, end, ln, out):
    """s[i:end] 当代码找名字（列按整行算）"""
    while i < end:
        c = s[i]
        if s.startswith('//', i):
            return
        if c in '"\'':
            j = min(string_end(s, i), end - 1)
            if c == '"' and i > 0 and s[i - 1] == '$':
                scan_holes(s, i + 1, j, ln, out)
            i = j + 1
            continue
        if c == '#' or c == '@':  # #min、#fields：内建；@inline：属性
            m = IDENT.match(s, i + 1)
            i += 1 + (len(m.group()) if m else 0)
            continue
        m = IDENT.match(s, i)
        if m:
            w = m.group()
            int_type = re.fullmatch(r'[iu][0-9]+', w) is not None  # u5、i48：任意宽度的整数是基本类型
            # test "名字" { … }、test const / var / fn / threadlocal（只给测试用的声明）：上下文关键字（编辑器的词法里也是）
            rest = s[i + 4:].lstrip()
            test_kw = w == 'test' and (rest.startswith('"') or re.match(r'(?:const|var|fn|threadlocal)\b', rest) is not None)
            test_kw = test_kw or (w == 'is' and s[i + 2:i + 3] == ' ' and s[i + 3:].lstrip().startswith('.'))  # x is .vector v：判别的运算符
            # r.error、.{ .if = … }、error: i32：点后面的、成员声明里跟着冒号的关键字是名字（x ? a else: 没有这种写法；`..` 后面的不算）
            after_dot = i > 0 and s[i - 1] == '.' and s[i - 2:i] != '..'
            member = w in KEYWORDS and w not in ('Self', 'continue', 'break') and (after_dot or re.match(r'\s*:(?![:=])', s[i + len(w):]) is not None)
            if member:
                out.append((ln, utf16(s[:i]), w))
            elif not (w in KEYWORDS or w in BUILTIN_TYPES or int_type or test_kw or w == '_' or (i > 0 and (s[i - 1].isdigit() or s[i - 1] == '\\'))):
                out.append((ln, utf16(s[:i]), w))
            i += len(w)
            continue
        i += 1


def scan_holes(s, i, end, ln, out):
    """插值字符串的内容 s[i:end]：{代码} 洞里的照代码找名字（{{ 是字面的 {；洞里第一层的 : 后面是格式，不算）"""
    while i < end:
        ch = s[i]
        if ch == '\\':
            i += 2
            continue
        if ch == '{':
            if i + 1 < end and s[i + 1] == '{':
                i += 2
                continue
            depth, j, fmt_at = 0, i + 1, None
            while j < end:
                cj = s[j]
                if cj in '"\'':
                    j = string_end(s, j) + 1
                    continue
                if cj in '([{':
                    depth += 1
                elif cj in ')]':
                    depth -= 1
                elif cj == '}':
                    if depth == 0:
                        break
                    depth -= 1
                elif cj == ':' and depth == 0 and fmt_at is None:
                    fmt_at = j
                j += 1
            scan_code(s, i + 1, fmt_at if fmt_at is not None else j, ln, out)
            i = j + 1
            continue
        i += 1


class Lsp:
    """一个 basalt lsp 进程，几个线程同时用：发请求拿锁，另起一个线程一直读它的输出、按编号把回复交给等它的线程
    （Windows 的管道缓冲很小：这边写请求时它在写诊断，两边都不读就互相等死）。文档的开关按引用计数（几个线程开着同一个文件）"""

    def __init__(self, cmd, log, init_options):
        self.p = subprocess.Popen(cmd, cwd=WORKSPACE, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log)
        self.id = 0
        self.lock = threading.Lock()  # 写管道、编号
        self.docs_lock = threading.Lock()  # 文档的引用计数和它的 didOpen / didClose 一起（不然两个线程的开、关在线上会倒过来：服务端以为关了）
        self.cv = threading.Condition()  # 回复
        self.got = {}
        self.dead = False
        self.docs = collections.Counter()  # URI → 几处开着
        threading.Thread(target=self._pump, daemon=True).start()
        self.call('initialize', {'processId': None, 'rootUri': WORKSPACE.as_uri(), 'capabilities': {}, 'initializationOptions': init_options})
        self.send('initialized', {}, notify=True)

    def _pump(self):
        out = self.p.stdout
        try:
            while True:
                n = 0
                while True:
                    line = out.readline()
                    if not line:
                        raise OSError('eof')
                    line = line.strip()
                    if not line:
                        break
                    k, v = line.split(b':', 1)
                    if k.lower() == b'content-length':
                        n = int(v)
                m = json.loads(out.read(n))
                if 'id' in m and 'method' not in m:  # 回复；通知（诊断）不要
                    with self.cv:
                        self.got[m['id']] = m
                        self.cv.notify_all()
        except (OSError, ValueError):
            with self.cv:
                self.dead = True
                self.cv.notify_all()

    def send(self, method, params, notify=False):
        msg = {'jsonrpc': '2.0', 'method': method, 'params': params}
        with self.lock:
            if not notify:
                self.id += 1
                msg['id'] = self.id
            body = json.dumps(msg).encode()
            try:
                self.p.stdin.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
                self.p.stdin.flush()
            except OSError:
                raise RuntimeError('basalt lsp exited')
            return msg.get('id')

    def batch(self, reqs):
        """[(方法, 参数)] → 结果（按顺序）：都发出去再收齐"""
        ids = [self.send(m, p) for m, p in reqs]
        out = []
        with self.cv:
            for i in ids:
                while i not in self.got:
                    if self.dead:
                        raise RuntimeError('basalt lsp exited (see basalt-out/lsp_coverage.log)')
                    self.cv.wait()
                out.append(self.got.pop(i).get('result'))
        return out

    def call(self, method, params):
        return self.batch([(method, params)])[0]

    def open(self, uri, text):
        with self.docs_lock:
            self.docs[uri] += 1
            if self.docs[uri] == 1:
                self.send('textDocument/didOpen', {'textDocument': {'uri': uri, 'languageId': 'basalt', 'version': 1, 'text': text}}, notify=True)

    def close_doc(self, uri):
        with self.docs_lock:
            self.docs[uri] -= 1
            if self.docs[uri] == 0:
                self.send('textDocument/didClose', {'textDocument': {'uri': uri}}, notify=True)

    def close(self):
        try:
            self.call('shutdown', {})
            self.send('exit', {}, notify=True)
        except (RuntimeError, OSError):
            pass
        self.p.kill()


def tokens(data):
    out = {}
    line = col = 0
    for i in range(0, len(data), 5):
        dl, dc, n, ty, mods = data[i:i + 5]
        line += dl
        col = col + dc if dl == 0 else dc
        out[(line, col)] = (ty, mods)
    return out


def overlapped(data, text_lines):
    """语义着色记号里被前一个盖住一截的：(行, 列, 宽, 文字)；同一处只算一个"""
    out = []
    line = col = 0
    prev_end = (-1, -1)
    for i in range(0, len(data), 5):
        dl, dc, n, ty, mods = data[i:i + 5]
        line += dl
        col = col + dc if dl == 0 else dc
        if (line, col) < prev_end:
            out.append((line, col, n, text_lines[line][col:col + n] if line < len(text_lines) else ''))
        end = (line, col + n)
        if end > prev_end:
            prev_end = end
    return out


def hover_text(h):
    if not h:
        return ''
    c = h.get('contents')
    if isinstance(c, dict):
        return c.get('value', '')
    if isinstance(c, list):
        return '\n'.join(x.get('value', '') if isinstance(x, dict) else x for x in c)
    return c or ''


def location(d):
    """definition 的结果 → (路径, 行, 列)；没有是 None"""
    if not d:
        return None
    if isinstance(d, list):
        d = d[0] if d else None
        if not d:
            return None
    uri = d.get('uri') or d.get('targetUri')
    rng = d.get('range') or d.get('targetSelectionRange')
    path = urllib.parse.unquote(urllib.parse.urlparse(uri).path).lstrip('/')
    return (str(pathlib.Path(path).resolve()).lower(), rng['start']['line'], rng['start']['character'])


_lines = {}


def line_of(path, line):
    if path not in _lines:
        try:
            _lines[path] = pathlib.Path(path).read_text(encoding='utf-8').split('\n')
        except OSError:
            _lines[path] = []
    ls = _lines[path]
    return ls[line] if line < len(ls) else ''


def utf16_index(s, col):
    """UTF-16 的列 → Python 字符串的下标"""
    n = 0
    for i, ch in enumerate(s):
        if n >= col:
            return i
        n += 2 if ord(ch) > 0xFFFF else 1
    return len(s)


def lands_on(path, line, col, w):
    """跳到的地方是不是这个名字：那一行从那一列起是它，或者是文件开头（模块、包）"""
    if (line, col) == (0, 0):
        return True
    s = line_of(path, line)
    rest = s[utf16_index(s, col):]
    return rest.startswith(w) or rest.startswith('`' + w + '`')


def selection_ok(sr, line, col):
    """选区一层层往外：至少两层，每层都包着光标、包着里面那层"""
    def key(r):
        return (r['start']['line'], r['start']['character']), (r['end']['line'], r['end']['character'])
    layers = []
    while sr:
        layers.append(key(sr['range']))
        sr = sr.get('parent')
    if len(layers) < 2:
        return False
    for (a0, a1), (b0, b1) in zip(layers, layers[1:]):
        if not (b0 <= a0 and a1 <= b1 and (b0, b1) != (a0, a1)):
            return False
    s0, s1 = layers[0]
    return s0 <= (line, col) <= s1


DECL_WORDS = {'pub', 'fn', 'const', 'var', 'inline', 'export', 'extern', 'threadlocal'}


def doc_above(path, line, col):
    """声明上面紧贴着的 // 注释（一行一行，去掉 //）；没有是空的。只认那一行声明的名字（前面只有 pub fn / const 这样的词，
    或者是字段名）：参数、一行里列的枚举成员上面的注释不是它们的"""
    if path not in _lines:
        try:
            _lines[path] = pathlib.Path(path).read_text(encoding='utf-8').split('\n')
        except OSError:
            _lines[path] = []
    ls = _lines[path]
    if line >= len(ls) or any(w not in DECL_WORDS for w in ls[line][:col].split()):
        return []
    out = []
    i = line - 1
    while i >= 0 and ls[i].strip().startswith('//') and not ls[i].strip().startswith('//*'):
        out.insert(0, re.sub(r'^///?', '', ls[i].strip()).strip())  # /// 写的同 //
        i -= 1
    return [x for x in out if x]


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('paths', nargs='*', default=['std'])
    ap.add_argument('--exe', default=None)
    ap.add_argument('--root', default=None, help='语言服务的工作区目录（默认是本仓库）：量别的项目（basalt-postgres 这种库）时填它')
    ap.add_argument('--server', default=None, help='起服务器的整条命令（默认 <exe> lsp）')
    ap.add_argument('--show', type=int, default=0, help='每个文件每样列出前 N 个缺的')
    ap.add_argument('--min', type=float, default=0, help='有文件哪一样低于它时退出码 1')
    ap.add_argument('--jobs', type=int, default=os.cpu_count() or 1,
                    help='同时量几个文件（都在一个 basalt lsp 里：分析共用，请求在服务端并发查；默认 CPU 的核数）')
    ap.add_argument('--analyses', type=int, default=4, help='服务端同时查几份分析（打开的文件没有能共用的分析时；一份整个 std 几百 MB 到 1 GB）')
    ap.add_argument('--dump', default=None,
                    help='每个文件的每个名字各得到什么（着色的种类、有没有悬停、跳到哪）写进这个目录，一个文件一份：改动前后各导一次，拿 diff 比')
    ap.add_argument('--keep', type=int, default=4, help='服务端文件都关了也留着几份分析（后打开的文件多半能共用）')
    a = ap.parse_args()
    global WORKSPACE, DUMP
    DUMP = pathlib.Path(a.dump) if a.dump else None
    if DUMP:
        DUMP.mkdir(parents=True, exist_ok=True)
    if a.root: WORKSPACE = pathlib.Path(a.root).resolve()
    exe = pathlib.Path(a.exe) if a.exe else next((p for p in [ROOT / 'build/win-debug/basalt.exe', ROOT / 'build/linux-debug/basalt'] if p.exists()), None)
    if not exe and not a.server:
        sys.exit('basalt not built: pass --exe')
    cmd = shlex.split(a.server, posix=False) if a.server else [str(exe), 'lsp']
    if (ROOT / cmd[0]).exists():
        cmd[0] = str(ROOT / cmd[0])  # 相对仓库根目录的程序（Windows 的 CreateProcess 不按 cwd 找）
    files = []
    for p in a.paths:
        p = (WORKSPACE / p).resolve()  # 量别的项目时相对它的目录
        if not p.exists():
            sys.exit(f'no such file or directory: {p}')
        files += sorted(p.rglob('*.bsl')) if p.is_dir() else [p]
    log_path = ROOT / 'basalt-out' / 'lsp_coverage.log'
    log_path.parent.mkdir(exist_ok=True)
    init_options = {'keepAnalyses': a.keep, 'parallelAnalyses': a.analyses}
    st = Stats()
    out_lock = threading.Lock()
    t0 = time.time()

    def run(lsp, batch, jobs):
        """量一批文件（jobs 个同时）；返回让服务端退出时还没量完的"""
        failed = []
        file_tokens = {}  # 声明所在文件的着色（同色要比）：路径 → {(行, 列): (种类, 修饰)}
        tok_lock = threading.Lock()

        def one(f):
            try:
                lines, res = measure(lsp, f, file_tokens, tok_lock, a.show)
            except RuntimeError:
                with out_lock:
                    failed.append(f)
                return
            with out_lock:
                st.add(res, a.min)
                print('\n'.join(lines), flush=True)
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
            list(pool.map(one, batch))
        return failed

    lsp = Lsp(cmd, open(log_path, 'wb'), init_options)
    try:
        failed = run(lsp, files, a.jobs)
    finally:
        lsp.close()
    # 服务端退出时在量的：一个一个单独再量（重启服务端），还退出的才是让它崩溃的
    for f in failed:
        lsp = Lsp(cmd, open(log_path, 'ab'), init_options)
        try:
            if run(lsp, [f], 1):
                st.crashed.append(f.as_posix())
                print('  CRASH  basalt lsp exited on %s' % f.as_posix(), flush=True)
        finally:
            lsp.close()
    report(len(files), time.time() - t0, st.total, st.hits, st.missed, st.hover_only, st.crashed, st.low, a.min)


class Stats:
    def __init__(self):
        self.total = collections.Counter()
        self.hits = collections.Counter()
        self.missed = {k: collections.Counter() for k in KINDS}
        self.hover_only = collections.Counter()  # 有悬停、跳不过去的（多半是内建的）
        self.low = []
        self.crashed = []

    def add(self, res, min_pct):
        rel, n, h, miss, hover_only = res
        for kind in KINDS:
            pct = 100.0 * h[kind] / n[kind] if n[kind] else 100.0
            self.total[kind] += n[kind]
            self.hits[kind] += h[kind]
            self.missed[kind].update(w.split('(')[0] for _, _, w in miss[kind])
            if pct < min_pct and rel not in self.low:
                self.low.append(rel)
        self.hover_only.update(hover_only)


def measure(lsp, f, file_tokens, tok_lock, show):
    """量一个文件：返回 (要打印的行, (相对路径, 数, 中的, 缺的, 只有悬停的))"""

    def tokens_of(path):
        with tok_lock:
            if path in file_tokens:
                return file_tokens[path]
        got = {}
        if path.endswith('.bsl'):  # 跳到文档（@inline 跳 docs/syntax.md）：不当源码打开
            try:
                t = pathlib.Path(path).read_text(encoding='utf-8')
            except OSError:
                t = None
            if t is not None:
                u = pathlib.Path(path).as_uri()
                lsp.open(u, t)
                try:
                    got = tokens((lsp.call('textDocument/semanticTokens/full', {'textDocument': {'uri': u}}) or {}).get('data') or [])
                finally:
                    lsp.close_doc(u)
        with tok_lock:
            file_tokens[path] = got
        return got
    text = f.read_text(encoding='utf-8')
    uri = f.as_uri()
    here = str(f.resolve()).lower()
    rel = f.relative_to(ROOT).as_posix() if f.is_relative_to(ROOT) else f.as_posix()  # 仓库外的（临时写的小文件）显示全路径
    lsp.open(uri, text)
    # 量完就关：开着的文件 basalt lsp 各拿着一份分析；服务端留几份最近的（--keep），后面的文件共用
    try:
        raw = (lsp.call('textDocument/semanticTokens/full', {'textDocument': {'uri': uri}}) or {}).get('data') or []
        toks = tokens(raw)
        with tok_lock:
            file_tokens[here] = toks
        ns = names(text)
        reqs = []
        for (ln, c, w) in ns:
            pos = {'textDocument': {'uri': uri}, 'position': {'line': ln, 'character': c}}
            reqs.append(('textDocument/hover', pos))
            reqs.append(('textDocument/definition', pos))
        res = lsp.batch(reqs)
        picks = list(range(0, len(ns), 5))
        sels = lsp.batch([('textDocument/selectionRange', {'textDocument': {'uri': uri}, 'positions': [{'line': ns[k][0], 'character': ns[k][1]}]}) for k in picks])
        sel_of = {k: (r[0] if r else None) for k, r in zip(picks, sels)}
        n = collections.Counter()
        h = collections.Counter()
        miss = collections.defaultdict(list)
        hover_only = collections.Counter()
        uses_of = collections.defaultdict(list)  # 声明 → 跳到它的用处（本文件里的）
        rows = []
        for k, (ln, c, w) in enumerate(ns):
            hv, df = hover_text(res[2 * k]), location(res[2 * k + 1])
            at = (ln, c, w)
            if DUMP:
                t = toks.get((ln, c))
                rows.append('%d:%d %s tok=%s hover=%d def=%s' % (
                    ln + 1, c + 1, w, t[0] if t else '-', 1 if hv else 0,
                    '%s:%d:%d' % (pathlib.Path(df[0]).name, df[1] + 1, df[2] + 1) if df else '-'))
            for kind, ok in (('token', (ln, c) in toks), ('hover', bool(hv))):
                n[kind] += 1
                if ok:
                    h[kind] += 1
                else:
                    miss[kind].append(at)
            if hv:
                n['hovername'] += 1
                if w in hv:
                    h['hovername'] += 1
                else:
                    said = ' '.join(x for x in hv.splitlines() if x.strip() and not x.startswith('```'))
                    miss['hovername'].append((ln, c, '%s(%s)' % (w, said[:110])))  # 悬停写的是什么也打出来
            if k in sel_of:
                n['select'] += 1
                if sel_of[k] and selection_ok(sel_of[k], ln, c):
                    h['select'] += 1
                else:
                    miss['select'].append(at)
            if df:
                n['definition'] += 1
                h['definition'] += 1
                n['target'] += 1
                if not df[0].endswith('.bsl') or lands_on(df[0], df[1], df[2], w):  # 跳到文档里讲它的那一行（@属性的选项）：不比名字
                    h['target'] += 1
                else:
                    miss['target'].append(at)
                use_t = toks.get((ln, c))
                decl_t = tokens_of(df[0]).get((df[1], df[2])) if df != (here, ln, c) else use_t
                # .{ .d } 的 d：着的是字面量自己这个字段的颜色（带 declaration），跳去的是同名的变量——两样东西，不比
                shorthand = bool(use_t) and df != (here, ln, c) and use_t[1] & 1 and use_t[0] == PROPERTY
                # 解构的 const .{ .d } = p 反过来：着的是新变量的颜色（也带 declaration），跳去的是 p 的字段
                shorthand = shorthand or (bool(use_t) and bool(decl_t) and use_t[1] & 1 and use_t[0] == VARIABLE
                                          and decl_t[0] == PROPERTY)
                # 用枚举成员造出来的字段（#Struct 按 #fields(枚举) 拼的类型：界面库样式里的 ._hover = .{ … }）：用处是字段的颜色、
                # 声明处是枚举成员的颜色，各自都对——不算不一致
                made = bool(use_t) and bool(decl_t) and use_t[0] == PROPERTY and decl_t[0] == ENUM_MEMBER
                if use_t and decl_t and not shorthand and not made:
                    n['color'] += 1
                    if use_t[0] == decl_t[0]:
                        h['color'] += 1
                    else:
                        miss['color'].append((ln, c, '%s(%s≠%s)' % (w, use_t[0], decl_t[0])))
                if df != (here, ln, c):
                    uses_of[df].append((ln, c))
                # 局部变量、参数（悬停是 名字: 类型）不带文档：上面的注释只是注释，参数的说明在函数的 @param
                local = re.match(r'```basalt\n\w+: ', hv) is not None
                doc = [] if local else doc_above(df[0], df[1], df[2])
                if doc:
                    n['doc'] += 1
                    if doc[0][:20] in hv:
                        h['doc'] += 1
                    else:
                        miss['doc'].append(at)
            elif hv:
                hover_only[w] += 1
            else:
                n['definition'] += 1
                miss['definition'].append(at)
        # 找引用：本文件里的声明（被跳到过的）一个问一次
        decls = [d for d in uses_of if d[0] == here]
        refs = lsp.batch([('textDocument/references', {'textDocument': {'uri': uri}, 'position': {'line': d[1], 'character': d[2]},
                                                       'context': {'includeDeclaration': True}}) for d in decls])
    finally:
        try:
            lsp.close_doc(uri)
        except RuntimeError:
            pass
    if DUMP:
        (DUMP / (rel.replace('/', '__').replace(':', '') + '.txt')).write_text('\n'.join(rows) + '\n', encoding='utf-8')
    ov = overlapped(raw, text.split('\n'))
    n['overlap'] += len(toks)
    h['overlap'] += len(toks) - len(ov)
    for ln, c, wd, t in ov:
        miss['overlap'].append((ln, c, t[:24].replace('\n', ' ')))
    for d, r in zip(decls, refs):
        got = {(x['range']['start']['line'], x['range']['start']['character']) for x in (r or []) if location(x) and location(x)[0] == here}
        for (ln, c) in uses_of[d]:
            n['references'] += 1
            if (ln, c) in got:
                h['references'] += 1
            else:
                miss['references'].append((ln, c, text.split('\n')[ln][c:].split('(')[0].split('.')[0][:24]))
    cols = []
    for kind in KINDS:
        pct = 100.0 * h[kind] / n[kind] if n[kind] else 100.0
        cols.append('%s %5.1f%%' % (kind[:5], pct))
    lines = ['  '.join(cols) + '  %4d names  %s' % (len(ns), rel)]
    for kind in KINDS:
        for ln, c, w in miss[kind][:show]:
            lines.append('      no %-10s %s:%d:%d  %s' % (kind, rel, ln + 1, c + 1, w))
    return lines, (rel, n, h, miss, hover_only)


def report(nfiles, secs, total, hits, missed, hover_only, crashed, low, min_pct):
    print('total (%d files, %.0fs):' % (nfiles, secs))
    if crashed:
        print('  CRASHED (%d files — basalt lsp exited): ' % len(crashed) + ', '.join(crashed))
    for kind in KINDS:
        print('  %-10s %5.1f%% (%d/%d)  most missed: %s' % (kind, 100.0 * hits[kind] / max(total[kind], 1), hits[kind], total[kind],
                                                         ', '.join('%s×%d' % kv for kv in missed[kind].most_common(15))))
    print('  hover but no definition (built-ins?): ' + ', '.join('%s×%d' % kv for kv in hover_only.most_common(25)))
    if low:
        print('below %.0f%%: %s' % (min_pct, ', '.join(low)))
        sys.exit(1)


if __name__ == '__main__':
    main()
