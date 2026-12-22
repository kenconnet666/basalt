"""basalt lsp 的编辑器体感：照编辑器的顺序打开、悬停、改文件，量时间和内存（LSP 优化前后对比用同一个场景）。

    python tools/check/lsp_bench.py --exe build/win-debug/basalt-base.exe
    python tools/check/lsp_bench.py --exe build/win-debug/basalt-b2.exe --runs 3      # 跑三遍取中位数

场景（都在本仓库里）：
- 冷打开：第一个文件（selfhost 的大文件）从 didOpen 到拿到语义着色——要从头查整个程序
- 同包再打开：同一个包里的另一个文件（应当共用上一份分析）
- 别的包打开：std 里的文件（另一份分析）
- 悬停：第一个文件里的名字一个一个问（不成批），每个的延迟取 p50 / p95 / 最大
- 改了以后：改一行注释，马上问悬停，到拿到新一版分析的结果为止（含防抖）
- 连着改：250 ms 一次改 5 次（比防抖的 150 ms 慢：每次都触发重查，像一般的打字），再问悬停（旧的分析没取消的话要等它们跑完）
- 内存：开着 8 个文件（两个包）时进程的工作集和峰值
"""

import argparse
import ctypes
import os
import pathlib
import statistics
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import lsp_coverage as cov  # noqa: E402  Lsp 客户端、名字的切分

ROOT = cov.ROOT
FIRST = 'selfhost/front/sema/exprs.bsl'
SAME_PACKAGE = 'selfhost/front/sema/calls.bsl'
OTHER_PACKAGE = 'std/core/collections/seq.bsl'
MORE = ['selfhost/front/sema/code_index.bsl', 'selfhost/ide/queries.bsl', 'std/core/fmt/json.bsl',
        'std/io/net/index.bsl', 'selfhost/driver/build/index.bsl']


def memory(pid):
    """进程的 (工作集, 峰值工作集)，字节"""
    if os.name == 'nt':
        class Counters(ctypes.Structure):
            _fields_ = [('cb', ctypes.c_ulong), ('PageFaultCount', ctypes.c_ulong), ('PeakWorkingSetSize', ctypes.c_size_t),
                        ('WorkingSetSize', ctypes.c_size_t), ('QuotaPeakPagedPoolUsage', ctypes.c_size_t),
                        ('QuotaPagedPoolUsage', ctypes.c_size_t), ('QuotaPeakNonPagedPoolUsage', ctypes.c_size_t),
                        ('QuotaNonPagedPoolUsage', ctypes.c_size_t), ('PagefileUsage', ctypes.c_size_t), ('PeakPagefileUsage', ctypes.c_size_t)]
        h = ctypes.windll.kernel32.OpenProcess(0x0410, False, pid)  # QUERY_INFORMATION | VM_READ
        c = Counters()
        c.cb = ctypes.sizeof(c)
        ctypes.windll.psapi.GetProcessMemoryInfo(h, ctypes.byref(c), c.cb)
        ctypes.windll.kernel32.CloseHandle(h)
        return c.WorkingSetSize, c.PeakWorkingSetSize
    now = peak = 0
    for line in open('/proc/%d/status' % pid):
        if line.startswith('VmRSS:'):
            now = int(line.split()[1]) * 1024
        elif line.startswith('VmHWM:'):
            peak = int(line.split()[1]) * 1024
    return now, peak


def uri(rel):
    return (ROOT / rel).as_uri()


def open_timed(lsp, rel):
    """打开到拿到语义着色的秒数（服务端的请求等这一版分析装上才回）"""
    text = (ROOT / rel).read_text(encoding='utf-8')
    t0 = time.perf_counter()
    lsp.open(uri(rel), text)
    lsp.call('textDocument/semanticTokens/full', {'textDocument': {'uri': uri(rel)}})
    return time.perf_counter() - t0


def hover(lsp, rel, ln, c):
    return lsp.call('textDocument/hover', {'textDocument': {'uri': uri(rel)}, 'position': {'line': ln, 'character': c}})


def change(lsp, rel, text, version):
    lsp.send('textDocument/didChange', {'textDocument': {'uri': uri(rel), 'version': version}, 'contentChanges': [{'text': text}]}, notify=True)


def one_run(cmd):
    lsp = cov.Lsp(cmd, open(ROOT / 'basalt-out' / 'lsp_bench.log', 'wb'), {})
    r = {}
    try:
        r['open cold'] = open_timed(lsp, FIRST)
        r['open same package'] = open_timed(lsp, SAME_PACKAGE)
        r['open other package'] = open_timed(lsp, OTHER_PACKAGE)
        text = (ROOT / FIRST).read_text(encoding='utf-8')
        names = cov.names(text)[:300]
        lat = []
        for ln, c, _ in names:
            t0 = time.perf_counter()
            hover(lsp, FIRST, ln, c)
            lat.append(time.perf_counter() - t0)
        lat.sort()
        r['hover p50'] = statistics.median(lat)
        r['hover p95'] = lat[int(len(lat) * 0.95) - 1]
        r['hover max'] = lat[-1]
        ln, c, _ = names[len(names) // 2]
        # 改一行注释（行号不动：末尾加），马上问悬停：服务端等这一版查完才回
        t0 = time.perf_counter()
        change(lsp, FIRST, text + '\n// bench 1\n', 2)
        hover(lsp, FIRST, ln, c)
        r['after one edit'] = time.perf_counter() - t0
        t0 = time.perf_counter()
        for k in range(5):
            change(lsp, FIRST, text + '\n// bench burst %d\n' % k, 3 + k)
            time.sleep(0.25)
        hover(lsp, FIRST, ln, c)
        r['after 5 edits, 250 ms apart'] = time.perf_counter() - t0
        change(lsp, FIRST, text, 9)
        for rel in MORE:
            open_timed(lsp, rel)
        hover(lsp, FIRST, ln, c)
        now, peak = memory(lsp.p.pid)
        r['memory, 8 files open (GB)'] = now / 2 ** 30
        r['peak memory (GB)'] = peak / 2 ** 30
    finally:
        lsp.close()
    return r


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--exe', required=True)
    ap.add_argument('--runs', type=int, default=1)
    a = ap.parse_args()
    exe = pathlib.Path(a.exe)
    if not exe.is_absolute():
        exe = ROOT / exe
    runs = [one_run([str(exe), 'lsp']) for _ in range(a.runs)]
    print('%s  (%d run%s, median)' % (exe.name, a.runs, '' if a.runs == 1 else 's'))
    for k in runs[0]:
        v = statistics.median(r[k] for r in runs)
        unit = '' if 'GB' in k else (' ms' if v < 1 else ' s')
        shown = v * 1000 if unit == ' ms' else v
        print('  %-28s %8.2f%s' % (k, shown, unit))


if __name__ == '__main__':
    main()
