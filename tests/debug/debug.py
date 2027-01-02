"""调试信息测试（docs/compiler.md 第 5 节）：lldb 脚本化地在 .bsl 的行上下断点、单步、看局部变量和调用栈。
Windows 读 PDB，Linux 和 macOS 读 DWARF。自研 CLI 和 DAP 共用断点、切帧、变量和进程控制测试，macOS ARM64 使用系统 debugserver。
也能拿 CLion 带的 LLDB（JetBrains 改的 LLDB 9）跑，查 JetBrains 插件里调试看到的对不对：老的 LLDB 显示的样子不一样
（函数名带签名 hello.main()、一行断在几处时报 N locations），这些都认；它不支持按类型的样子认格式化器，带标签的联合那项跳过。

    python tests/debug/debug.py <basalt 可执行文件> <lldb 可执行文件>

每一项打 ok / FAIL，最后一行汇总；有 FAIL 时退出码 1。lldb 的完整输出写在 build/debug-info/ 里。
"""
import os
import base64
import contextlib
import ctypes
import json
import threading
import tempfile
import platform
import re
import subprocess
import shutil
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, 'build', 'debug-info', sys.platform)
failed = 0
# 印 lldb 的输出时控制台的编码（Windows 上是 cp1252）编不了的字符换掉，别让测试脚本自己抛异常
sys.stdout.reconfigure(errors='replace')
old_lldb = False  # 老的 LLDB（16 以前，比如 CLion 带的）


def build(basalt, rel):
    exe = os.path.join(OUT, os.path.splitext(os.path.basename(rel))[0] + ('.exe' if sys.platform == 'win32' else ''))
    r = subprocess.run([basalt, 'build', os.path.join(ROOT, rel), '-o', exe], capture_output=True, text=True, cwd=ROOT)
    if r.returncode:
        sys.exit(f'build of {rel} failed:\n{r.stderr}')
    return r.stdout.strip()


def lldb(tool, exe, name, commands, crash=()):
    args = [tool, '-b']
    for c in commands:
        args += ['-o', c]
    for c in crash:  # 停在异常 / 信号上算崩溃：批处理模式下接着跑的命令要用 -k 给
        args += ['-k', c]
    # Windows 的 lldb 偶尔卡住（llvm.md 第 6 节的已知问题）：带超时，卡住重跑一次
    for attempt in range(2):
        try:
            r = subprocess.run(args + [exe], capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=60)
            break
        except subprocess.TimeoutExpired as e:
            if attempt:  # 两次都卡住：把 lldb 已经打出来的印出来（看卡在哪个命令上），算失败
                partial = (e.stdout or b'') + (e.stderr or b'')
                if isinstance(partial, bytes):
                    partial = partial.decode('utf-8', 'replace')
                sys.exit(f'lldb timed out twice on {name}; what it printed:\n{partial}')
            print(f'note: lldb timed out on {name}, retrying')
    text = r.stdout + r.stderr
    with open(os.path.join(OUT, f'lldb_{name}.txt'), 'w', encoding='utf-8') as f:
        f.write(text)
    return text


shown = set()  # 印过输出的那几次 lldb


class Watched(subprocess.Popen):
    """超时要结束它的时候（subprocess.run 自己调 kill）先抓一份调用栈：挤的时候偶发的超时，事后看得出卡在哪。"""
    def kill(self):
        if self.poll() is None and len(sys.argv) > 1:
            with contextlib.suppress(Exception):
                r = subprocess.Popen([sys.argv[1], 'stacks', str(self.pid)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, text=True, encoding='utf-8', errors='replace')
                print(f'timed out: {self.args}\n{r.communicate(timeout=30)[0][:12000]}', flush=True)
        super().kill()


subprocess.Popen = Watched


def check(what, text, pattern):
    global failed
    if re.search(pattern, text, re.S):
        print(f'ok   {what}')
    else:
        print(f'FAIL {what}  (pattern: {pattern})')
        failed += 1
        if id(text) not in shown:  # 同一次 lldb 只印一回：看它实际打了什么（CI 上没有别的办法看）
            shown.add(id(text))
            print('---- what lldb printed:\n' + '\n'.join(text.splitlines()[-40:]) + '\n----')


def coroutine_debug(basalt, tool):
    """有栈的生成器：交错恢复两个，在体里回读跨让出的形参和局部变量，调用栈到协程的入口为止。"""
    source = 'tests/debug/coroutine.bsl'
    exe = build(basalt, source)
    # 经过完整 ThinLTO 链接，捕获清理调用缺失调试位置和 COFF 弱 TLS 重复定义。
    release = os.path.join(OUT, 'coroutine-release' + ('.exe' if sys.platform == 'win32' else ''))
    subprocess.run([basalt, 'build', source, '--release', '-o', release], cwd=ROOT, check=True, timeout=180)
    check('release 档的生成器', subprocess.check_output([release], cwd=ROOT, timeout=20).decode('utf-8'), r'sum 306')
    cmds = ['b coroutine.bsl:8', 'b coroutine.bsl:10', 'c', 'locals', 'bt', 'c', 'locals', 'c', 'locals', 'c', 'locals', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(cmds) + '\n', encoding='utf-8', errors='replace', timeout=60)
    assert re.findall(r'param seed: u32 = (\d+)', out) == ['41', '100', '41', '100'], out
    assert re.findall(r'local current: u32 = (\d+)', out) == ['42', '101', '52', '111'], out
    check('协程里的调用栈和交错恢复后的局部变量', out,
          r'#0 coroutine\.pairs [^\n]*:8.*std\.core\.co\.GenBody.*bs_ctx_start.*sum 306.*exited with code 0')
    dap(basalt, exe, coroutine=True)
    # 停在 main 里看停着的协程：停在一样的地方的合成一条；切过去看它的变量；再走还是原来那个线程
    cmds = ['b coroutine.bsl:19', 'c', 'n', 'coroutines', 'coroutine 1', 'locals', 'p current - seed', 'threads', 'n', 'locals', 'coroutines', 'c', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(cmds) + '\n', encoding='utf-8', errors='replace', timeout=60)
    check('停着的协程：列得出、切过去看得到变量、不影响接着走', out,
          r' 1  2 coroutines coroutine\.pairs [^\n]*:8 .*#3 coroutine\.pairs [^\n]*:8.*param seed: u32 = (100|41)\b.*value current - seed: i64 = 1\b'
          r'.*coroutine\.main [^\n]*:18.*local sum: u32.*exited with code 0')
    if not old_lldb:
        trace = lldb(tool, exe, 'coroutine', ['b coroutine.bsl:10', 'run', 'frame variable seed current',
                                             'continue', 'frame variable seed current', 'continue'])
        check('LLDB 从各自的协程栈读取形参和局部量', trace,
              r'seed = 41\b.*current = 52\b.*seed = 100\b.*current = 111\b.*exited with status = 0')


def inline_source(basalt):
    """从内联体里的行号反查地址，调用结果只在赋值后可见。"""
    exe = build(basalt, 'tests/debug/inline_stack.bsl')
    commands = ['b inline_stack.bsl:9', 'b inline_stack.bsl:20', 'c', 'bt', 'locals',
                'frame 1', 'locals', 'frame 2', 'locals', 'c', 'locals', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(commands) + '\n', encoding='utf-8', errors='replace', timeout=60)
    check('内联源码断点和调用点行号', out,
          r'#0 inline_stack\.leaf .*?inline_stack\.bsl:9 \[inlined\]\s+'
          r'#1 inline_stack\.middle .*?inline_stack\.bsl:14 \[inlined\]\s+'
          r'#2 inline_stack\.main [^\n]*inline_stack\.bsl:19')
    before, hit, after = out.partition('breakpoint 2, ')
    assert hit and 'local result:' not in before, out
    assert re.findall(r'local same: u32 = (\d+)', before) == ['7', '4', '2'], out
    assert re.findall(r'param n: u32 = (\d+)', before) == ['4', '2'], out
    check('内联初始化完成才显示接收变量', after, r'inline_stack\.bsl:20.*local result: u32 = 19.*exited with code 0')


def thunks(basalt):
    """经函数指针表、Fn 参数调的：步入穿过编译器造的转接函数，栈里没有它们。"""
    exe = build(basalt, 'tests/debug/thunks.bsl')

    def run(*commands):
        return subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                       input='\n'.join(commands) + '\nq\n', encoding='utf-8', errors='replace', timeout=60)

    out = run('b thunks.bsl:21', 'c', 's', 's', 'bt')
    check('步入穿过转接函数：apply → first → twice', out,
          r'apply \S*thunks\.bsl:21\s+(?:\S*main\.)?\S*first \S*thunks\.bsl:14\s+\S*twice \S*thunks\.bsl:9\s')
    check('栈里没有转接函数', out, r'#0 \S*twice \S*:9\s+#1 \S*first \S*:14\s+#2 \S*apply \S*:21\s+#3 \S*main \S*:25')
    out = run('b thunks.bsl:21', 'c', 'into first', 'n', 'n')
    check('按名字步入也穿得过去', out, r'first \S*thunks\.bsl:14')


def doors(basalt):
    """停在内联函数的门口：算在调用那一行，条件里的名字按那一层认；步过、步入、步出各走各的。"""
    exe = build(basalt, 'tests/debug/doors.bsl')

    def walk(*commands):
        out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                      input='\n'.join(commands) + '\nq\n', encoding='utf-8', errors='replace', timeout=60)
        return out, [(m[1].split('.')[-1], int(m[2])) for m in re.finditer(r'(\S+) \S*doors\.bsl:(\d+)$', out, re.M)]

    # 21 行是分支的头，落在 22 行；那里的头一条指令已经在 twice 里面
    out, at = walk('b doors.bsl:21 if sum == 1', 'c', 'n', 'n', 'n')
    check('断点落在内联调用的门口，说的是调用那一行', out, r'breakpoint 1 at 0x\w+ doors\.bsl:22 \(doors\.main\)')
    check('停在调用那一行，条件按那一层认；步过跨过内联的调用', repr(at[:3]), r"\[\('main', 22\), \('main', 23\), \('main', ")
    out, at = walk('b doors.bsl:22', 'c', 'i', 'locals', 'f', 'n')
    check('步入进门，参数已经放好；步出回到调用那一行', repr(at), r"\[\('main', 22\), \('twice', 8\), \('main', 22\), \('main', 23\)\]")
    check('进门以后形参读得对', out, r'param n: u32 = 2\b')
    out, at = walk('b doors.show', 'c', 'bt', 'f')
    check('函数断点停在函数自己的那一行，不是它头一句里内联的', out, r'breakpoint 1, doors\.show \S*doors\.bsl:14\s.*#0 doors\.show')
    # 内联掉的函数按名字下：贴在几处就停几处，停在它里面；main 是自己写的那个，不是编译器造的 C 入口
    out, at = walk('b twice', 'b main', 'c', 'bt 2', 'c', 'bt 2', 'c', 'bt 2')
    check('按名字断在内联掉的函数上', out, r'breakpoint 1 at 0x\w+ \(2 places\) doors\.bsl:8 \(doors\.twice\)\s+breakpoint 2 at 0x\w+ doors\.bsl:\d+ \(doors\.main\)'
          r'.*breakpoint 2, doors\.main.*breakpoint 1, doors\.twice \S*doors\.bsl:8\s.*#0 doors\.twice [^\n]*\[inlined\]\s+#1 doors\.main'
          r'.*#0 doors\.twice [^\n]*\[inlined\]\s+#1 doors\.show')
    out, at = walk('b doors.bsl:28', 'c', 'n')
    check('步过贴进来的打印', repr(at), r"\[\('main', 28\), \('main', 29\)\]")


def lines(basalt):
    """逐行步过：走到哪一行就是哪一行，没执行过的那一支不出现。合流处 Windows 停在 }，Linux 不停。"""
    exe = build(basalt, 'tests/debug/lines.bsl')
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='b lines.bsl:5\nc\n' + 'n\n' * 26 + 'q\n', encoding='utf-8', errors='replace', timeout=60)
    seen = [int(x) for x in re.findall(r'lines\.bsl:(\d+)$', out, re.M)]
    ends = (11, 20, 25)  # }
    check('逐行步过不显示没执行过的行', repr([x for x in seen if x not in ends]),
          re.escape('5, 6, 7, 9, 6, 7, 8, 6, 7, 9, 6, 13, 14, 15, 13, 14, 17, 13, 22, 23, 27'))


def release_source(basalt):
    """release 档：断点落在源码行上，内联进去的每层都展开，没有值了的变量说明白。"""
    out = subprocess.check_output([basalt, 'debug', '--batch', '--release', '--out-dir=' + OUT, 'tests/debug/release.bsl'], cwd=ROOT, text=True,
                                  input='b show\nc\nlocals\nbt\nq\n',  # 停在 show 自己那一层：println 内联进来的几层还没进去
                                  encoding='utf-8', errors='replace', timeout=90)
    check('release 档的断点、内联层', out,
          r'#0 release\.show [^\n]*release\.bsl:6\b[^\n]*\n#1 release\.twice [^\n]*release\.bsl:13 \[inlined\]\s+'
          r'#\d+ release\.main [^\n]*release\.bsl:19\b')
    check('release 档里还在的变量读得出，没有值的写明白', out, r'n: i32 = 4.*head: u8 = <optimized out>')
    assert '[thunk]' not in out, out
    # 寄存器里的参数能改（写回寄存器、再读是新的）；没有值了的说明白改不了
    out = subprocess.run([basalt, 'debug', '--release', '--out-dir=' + OUT, 'tests/debug/release.bsl'], cwd=ROOT, text=True,
                         input='b show\nc\nset n = 40\nset head = 1\nlocals\nq\n',
                         encoding='utf-8', errors='replace', timeout=90, stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout
    check('release 档里改寄存器里的变量', out, r"n: i32 = 40  \(in a register.*n: i32 = 40")
    check('release 档里没有值了的变量改不了', out, r"error: can't change it here")


def inline_debug(basalt, clang, tool):
    """同一个机器帧里嵌套两次内联，第二次命中时已经离开两个内联范围。"""
    windows = sys.platform == 'win32'
    exe = os.path.join(OUT, 'inline-c.exe' if windows else 'inline-c')
    flags = ['-g', '-O2', '-fno-omit-frame-pointer', '-fno-optimize-sibling-calls', '-fuse-ld=lld']
    if windows:
        flags += ['-gcodeview', '-Wl,--strip-debug', '-Wl,--pdb=' + os.path.join(OUT, 'inline-c.pdb')]
    subprocess.run([clang, *flags, 'tests/debug/inline.c', '-o', exe], check=True, cwd=ROOT, timeout=90)
    commands = ['b capture', 'c', 'bt', 'frame 1', 'p same', 'frame 2', 'p same', 'list', 'frame 3', 'p same',
                'c', 'bt', 'frame 1', 'p same', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(commands) + '\n', encoding='utf-8', errors='replace', timeout=60)
    check('内联栈帧、调用点和退出后的外层帧', out,
          r'#0 capture .*?#1 leaf [^\n]*inline\.c:9 \[inlined\]\s+#2 middle [^\n]*inline\.c:14 \[inlined\]\s+'
          r'#3 outer [^\n]*inline\.c:19\s+#4 main .*?-> 14\s+return leaf.*?'
          r'#0 capture [^\n]*\s+#1 outer [^\n]*inline\.c:20\s+#2 main .*exited with code 0')
    assert re.findall(r'local same: \w+ = (\d+)', out) == ['7', '4', '2', '2'], out
    if not old_lldb:
        trace = lldb(tool, exe, 'inline-c', ['b capture', 'run', 'bt'])
        check('LLDB 对照两层内联的调用位置', trace,
              r'frame #1: [^\n]*leaf[^\n]*inline\.c:9\b.*frame #2: [^\n]*middle[^\n]*inline\.c:14\b.*'
              r'frame #3: [^\n]*outer[^\n]*inline\.c:19\b')
    dap(basalt, exe, inlined='c')


def elf_runtime(basalt, clang):
    """直接核对自研入口，平台后备即使可用也不能代替这些检查。"""
    exe = build(basalt, 'tests/debug/elf_lookup/elf_lookup.bsl')
    strip = os.path.join(os.path.dirname(clang), 'llvm-strip')
    objcopy = os.path.join(os.path.dirname(clang), 'llvm-objcopy')
    with tempfile.TemporaryDirectory(prefix='elf-', dir=OUT) as temp:
        def command(*args):
            subprocess.run(args, cwd=temp, check=True, timeout=60)

        def separate(image, folder):
            name = os.path.basename(image) + '.debug'
            command(objcopy, '--only-keep-debug', image, name)
            command(strip, '--strip-debug', image)
            command(objcopy, '--add-gnu-debuglink=' + name, image)
            if folder:
                os.replace(os.path.join(temp, name), os.path.join(temp, '.debug', name))

        for name in ('first', 'second'):
            src = name + '.c'
            with open(os.path.join(temp, src), 'w', encoding='utf-8') as f:
                f.write(f'unsigned long long {name}_probe(void) {{ return 47; }}\n')
            command(clang, '-fPIC', '-shared', '-g', '-gdwarf-5', src, '-o', name + '.so')
        command(strip, '--strip-all', 'second.so')
        stripped = os.path.join(temp, 'stripped')
        command(strip, '--strip-debug', '-o', stripped, exe)
        compressed = os.path.join(temp, 'compressed')
        command(objcopy, '--compress-debug-sections=zlib', exe, compressed)
        split = os.path.join(temp, 'split')
        os.mkdir(os.path.join(temp, '.debug'))
        shutil.copy2(exe, split)
        separate(split, True)
        for case, binary, args in (('full', exe, []), ('names', stripped, ['stripped']),
                                   ('compressed', compressed, ['compressed']),
                                   ('split', split, []), ('bad-crc', split, ['bad-crc'])):
            for name, dest in (('first', 'probe.so'), ('second', 'replacement.so')):
                shutil.copyfile(os.path.join(temp, name + '.so'), os.path.join(temp, dest))
            if binary == split:
                separate('probe.so', False)
            if case == 'bad-crc':
                # DWARF 仍可解析，但与映像记录的校验值不一致。
                for name in ('.debug/split.debug', 'probe.so.debug'):
                    with open(os.path.join(temp, name), 'ab') as f:
                        f.write(b'changed')
            result = subprocess.run([binary, *args], cwd=temp, text=True, capture_output=True, timeout=30)
            if result.returncode or result.stdout.strip() != 'ELF symbols ok':
                raise RuntimeError(f"ELF lookup {case}: {result.returncode}\n{result.stdout}{result.stderr}")
    print('ok   ELF 主程序与动态库重载、符号表、独立 DWARF 和校验失败回退')


def native(basalt, hello, clang, probe):
    def session(args, script, expected=0):
        r = subprocess.run([basalt, 'debug', *args], input=script, capture_output=True, cwd=ROOT,
                           text=True, encoding='utf-8', errors='replace', timeout=60)
        if r.returncode != expected:
            sys.exit(f'FAIL debug {args}: exit {r.returncode}, want {expected}\n{r.stdout}{r.stderr}')
        return r.stdout

    out = session(['--batch', '--exe', hello], 'b add\nc\nbt 1\np *b\n', 1)
    check('bt 1 只写最里面一层；C 的写法 *b 说该怎么写', out, r'#0 [^#]*\(\d+ more\).*written after it: \'b\.\*\'')
    out = session(['--batch', '--exe', hello], 'b add\ncond 1 b >= 2\nc\np b\nlist\nbt\nframe 1\np total\nframe 0\np b\ndelete 1\nc')
    check('自研调试器的条件断点、形参和调用栈', out,
          r'breakpoint 1, .*hello\.bsl:5.*param b: i32 = 2.*#1 .*hello\.bsl:12.*exited with code 0')
    check('命令行显示停下的源码行', out, r'-> 5  +return a \+ b;')
    check('命令行切回调用者并恢复当前帧', out, r'#1 .*hello\.bsl:12.*total: i32 = 1.*#0 .*hello\.bsl:5.*param b: i32 = 2')
    out = session(['--exe', hello], 'bad\nb hello.bsl:12\nc\nlocals\nq\n')
    check('交互时错误可恢复，行断点停在循环里', out, r'unknown command.*hello\.bsl:12.*total: i32 = 0')
    session(['--exe', hello], '')
    session(['--exe', hello, '--batch'], 'b no_such_function\nc\n', 1)
    session(['tests/debug/arguments.bsl', '--batch', '--', '', 'a b', 'x"y', 'end \\', '中文'], 'c\n', 37)
    print('ok   自研调试器的参数传递、退出码、脚本报错和输入结束')
    subprocess.run([probe, 'debugging'], cwd=ROOT, check=True, timeout=15)
    out = session(['--batch', '--exe', probe, '--', 'debugging'], 'c\nbt\nc\n', 42)
    check('独立运行时跳过停点，调试时停在运行时、显示调用者并能继续', out,
          r'#0 .*bs_stop_in_debugger.*arguments\.bsl:.*exited with code 42')

    apple = sys.platform == 'darwin'  # macOS 上调程序里的函数还没做
    # values.bsl：37 行在 visit 里，各种类型的形参和局部变量都在
    values = build(basalt, 'tests/debug/values.bsl')
    out = session(['--batch', '--exe', values],
                  'b values.bsl:37\nc\nlocals\np node.name\np node.next.name\np node.next.next\np flags.n\np nums[1]\n'
                  'p shape.w\np shape.rect.h\np shape.tag\np maybe + 1\np node.color == 1\n'
                  'frame 1\np grid[1]\np head.next.color\np nums.items[0]\nframe 0\nc\n')
    check('值照语言里的样子显示：联合、枚举、可空、位域、切片、错误', out,
          r'shape: values\.Shape = \.rect = \{ w = 2, h = 3 \}.*color: values\.Color = \.blue.*maybe: \?i32 = 9.*none: \?i32 = null'
          r'.*flags: values\.Flags = \{ a = false, b = true, n = 5 \}.*nums: \[\]const i32 = len=2 \[4, 5\]'
          r'.*bad: !i32 = error\.too_big.*good: !i32 = 8.*fine: !void = ok.*wrong: !void = error\.negative')
    check('取字段和下标时穿过指针、可空和联合', out,
          r'node\.name: \[\]const u8 = "head" len=4.*node\.next\.name: \[\]const u8 = "tail".*node\.next\.next: \?\*\S*Node = null'
          r'.*flags\.n: u\d+ = 5.*nums\[1\]: i32 = 5.*shape\.w: f32 = 2.*shape\.rect\.h: f32 = 3.*shape\.tag: \S+ = \.rect'
          r'.*: i64 = 10.*: bool = true')
    check('调用者那一帧里的数组和列表', out,
          r'grid\[1\]: \[3\]u8 = \[4, 5, 6\].*head\.next\.color: values\.Color = \.blue.*nums\.items\[0\]: i32 = 4.*exited with code 0')
    # switch 的分支捕获：断点下在分支那一行时捕获的值已经有了（赋值记在 switch 那一行上）
    # vectors.bsl：向量的分量和算式；条件跟断点写在一句里；函数外面写的 lambda
    vectors = build(basalt, 'tests/debug/vectors.bsl')
    out = session(['--batch', '--exe', vectors], 'b vectors.bsl:14 if dt == 2\nb vectors.bsl:8\nc\np next.y\np p + v\n'
                  'p (next - p) / dt == v\np -v * 2\np v.x as i32\nc\nlocals\nc\n')
    check('a breakpoint takes its condition on the same line', out, r'next\.y: f32 = 6')
    check('vectors add, divide and compare lane by lane', out, r'p \+ v: \[3\]f64 = \[2, 4, 6\]')
    check('a vector compares as a whole', out, r'== v: bool = true')
    check('a vector scales by a number', out, r'-v \* 2: \[3\]f64 = \[-2, -4, -6\]')
    check('a lambda written outside functions stops at a breakpoint', out, r'local sum: i32 = 7')
    out = session(['--batch', '--exe', vectors], 'b vectors.bsl:24\nc\np w.name\np w.at[1]\np more\nc\n')
    check('按地址传的参数后面不再用到时照样看得到', out,
          r'w\.name: \[\]const u8 = "wide" len=4.*w\.at\[1\]: i64 = 4.*more: \[6\]i32 = \[1, 2, 3, 4, 5, 6\]')
    out = session(['--batch', '--exe', values], 'b values.bsl:84\nc\np q\np q.w * q.h\nc\n')
    check('断在 switch 的分支那一行：捕获的变量已经有值', out,
          r'breakpoint 1, values\.area .*values\.bsl:84.*q: .* = \{ w = 2, h = 3 \}.*q\.w \* q\.h: f64 = 6.*exited with code 0')
    if sys.platform != 'darwin':  # 调局部的闭包（Fn 值）：它指的函数、带着的上下文当第一个参数
        out = session(['--batch', '--exe', values], 'b values.bsl:92\nc\np scaled(2)\np scaled(k)\nc\n')
        check('调用局部的闭包：捕获的变量照样用得上', out,
              r'breakpoint 1, values\.boosted .*scaled\(2\): f32 = 8.*scaled\(k\): f32 = 16.*exited with code 0')
    # 还没走到的局部变量说它在哪一行才有；finish、until 用的断点不占号
    values_ = build(basalt, 'tests/debug/containers.bsl')
    out = session(['--exe', values_], 'b containers.bsl:12\nc\np q\np nosuch\nuntil 15\nb containers.bsl:29\nq\n')
    check('还没走到的变量说在哪一行才有，没有的照旧；走到某行用的断点不占号', out,
          r"'q' has no value yet: it gets one around line 1\d.*no variable 'nosuch' here.*breakpoint 2 at ")
    # containers.bsl：std 的容器照装着的东西显示；取字段照旧是它自己的字段
    containers = build(basalt, 'tests/debug/containers.bsl')
    out = session(['--batch', '--exe', containers], 'b containers.bsl:29\nc\nlocals\np m.count\np xs.items[1]\np o[73]\np o.get(200)\np w.contains("fig")\nc\n')
    check('std 的容器：List 是装着的那些、List(u8) 是字符串、HashMap 是键: 值、Deque 从头到尾、Set 是键；SortedMap 照键的次序，按键取', out,
          r'xs: \S*List\(i32\) = len=2 \[4, 5\].*text: \S*List\(u8\) = "hey" len=3'
          r'.*m: \S*HashMap\(u32, i32\) = len=2 \{ (7: 70, 9: 90|9: 90, 7: 70) \}.*q: \S*Deque\(u16\) = len=2 \[2, 1\]'
          r'.*s: \S*Set\(u32\) = len=1 \{ 3 \}'
          r'.*o: \S*SortedMap\(u32, i32\) = len=200 \{ 0: 0, 1: -137, 2: -74, 3: -11, \.\.\. \}'
          r'.*w: \S*SortedSet\(\[\]const u8\) = len=3 \{ "apple" len=5, "fig" len=3, "pear" len=4 \}'
          r'.*m\.count: \S+ = 2.*xs\.items\[1\]: i32 = 5.*o\[73\]: i32 = -1.*o\.get\(200\): \?i32 = null'
          r'.*w\.contains\("fig"\): bool = true.*exited with code 0')
    # parts.bsl：切出一段、一段里再切、换进制；--batch 里有一条不行的，后面的照跑，最后退出码是 1
    parts = build(basalt, 'tests/debug/parts.bsl')
    out = session(['--batch', '--exe', parts], 'b parts.bsl:14\nc\np regs[at..][0..2]\np regs[1..][at]\np nothing_here\np bytes[1..][0..3]\np/x regs[1..4]\np/x w\np/x low\np/b at\n'
                  'p wide:x\np wide[0]:x\np regs[2]:08b\np mask\nset mask = 99\nset mask = 12\np mask:b\np bytes[1..].len\nbt\n', 1)
    check('一段里再切一段、取一个；切出来的是切片；p/x、p/b；看错一个后面的照跑', out,
          r'(?s)regs\[at\.\.\]\[0\.\.2\]: \[\]u32 = \[4096, 7\].*regs\[1\.\.\]\[at\]: u32 = 7.*error: .*bytes\[1\.\.\]\[0\.\.3\]: \[\]const u8 = .*'
          r'regs\[1\.\.4\]: \[\]u32 = \[0xff, 0x1000, 0x7\].*w: \S*Word = \{ op = 0x5, rd = 0x3, k = 0x5 \}.*low: i16 = 0xfffe.*at: u\w+ = 0b10'
          r'.*wide:x: \[2\]u64 = \[0xfff0000000000000, 0x10\].*wide\[0\]:x: u64 = fff0000000000000.*regs\[2\]:08b: u32 = 1000000000000'
          r'.*mask: u4 = 9.*error: .*fit.*mask: u4 = 12.*mask:b: u4 = 1100')
    # by_member.bsl：照枚举的成员排的表、集合，@flags 的组合
    members = build(basalt, 'tests/debug/by_member.bsl')
    out = session(['--batch', '--exe', members], 'b by_member.bsl:20\nc\nlocals\np t[.left]\np t[way]\np ports[.https].name\nc\n')
    check('EnumArray 写成员的名字、按成员取，EnumSet 列成员，@flags 的组合是 .read | .run', out,
          r'(?s)t: \S*EnumArray\(\S*Side, u32\) = \{ left = 5, right = 2 \}'
          r'.*ports: .* = \{ http = \{ n = 1, name = "a" len=1 \}, https = \{ n = 2, name = "b" len=1 \} \}'
          r'.*on: \S*EnumSet\(\S*Side\) = \{ \.right \}.*none: \S*EnumSet\(\S*Side\) = \{\}.*mode: \S*Mode = \.read \| \.run'
          r'.*t\[\.left\]: u32 = 5.*t\[way\]: u32 = 2.*ports\[\.https\]\.name: \[\]const u8 = "b".*exited with code 0')
    # shown_more.bsl：别的容器、共享的值、带数据的锁、元组、几种选一
    more = build(basalt, 'tests/debug/shown_more.bsl')
    out = session(['--batch', '--exe', more], 'b shown_more.bsl:41\nc\nlocals\n')
    check('ArrayHashMap 照放的先后、BitSet 列出哪几位、SlotMap、SmallList、SoA 只写装着的、优先队列、绑在 arena 上的；Shared、Locked 是里面的值；元组、几种选一照代码里的样子', out,
          r'(?s)ah: \S*ArrayHashMap\(.* = len=2 \{ "one" len=3: 1, "two" len=3: 2 \}.*bits: \S*BitSet = \{ 3, 65 \} of 70'
          r'.*sm: \S*SlotMap\(\S*P\) = len=1 \[\{ x = 1, name = "p" len=1 \}\].*sl: \S*SmallList\(u32, 2\) = len=3 \[0, 1, 2\]'
          r'.*so: \S*SoA\(\S*P\) = len=2 \{ x = \[5, 6\], name = \["q" len=1, "r" len=1\] \}.*sh: \S*Shared\(\[\]u8\) = "hello" len=5 \(shared by 1\).*lk: \S*Locked\(.* = 9\b.*q: \S*PriorityQueue\(u32\) = len=2 \[2, 4\]'
          r'.*al: \S*ArenaList\(u32\) = len=1 \[7\].*am: \S*ArenaMap\(.* = len=1 \{ "k" len=1: 8 \}'
          r'.*t: \.\{ u32, \[\]const u8, f64 \} = \.\{ 1, "two" len=3, 3\.5 \}.*u: \[\]const u8 \| u32 = "either" len=6')
    # long_names.bsl：名字太长的泛型实例叫短的，十进制是它的值，字段里的一串字符串列出来；step 走进调用
    long_names = build(basalt, 'tests/debug/long_names.bsl')
    out = session(['--batch', '--exe', long_names], 'b long_names.bsl:34\nc\nlocals\ns\nbt\nf\nn\np n\nc\n')
    check('很长的实例：起过别名的叫别名，没起的、函数的照报错里的短写法；十进制、一串字符串照值显示；s 走进去', out,
          r'param shop: \*long_names\.Corner = .*param order: long_names\.Order = \{ who = "ann" len=3, '
          r'wants = len=2 \["P-001=1" len=7, "P-002=3" len=7\], total = -12\.5 \}'
          r'.*other: long_names\.Shop\(\.\{…\}, u8\) = \{ items = \[07\] len=1, sold = 5 \}'
          r'.*long_names\.Shop\(\.\{…\}, Good\)\.sell .*long_names\.bsl:16'
          r'.*#1 long_names\.check_out .*long_names\.bsl:34.*n: u32 = 3.*exited with code 0')
    # unset.bsl：没赋值的是 undefined，不是一串大数；哈希看得见整个；日期没填好时照字段写
    unset = build(basalt, 'tests/debug/unset.bsl')
    out = session(['--batch', '--exe', unset], 'b unset.bsl:14\nc\nlocals\nb unset.bsl:17\nc\np count\np c.when\nc\n')
    check('还没赋值的、字节数组、没填好的日期', out,
          r'c: \S+ = \{ id = \{ bytes = \[5c 67 72 7d 88 93 9e a9 b4 bf ca d5 e0 eb f6 01 0c 17 22 2d\] \}, '
          r'name = "alpha", when = undefined, tag = \[1, 2, 3\] \}.*later: \[\]const u8 = undefined'
          r'.*count: u64 = undefined \(0xaaaaaaaaaaaaaaaa\).*count: u64 = 3\b.*c\.when: \S+ = 2027-01-15T08:00:00Z.*exited with code 0')
    # shown.bsl：指针指着的、结构体里嵌着的容器，时间、原子量、128 位的数；程序里没有的函数说清楚
    shown = build(basalt, 'tests/debug/shown.bsl')
    out = session(['--batch', '--exe', shown], 'b shown.bsl:25\nc\nlocals\np shelf.next\nc\n')
    check('嵌着的容器、时间、原子量、128 位的数', out,
          r'shelf: \S+ = 0x\w+ -> \{ name = "top" len=3, rows = len=2 \[3, 4\], by = len=1 \{ 7: "seven" len=5 \}, next = 0x\w+ \}'
          r'.*by: \S.* = 0x\w+ -> len=1 \{ 7: "seven" len=5 \}.*wait: \S+ = 1\.5s\b.*when: \S+ = 2027-01-15T08:00:00Z'
          r'.*hits: \S+ = 5\b.*big: u128 = 1267650600228229401496703205376\b.*low: i128 = -6\b'
          r'.*bytes: \S+ \S+ = \[00 61 73 6d 01 00 00 00\] len=8.*packet: [^=]*= "GET /\\x07 HTTP" len=11.*count: \*u32 = 0x\w+ -> 4\b'
          r'.*shelf\.next: \S+ = 0x\w+ -> \{ name = "last".*exited with code 0')
    # 套了三层的日期照写（一行就写完的不省）；按行断在整个写在一行的 lambda 上：过了开场，参数看得到
    line = next(i for i, x in enumerate(open(f'{ROOT}/tests/debug/shown.bsl', encoding='utf-8'), 1) if '断在这一行' in x)
    out = session(['--batch', '--exe', shown], f'b shown.bsl:{line}\nc\np all\np all[0].front.day > all[1].front.day\np shelf.name[0..2]\nc\nlocals\nq\n')
    check('套得深的日期、断在单行的 lambda 里', out,
          r'all: \S+ = len=2 \[\{ front = \{ day = 2026-01-02, title = "b".*: bool = true\n.*= "to" len=2.*breakpoint 1, shown\.main\.l1 .*p: [^=]*= 0x\w+ -> \{ front = \{ day = 202')
    out = session(['--exe', shown], 'b shown.bsl:25\nc\np by.get(7)\nq\n')
    check('程序里没有的函数说清楚', out, r'error: no such function or variable \(only the functions the program itself uses are in it\)')
    # until：跑到那里的临时断点，停下就撤（breaks 里没有它）；那里本来有断点的留着；up / down 换一帧
    out = session(['--batch', '--exe', values],
                  'until values.bsl:84\nbreaks\nup\ndown\nb values.bsl:92\nuntil values.bsl:92\nbreaks\nc\n')
    check('until、up、down', out,
          r'breakpoint 1, values\.area .*values\.bsl:84.*no breakpoints.*#1 values\.main .*#0 values\.area '
          r'.*breakpoint 1 at .*breakpoint 1, values\.boosted .*values\.bsl:92.*breakpoint 1 at .*hits 1.*exited with code 0')
    # log：日志断点——到了不停，打一句（{式子} 换成值）接着跑；breaks 里带着那句话
    out = session(['--batch', '--exe', values], 'b values.bsl:84\nlog 1 area of {q.w} x {q.h}, {nope}\nbreaks\nc\n')
    check('日志断点：到了不停、打一句接着跑', out,
          r'breakpoint 1 at .*ok.*breakpoint 1 at .*, log area of \{q\.w\} x \{q\.h\}, \{nope\}'
          r'.*area of 2 x 3, \{nope\}.*exited with code 0')
    assert 'breakpoint 1, values.area' not in out, out
    # 洞里能带格式；p $"…" 和程序里的插值一样写，字符串写的是内容
    out = session(['--batch', '--exe', values],
                  'b values.bsl:84\nlog 1 w={q.w:.2}|{q.h:>5}|{{x}}|{q.w + 1:08.3}\nb values.bsl:84\n'
                  'c\np $"{q.w:.1}"\nc\n')
    check('日志断点的洞里带格式', out, r'w=2\.00\|    3\|\{x\}\|0003\.000')
    out = session(['--batch', '--exe', values],
                  'b shade\nc\np $"{node.name}: {node.color} {node.name:>6}|"\np $"{1 + 2:03}"\nc\nc\nc\n')
    check('p $"…"：插值，字符串是内容', out, r'"tail: \.blue   tail\|".*"003"')
    # 同一行的两个断点各管各的（各有编号、条件）：日志的那个打它的话，带条件的那个条件成立就停在它上
    out = session(['--batch', '--exe', values],
                  'b values.bsl:84\nlog 1 area of {q.w} x {q.h}\nb values.bsl:84\ncond 2 q.w == 2\nc\nbreaks\nc\n')
    check('同一行一个日志断点、一个条件断点', out,
          r'breakpoint 1 at .*breakpoint 2 at .*area of 2 x 3.*breakpoint 2, values\.area .*values\.bsl:84'
          r'.*breakpoint 1 at .*, log area of .*breakpoint 2 at .*hits 1.*, if q\.w == 2.*exited with code 0')
    # until 到一个已有断点的地方：那个断点的条件不成立也照样停（临时的另算一个），停下以后只剩原来的
    out = session(['--batch', '--exe', values],
                  'b values.bsl:84\ncond 1 q.w == 99\nuntil values.bsl:84\nbreaks\nc\n')
    check('until 到条件不成立的断点那里照样停', out,
          r'breakpoint 2, values\.area .*values\.bsl:84.*breakpoint 1 at .*hits 1.*, if q\.w == 99.*exited with code 0')
    assert out.count('breakpoint 2 at') == 0, out
    out = session(['--batch', '--exe', values], 'b twice\nb check\ncond 2 n == 4\nc\np n\nc\nc\nc\n')
    check('泛型函数按名字下的断点落在每个实例上；条件断点', out,
          r'breakpoint 1 at 0x[0-9a-f]+ \(2 places\).*breakpoint 2, values\.check .*n: i32 = 4'
          r'.*breakpoint 1, values\.twice\(i32\).*breakpoint 1, values\.twice\(f64\).*exited with code 0')
    # tint 被调三次（"tail" 蓝、"head" 绿、"tail" 蓝）：先按名字挑中间那次，再按颜色挑最后那次
    out = session(['--batch', '--exe', values],
                  'b tint\ncond 1 node.name == "head"\nc\np node.color\np node.color != .blue\np node.next == null\n'
                  'cond 1 node.color == .blue\nc\np node.name\np node.next == null\nc\n')
    check('条件断点和文字、枚举成员、null 比', out,
          r'breakpoint 1, values\.tint .*node\.color: values\.Color = \.green.*: bool = true.*: bool = false'
          r'.*breakpoint 1, values\.tint .*node\.name: \[\]const u8 = "tail" len=4.*: bool = true.*exited with code 0')
    assert out.count('breakpoint 1, values.tint') == 2, out
    # 算式：小数、! and or、as、?? 和 catch、切出一段；条件写复合的；列断点时带着落在哪一行、什么条件
    out = session(['--batch', '--exe', values],
                  'b values.bsl:37\ncond 1 node.name == "head" and maybe > 3 and !(nums.len == 0)\nbreaks\nc\n'
                  'p node.weight * 2\np node.weight + maybe\np maybe as f64 / 2\np (node.weight * 3) as i32\np !flags.a\n'
                  'p none ?? 7\np bad catch -1\np good catch -1\np nums[0..2]\np nums[1..]\n'
                  'p node.weight > 1.0 and color == .blue\nframe 1\np grid[0..1]\np a\nframe 0\nc\n')
    check('算式里的小数、逻辑、类型转换、?? 和 catch、切出一段；复合的条件；断点带着落点', out,
          r'breakpoint 1 at 0x[0-9a-f]+ values\.bsl:37 \(values\.visit\), hits 0, ignore 0, if node\.name == "head" and'
          r'.*node\.weight \* 2: f64 = 3.*node\.weight \+ maybe: f64 = 10\.5.*: f64 = 4\.5.*: i64 = 4.*!flags\.a: bool = true'
          r'.*none \?\? 7: i64 = 7.*bad catch -1: i64 = -1.*good catch -1: i64 = 8.*nums\[0\.\.2\]: \[\]const i32 = \[4, 5\]'
          r'.*nums\[1\.\.\]: \[\]const i32 = \[5\].*: bool = true.*grid\[0\.\.1\]: \[\]\[3\]u8 = \[\[1, 2, 3\]\]'
          r'.*a: \S*Allocator = \w+ at 0x[0-9a-f]+\s.*exited with code 0')  # 接口值：里面是哪种类型、在哪
    # 位运算和移位（优先级照语言的：比比较紧）、is / is not、路径里的 .!、拿能改的切片调收只读切片的函数
    out = session(['--batch', '--exe', values],
                  'b values.bsl:37\nc\np maybe & 12\np 1 << flags.n\np maybe >> 1 | 16 ^ 3\np ~maybe\np maybe & 1 != 0\n'
                  'p shape is .rect\np shape is not .circle\np color is .red\np maybe.! + 1\np node\np node.next\n'
                  'p #tag_name(shape)\np #tag_name(color)\np nums.len()\np node.name.len()\n'
                  + ('' if apple else 'frame 1\np tally(nums.items)\nframe 0\n') + 'c\n')
    check('算式里的位运算、移位、is / is not、.!；指针带着指的内容（一层）；没编进程序的 .len()、#tag_name；切片只差 const 也能当参数', out,
          r'maybe & 12: i64 = 8.*1 << flags\.n: i64 = 32.*maybe >> 1 \| 16 \^ 3: i64 = 23.*~maybe: i64 = -10'
          r'.*maybe & 1 != 0: bool = true.*shape is \.rect: bool = true.*shape is not \.circle: bool = true'
          r'.*color is \.red: bool = false.*maybe\.! \+ 1: i64 = 10'
          r'.*node: \*(values\.)?Node = 0x[0-9a-f]+ -> \{ name = "head" len=4, next = 0x[0-9a-f]+, color = \.green, weight = 1\.5 \}'
          r'.*node\.next: \?\*(values\.)?Node = 0x[0-9a-f]+ -> \{ name = "tail" len=4, next = null, color = \.blue, weight = 1\.5 \}'
          r'.*#tag_name\(shape\): \[\]const u8 = "rect" len=4.*#tag_name\(color\): \[\]const u8 = "blue" len=4'
          r'.*nums\.len\(\): usize = 2.*node\.name\.len\(\): usize = 4'
          + ('' if apple else r'.*tally\(nums\.items\): i32 = 9') + r'.*exited with code 0')
    # 哈希表按键取、List 直接取第几个、下标是算式；没编进程序的 get / contains（调试器自己一格一格找）
    out = session(['--batch', '--exe', values],
                  'b values.bsl:117\nc\np ages["tail"]\np ages["head"] + ages["tail"]\np ids[7]\np names[1]\np names[at - 1]\n'
                  'p ages[names[1]]\np ages.get("head")\np ages.get("nobody")\np ages.contains("tail")\np ids.contains(8)\nc\n')
    check('哈希表按键取（字符串、整数的键），List 直接取第几个，下标是算式；没编进程序的 get / contains', out,
          r'ages\["tail"\]: u32 = 47.*: i64 = 78.*ids\[7\]: \[\]const u8 = "seven" len=5.*names\[1\]: \[\]const u8 = "tail" len=4'
          r'.*names\[at - 1\]: \[\]const u8 = "head" len=4.*ages\[names\[1\]\]: u32 = 47.*ages\.get\("head"\): \?u32 = 31'
          r'.*ages\.get\("nobody"\): \?u32 = null.*ages\.contains\("tail"\): bool = true.*ids\.contains\(8\): bool = false'
          r'.*exited with code 0')
    # 算式里夹着调用：调试器自己答的（.len()、.get、.contains）哪里都行，条件里也行；程序里的函数只在人敲的式子里调
    out = session(['--batch', '--exe', values],
                  'b values.bsl:117\ncond 1 names.len() == 2 and ages.contains("tail")\nc\np names[names.len() - 1]\n'
                  'p ages.get("tail") - ages.get("head")\np names.len() * 2 + ids.len()\n'
                  + ('' if apple else 'frame 1\np tally(nums.items) * nums.len() + 1\nframe 0\n') + 'c\n')
    check('算式里夹着调用：下标、加减里的 .len() / .get，条件里的 .len() / .contains；程序里的函数夹在式子里', out,
          r'breakpoint 1, values\.lookup.*names\[names\.len\(\) - 1\]: \[\]const u8 = "tail" len=4'
          r'.*ages\.get\("tail"\) - ages\.get\("head"\): i64 = 16.*names\.len\(\) \* 2 \+ ids\.len\(\): i64 = 5'
          + ('' if apple else r'.*tally\(nums\.items\) \* nums\.len\(\) \+ 1: i64 = 19') + r'.*exited with code 0')
    # 改值：可空写上值和 null、枚举成员、浮点、经指针的字段、全局变量、局部变量；程序接着用改过的值算（109 = 100 + 0 + 0 + 7 + 2）
    out = session(['--batch', '--exe', values],
                  'b values.bsl:37\nc\nset maybe = 4\nset maybe = null\nset none = maybe + 7\nset color = .red\n'
                  'set node.weight = 2.5\nset node.next.color = .green\nset counter = counter * 10\nset seen = 100\n'
                  'set flags.n = 3\np flags\np node.next.color\nc\n')
    check('改变量的值，程序照改过的接着跑', out,
          r'maybe: \?i32 = 4.*maybe: \?i32 = null.*none: \?i32 = 7.*color: values\.Color = \.red.*node\.weight: f64 = 2\.5'
          r'.*node\.next\.color: values\.Color = \.green.*counter: u32 = 40.*seen: (usize|u64) = 100'
          r'.*flags\.n: u\d+ = 3.*flags: values\.Flags = \{ a = false, b = true, n = 3 \}'  # 位域：旁边的两位没动
          r'.*node\.next\.color: values\.Color = \.green.*\n109 42 .*exited with code 0')
    # 改不了的说清楚为什么（脚本里出错就结束，所以这几条走交互的）
    # jump：执行点挪回 36 行，37 行的断点又停一次，36 行的 counter += 1 多做了一遍；别的函数里的行不行
    if sys.platform != 'darwin':  # macOS 上还没验证
        out = session(['--exe', values], 'b values.bsl:37\nc\njump values.bsl:47\njump 36\nc\np counter\nbreaks\ndelete 1\nc\n')
        check('把执行点挪到同一个函数的另一行', out,
              r'breakpoint 1, values\.visit .*error: that line is in another function.*next: values\.bsl:36 \(values\.visit\).*-> 36 '
              r'.*breakpoint 1, values\.visit .*values\.bsl:37.*counter: u32 = 5.*hits 2.*exited with code 0')
    # complete：局部变量、形参，穿过指针的字段，联合现在装着的那一种，程序自己的函数
    out = session(['--exe', values], 'b values.bsl:37\nc\ncomplete no\ncomplete node.\ncomplete 1 + node.next.co\ncomplete shape.\n'
                                     'complete nums.l\ncomplete sha\ncomplete "no\ncomplete node.zz\nq\n')
    check('打了一半的式子能接成什么', out,
          r'node: \*(values\.)?Node\n.*none: \?i32\n.*node\.name: \[\]const u8\n.*node\.next: \?\*(values\.)?Node\n'
          r'.*1 \+ node\.next\.color: (values\.)?Color\n.*shape\.rect: [^\n]*\n.*nums\.len: \w+\n.*shape: (values\.)?Shape\n.*shade\(\n'
          r'.*nothing to complete\n.*nothing to complete')
    out = session(['--exe', values],
                  'b values.bsl:37\nc\nset flags.n = 64\nset color = .purple\nset shape = 1\nset nums[1] = 300000000000\nq\n')
    check('改不了的值：位域装不下、没有的枚举成员、联合、装不下', out,
          r"error: the value doesn't fit.*error: no such enum member.*error: only numbers.*error: the value doesn't fit")
    if sys.platform != 'darwin':  # 调用被调试程序里的函数：Windows、Linux 的 x86_64（std/diag/debugger/call.bsl）
        out = session(['--batch', '--exe', values],
                      'b values.bsl:37\nc\np shade(node)\np tint(node.next)\np check(4)\np check(20)\np done(-1)\n'
                      'p twice(i32)(21)\np twice(f64)(1.25)\np visit(node, shape, color, maybe, none, flags, nums)\n'
                      'p counter\nbt\nc\n')
        check('调用程序里的函数：指针、可空的指针、错误、泛型的实例，联合、位域、切片当参数；调完栈原样、照常跑完', out,
              r'value shade\(node\): u32 = 11.*tint\(node\.next\): u32 = 2.*check\(4\): !i32 = 8'
              r'.*check\(20\): !i32 = error\.too_big.*done\(-1\): !void = error\.negative'
              r'.*twice\(i32\)\(21\): i32 = 42.*twice\(f64\)\(1\.25\): f64 = 2\.5.*nums\): (usize|u64) = 27'
              r'.*counter: u32 = 5.*#0 values\.visit .*values\.bsl:37.*#1 values\.main.*\n27 42 .*exited with code 0')
        out = session(['--exe', values], 'b values.bsl:37\nc\np twice(4)\np nothing(1)\np shade()\np shade(color)\nq\n')
        check('调不了的函数说清楚为什么：有几个同名的、没有、参数个数不对、参数给的不是那种值', out,
              r"error: more than one function.*error: no such function.*error: wrong number.*error: can't pass this value")
    out = session(['--batch', '--exe', values], 'b apply\nc\nlocals\np hook.run\nc\n')
    check('函数指针显示它指的函数：*fn、?*fn、结构体的字段', out,
          r'f: \*fn \(\*(values\.)?Node\) u32 = 0x[0-9a-f]+ \(fn values\.shade\).*spare: \?\*fn \(\*Node\) u32 = 0x[0-9a-f]+ \(fn values\.dim\)'
          r'.*hook: values\.Hook = \{ run = 0x[0-9a-f]+ \(fn values\.shade\), label = "h" len=1 \}'
          r'.*node: \*(values\.)?Node = 0x[0-9a-f]+ -> \{ name = "tail" len=4, next = null, [^\n]*\}\n.*hook\.run: \*fn \(\*(values\.)?Node\) u32 = 0x[0-9a-f]+ \(fn values\.shade\).*exited with code 0')

    # 优化后的 C 参数用寄存器传递。Apple 的叶函数也保留帧记录，供跨库回溯。
    common = [clang, '-g', '-O1', '-fno-omit-frame-pointer']
    if sys.platform == 'darwin':
        lib = os.path.join(OUT, 'bridge.dylib')
        obj = os.path.join(OUT, 'bridge.o')
        sdk = subprocess.check_output(['xcrun', '--show-sdk-path'], text=True, timeout=30).strip()
        apple_flags = ['--target=arm64-apple-macosx13.0', '-isysroot', sdk]
        subprocess.run([*common, *apple_flags, '-gdwarf-4', '-mno-omit-leaf-frame-pointer',
                        '-c', 'tests/debug/bridge.c', '-o', obj], cwd=ROOT, check=True, timeout=60)
        subprocess.run([clang, *apple_flags, '-dynamiclib', obj, '-o', lib], cwd=ROOT, check=True, timeout=60)
        subprocess.run(['xcrun', 'dsymutil', lib], cwd=ROOT, check=True, timeout=60)
    else:
        windows = sys.platform == 'win32'
        lib = os.path.join(OUT, 'bridge.dll' if windows else 'bridge.so')
        flags = ['-gcodeview', '-Wl,--strip-debug', '-Wl,--pdb=' + os.path.join(OUT, 'bridge-lib.pdb')] if windows else ['-fPIC', '-gdwarf-5']
        subprocess.run([*common, '-shared', *flags, 'tests/debug/bridge.c', '-o', lib],
                       cwd=ROOT, check=True, timeout=60)
    bridge = build(basalt, 'tests/debug/bridge/bridge.bsl')
    args = ['--batch', '--exe', bridge, '--', lib]
    out = session(args, 'b before_call\nc\nb bridge_add\nc\np value\nbt\nframe 1\np value\nframe 0\nfinish\nc\n')
    check('跨动态库断点、寄存器形参、切帧和返回', out,
          r'breakpoint 2, bridge_add .*bridge\.c:9.*param value: (i32|int) = 40.*#1 .*before_call .*bridge\.bsl:8.*param value: i32 = 40.*before_call .*bridge\.bsl:8.*exited with code 0')
    if sys.platform != 'darwin':
        out = session(args, 'b before_call\nc\nb bridge_add\np bridge_add(5)\np bridge_add(value)\ndelete 2\nc\n')
        check('调用动态库里的 C 函数；它里面的断点在调用时不停', out,
              r'bridge_add\(5\): (i32|int) = 7.*bridge_add\(value\): (i32|int) = 42.*exited with code 0')
    out = session(args, 'b before_call\nc\nb bridge.c:10\nc\np increment\nc\n')
    check('动态库里的源码行断点和局部变量', out, r'bridge\.c:10.*increment: (i32|int) = 2.*exited with code 0')


# 看机器那一层：命令行的 into NAME、reg、x、disas，和编辑器协议里的寄存器一栏、readMemory、disassemble、指令断点、stepInTargets。
# machine.bsl：26 行是 draw(size(4), tint(7), name)，18 行是 draw 的体
def machine_cli(basalt, exe):
    script = ('b machine.bsl:26\nc\ninto draw\nlocals\nreg rip\nreg nope\nx name\nx rsp + 8 16\nx c\nx 0x10\ndisas\n'
              'disas size 4\nup\nreg rbx\nx data\nq\n')
    r = subprocess.run([basalt, 'debug', '--exe', exe], input=script, capture_output=True, cwd=ROOT, text=True,
                       encoding='utf-8', errors='replace', timeout=60)
    out = r.stdout
    check('一行里几个调用，挑着步入 draw（size、tint 跑过去）', out, r'machine\.main .*machine\.bsl:26.*machine\.draw .*machine\.bsl:18')
    check('进去以后参数都读得到', out, r'param n: u32 = 8.*c: machine\.Color = \{ r = 7, g = 8, b = 9 \}.*"hello, basalt" len=13')
    check('寄存器带着在哪个函数里；没有的说清楚', out, r"rip    = 0x[0-9a-f]+ \(\d+\)  <machine\.draw \+ 0x[0-9a-f]+>.*error: no register 'nope'")
    check('切片看它的元素、栈顶往上看 16 个字节', out,
          r'68 65 6c 6c 6f 2c 20 62  61 73 61 6c 74 +\|hello, basalt\|.*0x[0-9a-f]+ ( [0-9a-f]{2}){8} ( [0-9a-f]{2}){8}  \|.{16}\|')
    check('结构体看它自己；读不到的说一声', out, r"07 08 09 +\|\.\.\.\|.*error: can't read memory at 0x10")
    check('反汇编标着源码行和停着的那条', out,
          r'machine\.bsl:17 \(machine\.draw\).*<\+0x0>  push rbp.*machine\.bsl:18 \(machine\.draw\)\s+=> 0x[0-9a-f]+ <\+0x[0-9a-f]+>')
    check('按名字反汇编；调用后面写着函数名', out, r'machine\.bsl:7 \(machine\.size\).*call bs_panic|machine\.bsl:7 \(machine\.size\)')
    check('外层看得到调用前后不变的寄存器、自己的数组', out, r'#1 machine\.main.*rbx    = 0x.*09 00 00 00 07 00 00 00  03 00 00 00 04 00 00 00')


def memory_command(basalt):
    """basalt profile --memory：占得最多的那一刻是谁要的；hoard.bsl 里 hold 一直占着 6 MB，burst 最多要 20 块 1 MB"""
    path = os.path.join(OUT, 'hoard.json')
    r = subprocess.run([basalt, 'profile', 'tests/debug/hoard.bsl', '--memory=' + path], capture_output=True, cwd=ROOT,
                       text=True, encoding='utf-8', errors='replace', timeout=120)
    check('说得出最多占多少、是谁要的', r.stdout, r'memory: 2\d(\.\d)? MB at the peak.*hoard\.burst')
    with open(path, encoding='utf-8') as f:
        d = json.load(f)
    mb = 1 << 20
    burst = sum(x['live'] for x in d['sites'] if x['frames'][0]['name'] == 'hoard.burst')
    line = [v for _, v in d['held']]
    ok = (20 * mb < d['peak']['held'] <= 27 * mb and burst >= 14 * mb and line[-1] < 8 * mb
          and max(line) >= d['peak']['held'] and [t for t, _ in d['held']] == sorted(t for t, _ in d['held'])
          and all(x['frames'][0]['file'].endswith('hoard.bsl') for x in d['sites'] if x['frames'][0]['name'].startswith('hoard.')))
    check('写出来的占用线和那一刻的几处对得上', 'ok' if ok else json.dumps(d)[:600], '^ok')


def profile_command(basalt):
    """basalt profile：源码编了就跑、采到结束；表、调用树、.cpuprofile（几个线程各在自己名字的节点底下，歇着的那段是 (idle)）"""
    path = os.path.join(OUT, 'hot.cpuprofile')
    r = subprocess.run([basalt, 'profile', 'tests/debug/hot.bsl', '--tree', '--cpuprofile=' + path], capture_output=True,
                       cwd=ROOT, text=True, encoding='utf-8', errors='replace', timeout=120)
    check('采到程序自己结束，时间多半在 mix 和 stir', r.stdout, r'done true.*stacks of running threads.*hot\.(mix|stir)')
    with open(path, encoding='utf-8') as f:
        d = json.load(f)
    nodes = {n['id']: n for n in d['nodes']}
    hits, idle = {}, 0
    for i, delta in zip(d['samples'], d['timeDeltas']):
        hits[i] = hits.get(i, 0) + 1
    calls = lambda top: [top] + [x for k in top['children'] for x in calls(nodes[k])]
    root = nodes[1]
    named = {nodes[k]['callFrame']['functionName']: calls(nodes[k]) for k in root['children']}
    own = lambda tree, name: sum(n['hitCount'] for n in tree if n['callFrame']['functionName'] == name)
    ok = (root['callFrame']['functionName'] == '(root)' and set(named) == {'main thread', 'stirrer', '(idle)'}
          and own(named['main thread'], 'hot.mix') > own(named['stirrer'], 'hot.stir') > 30  # 一毫秒采一次、转 300 毫秒：机器忙时采不满
          and all(hits.get(n['id'], 0) == n['hitCount'] for n in d['nodes'] if n['callFrame']['functionName'] != '(idle)'))
    check('.cpuprofile：两个线程各在自己名字底下，次数和样本对得上', 'ok' if ok else json.dumps({k: [own(v, 'hot.mix'), own(v, 'hot.stir')] for k, v in named.items()}), '^ok')
    mix = next(n for n in named['main thread'] if n['callFrame']['functionName'] == 'hot.mix')
    lines = {t['line'] for t in mix['positionTicks'] if t['ticks']}
    ok = mix['callFrame']['url'].endswith('tests/debug/hot.bsl') and lines <= set(range(8, 14)) and mix['callFrame']['lineNumber'] + 1 in lines
    check('它知道在哪个文件、哪几行', 'ok' if ok else str((mix['callFrame'], lines)), '^ok')
    at, last, gap = 0, None, 0
    for i, delta in zip(d['samples'], d['timeDeltas']):
        if last == '(idle)':
            gap = max(gap, delta)
        at, last = at + delta, nodes[i]['callFrame']['functionName']
    check('中间歇着的 0.2 秒记成 (idle)', 'ok' if 100_000 < gap < 1_000_000 else str(gap), '^ok')


def visit(basalt):
    """附加到正在跑的进程：basalt debug <进程号>、DAP 的 attach；放手以后它接着跑，自己走到头"""
    exe = build(basalt, 'tests/debug/visit.bsl')
    # Linux 上 ptrace_scope 是 1 时（Ubuntu、GitHub 的机器）只许附加到自己的子进程：这个目标自己声明谁都行
    # （PR_SET_PTRACER、PR_SET_PTRACER_ANY）
    anyone = (lambda: ctypes.CDLL(None).prctl(0x59616d61, ctypes.c_ulong(-1), 0, 0, 0)) if sys.platform == 'linux' else None
    p = subprocess.Popen([exe], cwd=ROOT, stdout=subprocess.PIPE, text=True, encoding='utf-8', preexec_fn=anyone)
    watchdog = threading.Timer(60, p.kill)
    watchdog.start()

    def debug(*commands):
        r = subprocess.run([basalt, 'debug', str(p.pid), '--batch'], cwd=ROOT, input='\n'.join(commands) + '\n', text=True,
                           encoding='utf-8', errors='replace', stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30)
        return r.stdout

    try:
        assert p.stdout.readline().strip() == 'ready'
        out = debug('b tick', 'c', 'p n', 'bt', 'n', 'p twice', 'q')  # 断点还在、停在单步以后就走
        check('按进程号附加：断点、变量、调用栈、单步', out, r'breakpoint 1, visit\.tick.*visit\.bsl:9.*[1-9]\d*\s.*#1 visit\.main.*visit\.bsl:20.*visit\.bsl:10.*[1-9]\d*')
        check('放手以后它还在跑', 'running' if p.poll() is None else str(p.poll()), '^running$')
        dap(basalt, str(p.pid), attach=True)
        check('DAP 断开以后它还在跑', 'running' if p.poll() is None else str(p.poll()), '^running$')
        debug('set stop = true', 'q')
        rest, _ = p.communicate(timeout=20)
        check('它自己走到头，退出码 0', f'{rest.strip()} / {p.returncode}', r'^left on its own, went around: true / 0$')
        out = debug('q')
        check('已经没有的进程说得清', out, r"can't attach to \d+: there's no such process")
    finally:
        watchdog.cancel()
        if p.poll() is None:
            p.kill()


def machine_dap(request, event, src):
    line = 26
    assert request('setBreakpoints', source=src, breakpoints=[{'line': line}])['breakpoints'][0]['verified']
    request('configurationDone')
    tid = event('stopped')['threadId']
    top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
    # 挑着步入
    targets = {t['label']: t['id'] for t in request('stepInTargets', frameId=top['id'])['targets']}
    assert list(targets) == ['draw', 'size', 'tint'], targets
    request('stepIn', threadId=tid, targetId=targets['draw'])
    assert event('stopped')['reason'] == 'step'
    top = request('stackTrace', threadId=tid, levels=2)['stackFrames'][0]
    assert top['name'] == 'machine.draw' and top['line'] == 18, top
    # 寄存器单独一栏
    scopes = request('scopes', frameId=top['id'])['scopes']
    assert [s['name'] for s in scopes] == ['Locals', 'Registers'] and scopes[1]['expensive'], scopes
    regs = {r['name']: r['value'] for r in request('variables', variablesReference=scopes[1]['variablesReference'])['variables']}
    pc = top['instructionPointerReference']
    assert regs['rip'].startswith(pc + '  machine.draw') and len(regs) == 18, regs
    # 内存：从变量那里看
    names = {v['name']: v for v in request('variables', variablesReference=scopes[0]['variablesReference'])['variables']}
    got = request('readMemory', memoryReference=names['name']['memoryReference'], count=13)
    assert base64.b64decode(got['data']) == b'hello, basalt' and 'unreadableBytes' not in got, got
    n = names['n']['memoryReference']
    assert request('writeMemory', memoryReference=n, data=base64.b64encode(b'\x05\0\0\0').decode())['bytesWritten'] == 4
    assert request('evaluate', frameId=top['id'], expression='n')['result'] == '5'
    assert request('readMemory', memoryReference='0x10', count=4)['unreadableBytes'] == 4
    # 反汇编：停着的那条往前 3 条、一共 8 条；断点写进去的字节不该露出来
    code = request('disassemble', memoryReference=pc, instructionOffset=-3, instructionCount=8)['instructions']
    assert len(code) == 8 and code[3]['address'] == pc and code[3]['line'] == 18, code
    assert all(c['instruction'] for c in code) and code[3]['location']['path'].endswith('machine.bsl'), code
    far = request('disassemble', memoryReference=pc, instructionOffset=-200, instructionCount=4)['instructions']
    assert len(far) == 4 and far[0]['presentationHint'] == 'invalid', far
    # 在后面那条指令上下断点，跑到它；按指令走一步正好是下一条
    at = request('setInstructionBreakpoints', breakpoints=[{'instructionReference': code[4]['address']}, {'instructionReference': 'zz'}])
    assert [b['verified'] for b in at['breakpoints']] == [True, False], at
    request('continue', threadId=tid)
    assert event('stopped')['reason'] == 'breakpoint'
    here = lambda: request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]['instructionPointerReference']
    assert here() == code[4]['address']
    request('setInstructionBreakpoints', breakpoints=[])
    request('next', threadId=tid, granularity='instruction')
    assert event('stopped')['reason'] == 'step' and here() == code[5]['address']
    request('setBreakpoints', source=src, breakpoints=[])
    request('continue', threadId=tid)


def dap(basalt, hello, interrupt=False, inlined=None, coroutine=False, values=False, panic=False, feed=False, machine=False,
        attach=False):
    # 双向读写，每一步都等回复或事件；有普通文本混进标准输出就会破坏分帧。
    p = subprocess.Popen([basalt, 'dap'], cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    watchdog = threading.Timer(45, p.kill)
    watchdog.start()
    seq = 0
    received = 0
    output = []

    def read(include_output=False):
        nonlocal received
        while True:
            header = p.stdout.readline()
            assert header.startswith(b'Content-Length:'), header
            size = int(header.split(b':')[1])
            assert p.stdout.readline() == b'\r\n'
            data = json.loads(p.stdout.read(size))
            received += 1
            assert data['seq'] == received, data
            if include_output or data.get('event') != 'output':
                return data
            output.append(data['body']['output'])

    def request(command, ok=True, **args):
        nonlocal seq
        seq += 1
        raw = json.dumps(dict(type='request', seq=seq, command=command, arguments=args)).encode()
        p.stdin.write(b'Content-Length: %d\r\n\r\n' % len(raw) + raw)
        p.stdin.flush()
        msg = read()
        assert msg['type'] == 'response' and msg['request_seq'] == seq and msg['command'] == command, msg
        assert msg['success'] == ok, msg
        return msg.get('body', {})

    def event(name):
        msg = read()
        assert msg.get('event') == name, msg
        return msg.get('body', {})

    try:
        assert request('initialize', adapterID='basalt')['supportsConfigurationDoneRequest']
        if attach:  # hello 是进程号
            request('attach', ok=False, processId='nobody')
            request('attach', processId=hello)
            event('initialized')
            src = {'path': os.path.join(ROOT, 'tests', 'debug', 'visit.bsl')}
            assert request('setBreakpoints', source=src, breakpoints=[{'line': 10}])['breakpoints'][0]['verified']
            request('configurationDone')
            stop = event('stopped')
            assert stop['reason'] == 'breakpoint', stop
            frames = request('stackTrace', threadId=stop['threadId'])['stackFrames']
            assert frames[0]['line'] == 10 and frames[1]['name'].endswith('main'), frames
            twice = int(request('evaluate', expression='twice', frameId=frames[0]['id'])['result'])
            assert twice > 0 and twice % 2 == 0, twice
            request('setBreakpoints', source=src, breakpoints=[])
            request('continue', threadId=stop['threadId'])
            request('pause', threadId=stop['threadId'])
            stop = event('stopped')
            assert stop['reason'] == 'pause', stop
            assert any(f['name'].endswith('main') for f in request('stackTrace', threadId=stop['threadId'])['stackFrames'])
            request('disconnect')
            event('terminated')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 附加到正在跑的进程：断点、求值、暂停（停在它自己的线程上）、断开')
            return
        if feed:  # arguments.bsl echo：调试控制台里 “> 文本” 是给程序的一行输入，“>eof” 关掉它的输入
            def wait_output(text):
                while text not in ''.join(output):
                    packet = read(True)
                    assert packet['event'] == 'output', packet
                    output.append(packet['body']['output'])

            request('launch', program=hello, cwd=ROOT, args=['echo'])
            event('initialized')
            request('configurationDone')
            wait_output('ready')
            assert request('evaluate', context='repl', expression='> hello there')['result'] == 'sent 12 bytes'
            wait_output('got hello there')
            assert request('evaluate', context='repl', expression='>second')['result'] == 'sent 7 bytes'
            wait_output('got second')
            request('evaluate', ok=False, context='watch', expression='> not from the console')  # 只有控制台里敲的算
            assert 'closed' in request('evaluate', context='repl', expression='>eof')['result']
            assert event('exited')['exitCode'] == 9
            assert 'end of input' in ''.join(output), output
            event('terminated')
            request('evaluate', ok=False, context='repl', expression='> too late')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 在调试控制台里给程序的标准输入写行、关掉')
            return
        if interrupt:
            request('launch', program=hello, cwd=ROOT, args=['wait'])
            event('initialized')
            request('configurationDone')
            while 'ready' not in ''.join(output):
                packet = read(True)
                assert packet['event'] == 'output', packet
                output.append(packet['body']['output'])
            tid = request('threads')['threads'][0]['id']
            request('setFunctionBreakpoints', breakpoints=[])
            request('pause', threadId=tid)
            stop = event('stopped')
            assert stop['reason'] == 'pause', stop
            request('continue', threadId=stop['threadId'])
            request('disconnect')
            event('terminated')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 在程序运行中改断点、暂停、继续和终止')
            return
        request('launch', program=hello, cwd=ROOT, args=[])
        event('initialized')
        if machine:
            machine_dap(request, event, {'path': os.path.join(ROOT, 'tests', 'debug', 'machine.bsl')})
            assert event('exited')['exitCode'] == 0
            assert ''.join(output).strip() == '25 7', output  # n 改成了 5：5 + 7 + 13
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 挑着步入、看寄存器、读写内存、反汇编、在一条指令上下断点')
            return
        if panic:  # div_zero.bsl：panic 时停住，说的是 panic 的话；运行时里的几层标成次要的，第一层不次要的是出事的那一行
            request('configurationDone')
            stop = event('stopped')
            assert stop['reason'] == 'exception' and stop['description'] == 'panic: division by zero', stop
            frames = request('stackTrace', threadId=stop['threadId'])['stackFrames']
            assert frames[0].get('presentationHint') == 'subtle' and frames[0]['name'] == 'bs_stop_in_debugger', frames[0]
            assert frames[0]['source'].get('presentationHint') == 'deemphasize', frames[0]
            first = next(f for f in frames if f.get('presentationHint') != 'subtle')
            assert first['name'].endswith('div') and first['line'] == 9 and 'presentationHint' not in first['source'], first
            info = request('exceptionInfo', threadId=stop['threadId'])
            assert info['exceptionId'] == 'panic' and info['description'] == 'panic: division by zero', info
            ref = request('scopes', frameId=first['id'])['scopes'][0]['variablesReference']
            shown = {v['name']: v['value'] for v in request('variables', variablesReference=ref)['variables']}
            assert shown == {'a': '7', 'b': '0'}, shown
            request('disconnect')
            event('terminated')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 在 panic 时停住：原因是 panic 的话，调用栈指到出事的那一行')
            return
        if values:  # values.bsl 的 37 行：编辑器里点开指针、可空的指针、联合看到的是里面的字段
            src = {'path': os.path.join(ROOT, 'tests', 'debug', 'values.bsl')}
            assert request('setBreakpoints', source=src, breakpoints=[{'line': 37}])['breakpoints'][0]['verified']
            request('configurationDone')
            tid = event('stopped')['threadId']
            top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
            ref = request('scopes', frameId=top['id'])['scopes'][0]['variablesReference']
            shown = {v['name']: v for v in request('variables', variablesReference=ref)['variables']}
            kids = lambda v: {k['name']: k for k in request('variables', variablesReference=v['variablesReference'])['variables']}
            node = kids(shown['node'])
            assert node['name']['value'] == '"head" len=4' and node['color']['value'] == '.green', node
            assert kids(node['next'])['name']['value'] == '"tail" len=4'
            assert [(k, v['value']) for k, v in kids(shown['shape']).items()] == [('w', '2'), ('h', '3')], shown['shape']
            assert shown['maybe']['value'] == '9' and shown['maybe']['variablesReference'] == 0, shown['maybe']
            assert shown['none']['value'] == 'null' and shown['wrong']['value'] == 'error.negative', shown
            assert [k['value'] for k in kids(shown['nums']).values()][-2:] == ['4', '5'], kids(shown['nums'])
            assert request('evaluate', frameId=top['id'], expression='node.next.color')['result'] == '.blue'
            assert request('evaluate', frameId=top['id'], expression='node.color + maybe')['result'] == '10'
            # 编辑器里开了“显示为十六进制”
            assert request('evaluate', frameId=top['id'], expression='maybe + 7', format={'hex': True})['result'] == '0x10'
            inhex = {v['name']: v['value'] for v in request('variables', variablesReference=ref, format={'hex': True})['variables']}
            assert inhex['maybe'] == '0x9' and inhex['none'] == 'null', inhex
            if sys.platform != 'darwin':  # 调试控制台里敲的才去调函数；监视、悬停是编辑器自己算的，不调
                called = request('evaluate', frameId=top['id'], context='repl', expression='shade(node)')
                assert called['result'] == '11' and called['type'] == 'u32', called
                request('evaluate', ok=False, frameId=top['id'], context='watch', expression='shade(node)')
                request('evaluate', ok=False, frameId=top['id'], context='hover', expression='shade(node)')
                request('evaluate', ok=False, frameId=top['id'], context='repl', expression='shade()')
            # 编辑器里改值：局部变量、点开的值里的字段、按路径
            assert request('setVariable', variablesReference=ref, name='maybe', value='maybe - 4')['value'] == '5'
            assert request('setVariable', variablesReference=shown['node']['variablesReference'], name='weight',
                           value='0.25')['value'] == '0.25'
            assert request('setExpression', frameId=top['id'], expression='node.next.color', value='.red')['value'] == '.red'
            assert request('evaluate', frameId=top['id'], expression='node.next.color + maybe')['result'] == '5'
            assert kids(shown['node'])['weight']['value'] == '0.25'
            # 补全：打了一半的那几个字从哪一列起、几个字
            words = lambda s: {w['label']: w for w in request('completions', frameId=top['id'], text=s, column=len(s) + 1)['targets']}
            assert set(words('node.')) == {'name', 'next', 'color', 'weight'}, words('node.')
            half = words('seen + node.ne')
            assert set(half) == {'next'} and (half['next']['start'], half['next']['length'], half['next']['type']) == (13, 2, 'field'), half
            assert words('ma')['maybe']['type'] == 'variable' and words('shad')['shade(']['type'] == 'function'
            if sys.platform != 'darwin':  # 执行点挪回上一行：停下的原因是 goto，原来的栈帧作废，接着跑又到断点（macOS 上没验证过）
                assert request('gotoTargets', source=src, line=47)['targets'] == []  # 别的函数里
                moved = request('gotoTargets', source=src, line=36)['targets']
                assert [m['line'] for m in moved] == [36], moved
                request('goto', threadId=tid, targetId=moved[0]['id'])
                assert event('stopped')['reason'] == 'goto'
                request('scopes', ok=False, frameId=top['id'])
                assert request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]['line'] == 36
                request('goto', ok=False, threadId=tid, targetId=moved[0]['id'])
                request('continue', threadId=tid)
                assert event('stopped')['reason'] == 'breakpoint'
                top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
                assert top['line'] == 37, top
                ref = request('scopes', frameId=top['id'])['scopes'][0]['variablesReference']
            request('setBreakpoints', source=src, breakpoints=[])
            if sys.platform != 'darwin':  # 数据断点：盯着 seen，这一行写完它就停（macOS 上没验证过）
                info = request('dataBreakpointInfo', variablesReference=ref, name='seen')
                assert info['dataId'] and info['accessTypes'] == ['write', 'readWrite'], info
                assert 'dataId' not in request('dataBreakpointInfo', variablesReference=ref, name='shape')  # 联合：不是一个数
                assert request('dataBreakpointInfo', frameId=top['id'], name='node.next.color')['dataId']  # 按路径
                assert 'dataId' not in request('dataBreakpointInfo', frameId=top['id'], name='nope')
                set_ = request('setDataBreakpoints', breakpoints=[{'dataId': info['dataId']}, {'dataId': 'zz'}])
                assert [b['verified'] for b in set_['breakpoints']] == [True, False], set_
                request('continue', threadId=tid)
                hit = event('stopped')
                assert hit['reason'] == 'data breakpoint', hit
                at = request('stackTrace', threadId=hit['threadId'], levels=1)['stackFrames'][0]
                assert at['line'] == 38, at  # 37 行的 seen += … 做完了
                ref2 = request('scopes', frameId=at['id'])['scopes'][0]['variablesReference']
                seen = {v['name']: v for v in request('variables', variablesReference=ref2)['variables']}['seen']
                assert seen['value'] == '%d' % (4 + 4 + 1 + 5 + 2 + 5 + 2), seen  # 两个名字、矩形、flags.n、蓝色、maybe 改成的 5、两个数
                assert request('setDataBreakpoints', breakpoints=[])['breakpoints'] == []
                tid = hit['threadId']
            request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 展开指针、可空和联合，求值穿过它们')
            return
        if coroutine:
            src = {'path': os.path.join(ROOT, 'tests', 'debug', 'coroutine.bsl')}
            lines = (8, 10)
            bps = request('setBreakpoints', source=src, breakpoints=[{'line': n} for n in lines])['breakpoints']
            assert [b['line'] for b in bps if b['verified']] == list(lines), bps
            request('configurationDone')
            for line, seed, current in [(8, 41, 42), (8, 100, 101), (10, 41, 52), (10, 100, 111)]:
                tid = event('stopped')['threadId']
                frames = request('stackTrace', threadId=tid, levels=2)['stackFrames']
                assert frames[0]['line'] == line and frames[0]['name'] == 'coroutine.pairs', frames
                ref = request('scopes', frameId=frames[0]['id'])['scopes'][0]['variablesReference']
                values = request('variables', variablesReference=ref)['variables']
                for name, value in {'seed': seed, 'current': current}.items():
                    assert [v['value'] for v in values if v['name'] == name] == [str(value)], values
                    assert request('evaluate', frameId=frames[0]['id'], expression=name)['result'] == str(value)
                if (line, seed) == (8, 100): # 另一个停在一样的地方：线程列表里有它，点开看得到它自己的变量
                    other = [x for x in request('threads')['threads'] if x['name'].startswith('coroutine: ')] # 主线程的名字就是程序名 coroutine
                    assert [x['name'] for x in other] == ['coroutine: coroutine.pairs'], other
                    parked = [f for f in request('stackTrace', threadId=other[0]['id'])['stackFrames'] if f['name'] == 'coroutine.pairs'][0]
                    assert request('evaluate', frameId=parked['id'], expression='seed')['result'] == '41'
                request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   DAP 在有栈的生成器里交错停下、读形参和跨让出的局部变量')
            return
        if inlined:
            name = 'capture'
            expected = [('leaf', 9), ('middle', 14), ('outer', 19)]
            same = ('7', '4', '2')
            second = [('outer', 20)]
            later = ('2',)
            request('setFunctionBreakpoints', breakpoints=[{'name': name}])
            request('configurationDone')
            tid = event('stopped')['threadId']
            page = request('stackTrace', threadId=tid, startFrame=1, levels=3)
            frames = page['stackFrames']
            stack = request('stackTrace', threadId=tid)
            assert page['totalFrames'] == stack['totalFrames'] and frames == stack['stackFrames'][1:4], stack
            assert [(f['name'], f['line']) for f in frames] == expected, stack
            assert len({f['id'] for f in frames}) == 3 and len({f['instructionPointerReference'] for f in frames}) == 1
            for frame, value in zip(frames, same):
                fid = frame['id']
                ref = request('scopes', frameId=fid)['scopes'][0]['variablesReference']
                locals_ = request('variables', variablesReference=ref)['variables']
                assert [v['value'] for v in locals_ if v['name'] == 'same'] == [value], locals_
                assert request('evaluate', expression='same', frameId=fid)['result'] == value
            request('continue', threadId=tid)
            tid = event('stopped')['threadId']
            request('evaluate', ok=False, expression='same', frameId=frames[0]['id'])
            callers = request('stackTrace', threadId=tid, startFrame=1, levels=len(second))['stackFrames']
            assert [(f['name'], f['line']) for f in callers] == second, callers
            for caller, value in zip(callers, later):
                assert request('evaluate', expression='same', frameId=caller['id'])['result'] == value
            request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   自研 DAP 内联栈分页、同名变量、离开内联范围及旧帧失效')
            return
        src = {'path': os.path.join(ROOT, 'tests', 'debug', 'hello.bsl')}
        bp = request('setBreakpoints', source=src, breakpoints=[{'line': 12}])['breakpoints'][0]
        assert bp['verified'] and bp['line'] == 12, bp
        request('configurationDone')
        stop = event('stopped')
        tid = stop['threadId']
        assert stop['reason'] == 'breakpoint' and stop['hitBreakpointIds'] == [bp['id']], (stop, bp)
        assert tid in [t['id'] for t in request('threads')['threads']]
        top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
        assert top['line'] == 12 and top['source']['name'] == 'hello.bsl', top
        ref = request('scopes', frameId=top['id'])['scopes'][0]['variablesReference']
        variables = request('variables', variablesReference=ref)['variables']
        assert any(v['name'] == 'total' and v['value'] == '0' for v in variables), variables
        request('evaluate', ok=False, expression='missing', frameId=top['id'])
        assert request('evaluate', expression='total', frameId=top['id'])['result'] == '0'
        string = request('evaluate', expression='name', frameId=top['id'])
        slice_ref = string['variablesReference']
        assert slice_ref > 0 and string['namedVariables'] == 2 and string['indexedVariables'] == 6, string
        fields = request('variables', variablesReference=slice_ref, filter='named')['variables']
        assert [v['name'] for v in fields] == ['ptr', 'len'] and fields[1]['value'] == '6', fields
        page = request('variables', variablesReference=slice_ref, filter='indexed', start=4, count=6)['variables']
        assert [(v['name'], v['value']) for v in page] == [('[4]', '108'), ('[5]', '116')], page
        both = request('variables', variablesReference=slice_ref, start=1, count=3)['variables']
        assert [v['name'] for v in both] == ['len', '[0]', '[1]'], both
        assert not request('variables', variablesReference=slice_ref, filter='indexed', start=6)['variables']
        assert request('evaluate', expression='name[1] + 1', frameId=top['id'])['result'] == '98'
        for bad in ('name[6]', 'name[-1]', 'name.nope'):
            request('evaluate', ok=False, expression=bad, frameId=top['id'])
        assert request('evaluate', expression='name.ptr[1]', frameId=top['id'])['result'] == '97'  # 指针照 C 的算法
        assert request('evaluate', expression='name.len', frameId=top['id'])['result'] == '6'
        assert request('evaluate', expression='(name.len + 0x2) * 3 - 10 / 2')['result'] == '19'
        assert request('evaluate', expression='total % 2 == 0')['result'] == 'true'
        for bad in ('name.len / 0', '9223372036854775807 + 1', 'f()', 'i = 1', '3 +', '(' * 80):
            request('evaluate', ok=False, expression=bad)
        request('setBreakpoints', source=src, breakpoints=[])
        for command, line in [('stepIn', 5), ('stepOut', 12), ('next', 11), ('next', 12), ('next', 11)]:
            request(command, threadId=tid)
            assert event('stopped')['reason'] == 'step'
            at = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
            assert at['line'] == line, (command, at)
            if command == 'stepIn':
                assert request('evaluate', expression='b')['result'] == '0'
        request('setFunctionBreakpoints', breakpoints=[{'name': 'add', 'condition': '(b + 1) * 2 >= 6'}])
        request('continue', threadId=tid)
        assert event('stopped')['reason'] == 'breakpoint'
        assert request('evaluate', expression='b')['result'] == '2'
        request('variables', ok=False, variablesReference=ref)
        request('variables', ok=False, variablesReference=slice_ref)
        parent = request('stackTrace', threadId=tid, startFrame=1, levels=1)['stackFrames'][0]
        assert parent['line'] == 12
        assert request('evaluate', frameId=parent['id'], expression='total')['result'] == '1'
        assert request('evaluate', frameId=parent['id'], expression='i')['result'] == '2'
        request('setFunctionBreakpoints', breakpoints=[])
        # 日志断点：到了不停，把那句话（{式子} 换成值，算不出来的原样）写到调试控制台，接着跑到退出
        # 同一行再下一个带条件的：两个各有编号、各管各的——日志的那个每次都打，条件成立的那次停在带条件的那个上
        both = request('setBreakpoints', source=src, breakpoints=[
            {'line': 12, 'logMessage': 'total is {total}, i = {i}, {nope}'}, {'line': 12, 'condition': 'i == 4'}
        ])['breakpoints']
        assert both[0]['verified'] and both[1]['verified'] and both[0]['id'] != both[1]['id'], both
        request('continue', threadId=tid)
        stop = event('stopped')
        assert stop['reason'] == 'breakpoint' and stop['hitBreakpointIds'] == [both[1]['id']], (stop, both)
        request('continue', threadId=tid)
        assert event('exited')['exitCode'] == 0
        said = ''.join(output)
        assert 'total is 3, i = 3, {nope}\n' in said and 'total is 6, i = 4, {nope}\n' in said, output
        assert 'hello, basalt: 10' in ''.join(output), output
        event('terminated')
        request('disconnect')
        assert p.wait(timeout=5) == 0
        print('ok   自研 DAP 的断点、线程、栈、变量、求值、标准输出和退出')
    finally:
        watchdog.cancel()
        if p.poll() is None:
            p.kill()
            p.wait()
        p.stdin.close()
        p.stdout.close()


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    basalt, tool = os.path.abspath(sys.argv[1]), sys.argv[2]
    os.makedirs(OUT, exist_ok=True)
    global old_lldb
    version = re.search(r'version (\d+)', subprocess.run([tool, '--version'], capture_output=True, text=True).stdout)
    old_lldb = bool(version) and int(version.group(1)) < 16  # --recognizer-function 是 LLDB 16 加的

    # hello.bsl：12 行在循环里调 add；5 行是 add 的体
    hello = build(basalt, 'tests/debug/hello.bsl')
    # 用实际编译器的目标判断。部分 Windows 运行环境的 Python 取不到机器名，不能因此跳过整套自研测试。
    env = json.loads(subprocess.check_output([basalt, 'env'], cwd=ROOT))
    x64 = env['target'].startswith('x86_64-')
    apple = sys.platform == 'darwin' and env['target'].startswith(('arm64-apple-', 'aarch64-apple-'))
    if (sys.platform in ('linux', 'win32') and x64) or apple:
        if not env.get('dap'):
            sys.exit('native debugger missing from basalt env')
        before = failed
        inline_source(basalt)
        doors(basalt)
        thunks(basalt)
        lines(basalt)
        release_source(basalt)
        coroutine_debug(basalt, tool)
        if x64:
            inline_debug(basalt, env['clang'], tool)
        probe = build(basalt, 'tests/debug/arguments.bsl')
        if sys.platform == 'linux' and x64 and env['target'].endswith('-gnu'):
            elf_runtime(basalt, env['clang'])
        native(basalt, hello, env['clang'], probe)
        dap(basalt, hello)
        dap(basalt, os.path.join(OUT, 'values' + ('.exe' if sys.platform == 'win32' else '')), values=True)
        if sys.platform != 'darwin':  # macOS 上还没验证
            dap(basalt, build(basalt, 'tests/cases/run/div_zero.bsl'), panic=True)
        if x64:
            exe = build(basalt, 'tests/debug/machine.bsl')
            machine_cli(basalt, exe)
            profile_command(basalt)
            memory_command(basalt)
            visit(basalt)
            dap(basalt, exe, machine=True)
        dap(basalt, probe, interrupt=True)
        if sys.platform != 'darwin':  # macOS 的调试接口还没接标准输入
            dap(basalt, probe, feed=True)
        suite = 'CLI, DAP and shared library'
        status = 'passed' if failed == before else 'failed'
        print(f"native debugger: {env['target']} {suite} tests {status}")
    t = lldb(tool, hello, 'hello', [
        # 断住以后关掉断点：Windows 的 lldb 在 next 正好停在断点的地址上时，下一次继续会当成又撞上了这个断点
        'b hello.bsl:12', 'run', 'frame variable', 'breakpoint disable 1', 'next', 'next', 'frame variable total i',
        'thread step-in', 'frame variable a b', 'bt', 'kill'])
    check('breakpoint resolves to hello.bsl:12 in hello.main', t, r'Breakpoint 1: (where = \S+`hello\.main .*?at hello\.bsl:12|\d+ locations)')
    check('stops at hello.bsl:12 with the source line shown', t, r'stop reason = breakpoint 1\.1.*hello\.main(\(\))? at hello\.bsl:12.*-> 12\s+total = add\(total, i as i32\);')
    check('locals keep their .bsl names: name, total, i', t, r'\) name = .*len = 6.*\) total = 0.*\) i = 0')
    check('next steps by .bsl lines (loop header, then the body again)', t, r'step over.*hello\.main(\(\))? at hello\.bsl:11.*step over.*hello\.main(\(\))? at hello\.bsl:12')
    check('second iteration sees i = 1', t, r'\) total = 0\s+\(\w[^)]*\) i = 1')
    check('step-in skips the runtime check and lands in add (hello.bsl:5)', t, r'step in.*hello\.add\(a=0, b=1\) at hello\.bsl:5')
    check('call stack: hello.add <- hello.main (hello.bsl:12) <- main', t, r'frame #0: [^\n]*`hello\.add\(a=0, b=1\) at hello\.bsl:5.*frame #1: [^\n]*`hello\.main(\(\))? at hello\.bsl:12.*frame #2: [^\n]*`main')

    # div_zero.bsl：panic 时在 bs_panic 上停住，调用栈回到 .bsl 里出事的那一行
    # （bs_panic 是转接函数，带调试信息：Linux 的 lldb 在名字前面标 [thunk]）
    dz = build(basalt, 'tests/cases/run/div_zero.bsl')
    t = lldb(tool, dz, 'div_zero', ['b bs_panic', 'run', 'bt', 'kill'])
    check('panic stack: bs_panic <- div (div_zero.bsl:9) <- main (div_zero.bsl:13)', t,
          r'frame #0: [^\n]*`(?:\[thunk\] )?bs_panic\b.*frame #1: [^\n]*`div_zero\.div\(a=7, b=0\) at div_zero\.bsl:9.*frame #2: [^\n]*`div_zero\.main(\(\))? at div_zero\.bsl:13')

    # lambdas.bsl：71 行在交给 each 的 lambda 里；抓到的 sum、big 按原名看（经上下文指到 main 里的变量）
    lam = build(basalt, 'tests/cases/run/lambdas.bsl')
    t = lldb(tool, lam, 'lambdas', ['b lambdas.bsl:71', 'run', 'frame variable x sum big', 'kill'])
    # Windows 上抓到的变量记成引用（CodeView 的老调试器不认 deref 的记法），调试器显示成 (int &) sum = 0x… (&sum = 1)
    check('captured variables keep their names in a lambda: x, sum, big', t,
          r'\) x = 1.*\) sum = (1|0x[0-9a-f]+ \(&sum = 1\)).*\) big = (0|0x[0-9a-f]+ \(&big = 0\))')

    # simd.bsl：96 行时向量按分量看、矩阵按列看（[列][行]，和内存里的列主序一样）
    simd = build(basalt, 'tests/cases/run/simd.bsl')
    t = lldb(tool, simd, 'simd', ['b simd.bsl:96', 'run', 'frame variable m iv a', 'kill'])
    lanes = lambda name, xs: r'\) ' + name + r' = \(' + ', '.join(rf'(\[{i}\] = )?{x}' for i, x in enumerate(xs)) + r'\)'
    check('vectors show their lanes: m = 1 9 1 3, iv = 1 2 3 4', t, lanes('m', [1, 9, 1, 3]) + '.*' + lanes('iv', [1, 2, 3, 4]))
    check('a matrix shows column by column: a[0] = 1 4 7', t, r'\) a = \{\s*\[0\] = [({](\[0\] = )?1, (\[1\] = )?4, (\[2\] = )?7[)}]')

    # inline.bsl：8 行是贴进来的 io.print（记成内联），它后面 10 行的断点落在 10 行
    inl = build(basalt, 'tests/debug/inline.bsl')
    t = lldb(tool, inl, 'inline', ['b inline.bsl:10', 'run', 'frame variable total', 'kill'])
    check('a line after a pasted inline fn keeps its own line (inline.bsl:10)', t, r'Breakpoint 1: (where = \S+`inline\.main .*?at inline\.bsl:10|\d+ locations).*inline\.main(\(\))? at inline\.bsl:10.*\) total = 0')

    # formatters.bsl：basalt debug 的格式化器（runtime/basalt_lldb.py）把切片、可选、错误联合、带标签的联合按 basalt 的样子显示
    fm = build(basalt, 'tests/debug/formatters.bsl')
    script = os.path.join(ROOT, 'runtime', 'basalt_lldb.py')
    t = lldb(tool, fm, 'formatters', [f'command script import "{script}"', 'b formatters.bsl:26', 'run',
                                      'frame variable name xs some none good bad shape empty p err', 'kill'])
    check('a []const u8 shows as a string', t, r'\) name = "héllo\\n"')
    check('a slice shows its elements', t, r'\) xs = len=3 \{\s*\[0\] = 4\s*\[1\] = 5\s*\[2\] = 6')
    check('optionals show the value or null', t, r'\) some = 7.*\) none = null')
    check('error unions show the value or error.name', t, r'\) good = 4.*\) bad = error\.boom')
    check('an error set shows error.name (an enum in the debug info)', t, r'\) err = error\.boom')
    if old_lldb:
        print('skip a tagged union shows the active variant (this LLDB has no --recognizer-function)')
    else:
        check('a tagged union shows the active variant', t, r'\) shape = \.circle = 2\.5.*\) empty = \.none')
    check('a null ?*T shows null (?*T is a { ptr } in the debug info: pointer types are not matched by name)', t, r'\) p = null\s')

    # containers.bsl：std 的容器（同 CodeLLDB、rust-analyzer 给 Vec / VecDeque / HashMap 的格式化器）
    ct = build(basalt, 'tests/debug/containers.bsl')
    t = lldb(tool, ct, 'containers', [f'command script import "{script}"', 'b containers.bsl:29', 'run', 'frame variable xs text m q s o w n', 'kill'])
    check('a List shows its items', t, r'\) xs = len=2 \{\s*\[0\] = 4\s*\[1\] = 5')
    check('a List(u8) shows as a string', t, r'\) text = "hey"')
    check('a HashMap shows [key] = value for the full slots only', t, r'\) m = len=2 \{\s*\[(7|9)\] = (70|90)\s*\[(7|9)\] = (70|90)\s*\}')
    check('a Deque shows its elements front to back (not the ring buffer)', t, r'\) q = len=2 \{\s*\[0\] = 2\s*\[1\] = 1\s*\}')
    check('a Set shows its keys', t, r'\) s = len=1 \{\s*\[0\] = 3\s*\}')
    check('a SortedMap shows [key] = value in the order of its keys, across several levels', t,
          r'\) o = len=200 \{\s*\[0\] = 0\s*\[1\] = -137\s*\[2\] = -74\s*\[3\] = -11\s')
    check('a SortedSet shows its keys in order', t, r'\) w = len=3 \{\s*\[0\] = "apple"\s*\[1\] = "fig"\s*\[2\] = "pear"')
    check('an Atomic shows its value', t, r'\) n = 5\s')

    # floats.bsl：f16 / bf16 / f80 / f128 的值（bf16 在 Windows 上靠格式化器）
    fl = build(basalt, 'tests/debug/floats.bsl')
    t = lldb(tool, fl, 'floats', [f'command script import "{script}"', 'b floats.bsl:19', 'run', 'frame variable h b x q d fx', 'kill'])
    check('an f16 shows its value', t, r'\) h = 3\.14')
    check('a bf16 shows its value (not the half or the raw bits)', t, r'\) b = 3\.14')
    if x64:
        check('an f80 shows all 64 bits of precision (x87, not a 128-bit float)', t, r'\) x = 0\.33333333333333333334')
    else:
        print('skip an f80 shows all 64 bits of precision (f80 is x86 only; floats.bsl uses f64 here)')
    if platform.system() == 'Darwin' and platform.machine().lower() == 'arm64':
        # 苹果的 lldb 在 arm64 上显示成 (void) q = <Unable to determine byte size.>：那里没有四精度的 C 类型，认不出我们写的 f128（2026-12-14）
        print('skip an f128 shows its value (Apple lldb on arm64 has no binary128 type for it)')
    else:
        check('an f128 shows its value', t, r'\) q = 0\.3333333333333333333333333333333333')
    check('a decimal shows as a decimal (the formatter decodes coefficient, scale and sign)', t, r'\(d128\) d = -12\.5\s')
    check('a #Fixed shows its value (the formatter reads the fraction bits from the type name)', t, r'\(#Fixed\(i32, 16\)\) fx = -1\.25')

    print(f'debug info: {"all ok" if not failed else f"{failed} failed"}')
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
