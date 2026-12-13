"""同样的 MCP 调用发给 C++ 版（basalt mcp）和 basalt 写的（selfhost/），逐个比回的文字：两边要一样（第十三批“自举”的 ②）。

    python tools/mcp_compare.py                 # 先构建两边（build.ps1 / build.sh：build/<预设>/basalt 和旁边的 basalt-selfhost）
    python tools/mcp_compare.py --show 40       # 不一样的每个多列几行 diff
    python tools/mcp_compare.py --self build/win-debug/bs-new.exe   # 换一个 selfhost 的可执行文件

工具列表比名字、描述、参数的 JSON Schema（run 的描述两边本来就不一样：selfhost 起 basalt 跑，编译加运行一起限时）；
调用覆盖查询（check / definition / references / symbols / types / rename 的 dry_run）、参数不对、文件没有、起 basalt 的那几个。
有不一样的退出码 1。
"""
import argparse
import difflib
import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
EXPECTED_DESCRIPTION_DIFF = {'run'}


def first_existing(*paths):
    return next((p for p in paths if p.exists()), None)


def session(cmd, env, calls):
    msgs = [{'jsonrpc': '2.0', 'id': 0, 'method': 'initialize',
             'params': {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'mcp_compare', 'version': '1'}}},
            {'jsonrpc': '2.0', 'method': 'notifications/initialized'},
            {'jsonrpc': '2.0', 'id': 1, 'method': 'tools/list'}]
    for i, (name, args) in enumerate(calls):
        msgs.append({'jsonrpc': '2.0', 'id': 10 + i, 'method': 'tools/call', 'params': {'name': name, 'arguments': args}})
    data = ''.join(json.dumps(m) + '\n' for m in msgs).encode()
    out = subprocess.run(cmd, input=data, capture_output=True, env=env, timeout=900, cwd=ROOT).stdout
    replies = {}
    for line in out.decode('utf-8', 'replace').splitlines():
        if line.strip():
            m = json.loads(line)  # 一行一条：不是合法的 JSON 就是分帧坏了
            if 'id' in m:
                replies[m['id']] = m
    return replies


def text(m):
    if not m:
        return '<no reply>'
    if 'error' in m:
        return 'ERROR ' + json.dumps(m['error'])
    r = m['result']
    return ('[isError] ' if r.get('isError') else '') + ''.join(c.get('text', '') for c in r.get('content', []))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    ap.add_argument('--show', type=int, default=30, help='每个不一样的列出 diff 的前 N 行')
    ap.add_argument('--self', help='selfhost 的可执行文件（默认 basalt 旁边的 basalt-selfhost）')
    a = ap.parse_args()
    exe = first_existing(ROOT / 'build/win-debug/basalt.exe', ROOT / 'build/linux-debug/basalt')
    lib = first_existing(ROOT / 'build/win-debug/basalt.dll', ROOT / 'build/linux-debug/libbasalt.so')
    own = pathlib.Path(a.self).resolve() if a.self else first_existing(ROOT / 'build/win-debug/basalt-selfhost.exe', ROOT / 'build/linux-debug/basalt-selfhost')
    if not (exe and lib and own and own.exists()):
        sys.exit('build basalt and basalt-selfhost first (build.ps1 / build.sh)')
    env = dict(os.environ, BASALT_LIB=str(lib))

    F = str(ROOT / 'std/lsp/server.bsl')
    G = str(ROOT / 'tests/cases/run/optionals.bsl')
    calls = [
        ('symbols', {'file': F}),
        ('check', {'file': F}),
        ('check', {'file': str(ROOT / 'tests/cases/sema/warnings.bsl')}),  # 警告、附注、能自动改的
        ('check', {'file': 'no/such/file.bsl'}),
        ('definition', {'file': F, 'line': 65, 'name': 'run'}),
        ('definition', {'file': F, 'line': 66, 'name': 'Handler'}),  # 这一行没有
        ('definition', {'file': F, 'line': 0, 'name': 'x'}),  # 参数不对
        ('definition', {'file': G, 'line': 82, 'name': 'answer', 'column': 39}),
        ('references', {'file': F, 'line': 46, 'name': 'Server'}),
        ('references', {'file': G, 'line': 82, 'name': 'answer', 'column': 39}),
        ('types', {'file': G, 'line': 75, 'end_line': 90}),
        ('types', {'file': F, 'line': 1, 'end_line': 400}),  # 超过 100 行、超过 200 行的上限
        ('types', {'file': F, 'line': 99999}),
        ('rename', {'file': G, 'line': 81, 'name': 'other', 'new_name': 'another', 'dry_run': True}),
        ('rename', {'file': G, 'line': 81, 'name': 'other', 'new_name': 'has space', 'dry_run': True}),
        ('explain', {'code': 'S112'}),
        ('format', {'file': F, 'check': True}),
        ('test', {'file': str(ROOT / 'std/jsonrpc/framing.bsl'), 'filter': '写'}),
        ('run', {'file': str(ROOT / 'tests/cases/run/slices.bsl')}),
        ('build', {'file': str(ROOT / 'tests/cases/sema/warnings.bsl')}),
    ]
    x = session([str(exe), 'mcp'], env, calls)
    y = session([str(own), 'mcp'], env, calls)
    bad = 0
    tx, ty = x[1]['result']['tools'], y[1]['result']['tools']
    if sorted(t['name'] for t in tx) != sorted(t['name'] for t in ty):
        print('DIFF  tool names', sorted(t['name'] for t in tx), sorted(t['name'] for t in ty))
        bad += 1
    for t in tx:
        o = next((u for u in ty if u['name'] == t['name']), None)
        if not o:
            continue
        if o['description'] != t['description'] and t['name'] not in EXPECTED_DESCRIPTION_DIFF:
            print(f"DIFF  description of {t['name']}")
            bad += 1
        if o['inputSchema'] != t['inputSchema']:
            print(f"DIFF  schema of {t['name']}")
            bad += 1
    for i, (name, args) in enumerate(calls):
        p, q = text(x.get(10 + i)), text(y.get(10 + i))
        label = f"{name} {pathlib.Path(args['file']).name if 'file' in args else args.get('code', '')}"
        if p == q:
            print(f'SAME  {label}')
            continue
        bad += 1
        print(f'DIFF  {label} {json.dumps(args, ensure_ascii=False)}')
        for l in list(difflib.unified_diff(p.splitlines(), q.splitlines(), 'cpp', 'selfhost', lineterm='', n=1))[:a.show]:
            print('     ', l[:200])
    print(f'{len(calls)} calls, {bad} difference(s)')
    sys.exit(1 if bad else 0)


if __name__ == '__main__':
    main()
