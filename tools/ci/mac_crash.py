#!/usr/bin/env python3
# macOS 的崩溃报告（系统的 ReportCrash 给每个崩掉的进程写的 .ips）：打出最近几分钟的、出错的那个线程的调用栈和别的线程的栈顶。
# 用在 CI 上：测试程序被信号杀掉、自己什么都没来得及打的时候（2026-12-14：selfhost 的测试在 macOS 上偶发 SIGILL）
#   python3 tools/ci/mac_crash.py [分钟数，默认 60]
import glob
import json
import os
import sys
import time

minutes = float(sys.argv[1]) if len(sys.argv) > 1 else 60
dirs = [os.path.expanduser('~/Library/Logs/DiagnosticReports'), '/Library/Logs/DiagnosticReports']
files = [f for d in dirs for f in glob.glob(os.path.join(d, '*.ips'))]
files = [f for f in files if time.time() - os.path.getmtime(f) < minutes * 60]
if not files:
    print(f'no crash reports in the last {minutes:g} minutes')


def frame_text(fr, images):
    img = images[fr['imageIndex']]['name'] if 'imageIndex' in fr and fr['imageIndex'] < len(images) else '?'
    if 'symbol' in fr:
        return f"{img}: {fr['symbol']} + {fr.get('symbolLocation', 0)}"
    return f"{img} + {fr.get('imageOffset', 0):#x}"


for path in sorted(files, key=os.path.getmtime):
    with open(path, encoding='utf-8', errors='replace') as f:
        header = f.readline()
        try:
            body = json.loads(f.read())
        except json.JSONDecodeError:
            print(f'== {path}: not a JSON report')
            continue
    images = [{'name': im.get('name', '?')} for im in body.get('usedImages', [])]
    exc = body.get('exception', {})
    print(f"== {os.path.basename(path)}: {body.get('procName', '?')} {exc.get('type', '')} {exc.get('signal', '')} {exc.get('subtype', '')}")
    term = body.get('termination', {})
    if term:
        print(f"   termination: {term.get('indicator', '')} {term.get('byProc', '')}")
    threads = body.get('threads', [])
    faulting = body.get('faultingThread', -1)
    for i, th in enumerate(threads):
        frames = th.get('frames', [])
        name = th.get('name') or th.get('queue') or ''
        if i == faulting:
            print(f'-- thread {i} {name} (crashed)')
            for fr in frames[:60]:
                print('   ' + frame_text(fr, images))
            state = th.get('threadState', {})
            for reg in ('pc', 'lr', 'sp', 'far', 'esr'):
                if reg in state:
                    v = state[reg]
                    print(f"   {reg} = {v.get('value', 0):#x} {v.get('description', '')}".rstrip())
    for i, th in enumerate(threads):
        if i == faulting:
            continue
        frames = th.get('frames', [])
        name = th.get('name') or th.get('queue') or ''
        print(f'-- thread {i} {name}: ' + ' <- '.join(frame_text(fr, images) for fr in frames[:4]))
