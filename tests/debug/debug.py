"""调试信息测试（docs/compiler.md 第 5 节）：lldb 脚本化地在 .bsl 的行上下断点、单步、看局部变量和调用栈。
Windows 读 PDB，Linux 和 macOS 读 DWARF。自研 CLI 和 DAP 共用断点、切帧、变量和进程控制测试，macOS ARM64 使用系统 debugserver。
也能拿 CLion 带的 LLDB（JetBrains 改的 LLDB 9）跑，查 JetBrains 插件里调试看到的对不对：老的 LLDB 显示的样子不一样
（函数名带签名 hello.main()、一行断在几处时报 N locations），这些都认；它不支持按类型的样子认格式化器，带标签的联合那项跳过。

    python tests/debug/debug.py <basalt 可执行文件> <lldb 可执行文件>

每一项打 ok / FAIL，最后一行汇总；有 FAIL 时退出码 1。lldb 的完整输出写在 build/debug-info/ 里。
"""
import os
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


def inspect_object(obj, windows, inspect):
    """按目标文件格式核对重定位、类型和展开记录。"""
    mixed = os.path.basename(obj).startswith('object_mix.')
    scoped = os.path.basename(obj).startswith('object_scope.')
    record = os.path.basename(obj).startswith('object_record.')
    rel = inspect('llvm-readobj', '--relocations', obj)
    if windows:
        if mixed:
            cv = inspect('llvm-readobj', '--codeview', obj)
            assert re.findall(r'ArgType: .*?\((0x[0-9A-Fa-f]+)\)', cv) == [
                '0x68', '0x69', '0x72', '0x73', '0x74', '0x75', '0x76', '0x77'], cv
            check('CodeView 参数数量和返回类型', cv, r'ReturnType: [^\n]*\(0x77\).*NumParameters: 8')
        elif scoped:
            cv = inspect('llvm-readobj', '--codeview', obj)
            assert cv.count('Kind: S_BLOCK32') == 3, cv
        elif record:
            cv = inspect('llvm-readobj', '--codeview', obj)
            assert cv.count('TypeLeafKind: LF_ARRAY') == 2 and cv.count('TypeLeafKind: LF_UNION') == 1, cv
            offsets = [int(n, 16) for n in re.findall(r'FieldOffset: (0x[0-9a-fA-F]+)', cv)]
            assert offsets == [0, 0, 0, 4, 0, 2, 0, 4, 8, 14, 20], offsets
            check('CodeView 结构体字节数和类型名', cv, r'SizeOf: 28\s+Name: Packet')
            check('COFF 结构体地址传给 C', rel, r'IMAGE_REL_AMD64_REL32 object_packet_read')
        else:
            check('COFF 外部调用重定位', rel, r'IMAGE_REL_AMD64_REL32 object_external')
        check('COFF 展开和调试重定位', rel, r'ADDR32NB.*SECREL.*SECTION')
        check('Windows 展开指令', inspect('llvm-readobj', '--unwind', obj),
              rf'SET_FPREG.*ALLOC_SMALL size={80 if mixed else 64 if record else 48}.*PUSH_NONVOL reg=RBP')
    else:
        if mixed:
            info = inspect('llvm-dwarfdump', '--debug-info', obj)
            assert info.count('DW_TAG_formal_parameter') == 8, info
            check('DWARF 函数返回类型', info, r'DW_TAG_subprogram.*?DW_AT_name\s+\("object_mix"\)\s+DW_AT_type\s+\(0x[0-9a-f]+ "u64"\)')
        elif scoped:
            info = inspect('llvm-dwarfdump', '--debug-info', obj)
            assert info.count('DW_TAG_lexical_block') == 3, info
        elif record:
            info = inspect('llvm-dwarfdump', '--debug-info', obj)
            assert info.count('DW_TAG_array_type') == 2 and info.count('DW_TAG_union_type') == 1, info
            offsets = [int(n) for n in re.findall(r'DW_AT_data_member_location\s+\((\d+)\)', info)]
            assert offsets == [0, 0, 0, 4, 0, 2, 0, 4, 8, 14, 20], offsets
            check('DWARF 结构体字节数和类型名', info, r'DW_AT_name\s+\("Packet"\)\s+DW_AT_byte_size\s+\(28\)')
            check('ELF 结构体地址传给 C', rel, r'R_X86_64_PLT32 object_packet_read')
        else:
            check('ELF 外部调用重定位', rel, r'R_X86_64_PLT32 object_external')
        check('ELF 展开和调试重定位', rel,
              r'R_X86_64_PC32.*R_X86_64_32 .debug_abbrev.*R_X86_64_32 .debug_line.*R_X86_64_64 .text')
        inspect('llvm-dwarfdump', '--verify', obj)


def check_packet(basalt, control, generated):
    """两条路径用同一个读取器。Windows 的 LLVM 对照会为嵌套类型生成前向声明。"""
    keys = ['packet.samples', 'packet.samples[1]', 'packet.point.y', 'packet.cell.payload.raw',
            'packet.cell.payload.halves[0]', 'packet.samples[2] + 9']
    commands = ['b object.bsl:44', 'c', *('p ' + key for key in keys), 'delete 1', 'c']
    reference = subprocess.check_output([basalt, 'debug', '--exe', control, '--batch'], cwd=ROOT, text=True,
                                        input='\n'.join(commands) + '\n', encoding='utf-8', errors='replace', timeout=60)
    for label, output in [('LLVM', reference), ('自研', generated)]:
        check(label + ' 对象的嵌套字段与数组下标', output,
              r'object_record .*object\.bsl:44.*packet.samples: \[3\]i16 = \[11, -22, 33\].*'
              r'packet.samples\[1\]: i16 = -22.*packet.point.y: u16 = 60000.*packet.cell.payload.raw: u32 = 305419896.*'
              r'packet.cell.payload.halves\[0\]: u16 = 22136.*packet.samples\[2\] \+ 9: i64 = 42')


def inline_objects(basalt, tool, generated, control):
    """同一个 leaf 有两个调用点，检查内联断点、C 回调、离开内联层及初始化前后的变量。"""
    commands = ['b aggregate.bsl:84', 'b c_capture', 'c', 'bt', 'delete 1',
                'c', 'bt', 'frame 1', 'locals', 'frame 2', 'locals', 'frame 3', 'locals',
                'c', 'bt', 'frame 1', 'locals', 'frame 2', 'locals', 'c']
    for label, exe in [('自研', generated), ('LLVM', control)]:
        out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                      input='\n'.join(commands) + '\n', encoding='utf-8', errors='replace', timeout=60)
        check(label + ' 对象内联行断点及两次回调的调用链', out,
              r'#0 aggregate\.leaf [^\n]*aggregate\.bsl:84 \[inlined\].*?#1 aggregate\.middle [^\n]*:90 .*?'
              r'#2 abi_inline [^\n]*:96.*?#0 c_capture [^\n]*\s+#1 aggregate\.leaf [^\n]*:84 \[inlined\]\s+'
              r'#2 aggregate\.middle [^\n]*:90 \[inlined\]\s+#3 abi_inline [^\n]*:96.*?'
              r'#0 c_capture [^\n]*\s+#1 aggregate\.leaf [^\n]*:84 \[inlined\]\s+#2 abi_inline [^\n]*:97.*exited with code 0')
        values = re.findall(r'^(?:param|local) (\w+): u64 = (\d+)', out, re.M)
        assert values == [('x', '4'), ('same', '5'), ('x', '3'), ('same', '4'), ('input', '2'), ('same', '3'),
                          ('x', '15'), ('same', '16'), ('input', '2'), ('same', '3'), ('first', '15')], out
    dap(basalt, generated, inlined='aggregate')
    if not old_lldb:
        trace = lldb(tool, generated, 'inline_objects', ['b c_capture', 'run', 'bt', 'frame select 1',
                                                        'frame variable same', 'frame select 2', 'frame variable same',
                                                        'continue', 'bt'])
        check('LLDB 读取自研写出的内联调用点和同名变量', trace,
              r'frame #1: [^\n]*aggregate\.leaf[^\n]*aggregate\.bsl:84\b.*'
              r'frame #2: [^\n]*aggregate\.middle[^\n]*aggregate\.bsl:90\b.*'
              r'frame #3: [^\n]*abi_inline[^\n]*aggregate\.bsl:96\b.*same = 5\b.*same = 4\b.*'
              r'frame #1: [^\n]*aggregate\.leaf[^\n]*aggregate\.bsl:84\b.*'
              r'frame #2: [^\n]*abi_inline[^\n]*aggregate\.bsl:97\b')


def cross_file_objects(basalt, tool, generated, control):
    """同一源文件行在两处展开。LLVM 调试档把另一个模块单独编译，调用位置和可见变量仍应一致。"""
    bp = 'b aggregate_inner.bsl:7'
    commands = [bp, 'c', 'bt', 'locals', 'frame 1', 'locals', 'frame 2', 'locals',
                'c', 'bt', 'locals', 'frame 1', 'locals', 'breaks', 'delete 1', 'breaks', 'c']

    def run(exe, script):
        return subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                       input='\n'.join(script) + '\n', encoding='utf-8', errors='replace', timeout=60)

    for label, exe in [('自研', generated), ('LLVM', control)]:
        out = run(exe, commands)
        check(label + ' 跨文件断点覆盖两次调用并共享计数', out,
              r'#0 \S+\.leaf [^\n]*aggregate_inner\.bsl:7 .*?#1 \S+\.middle [^\n]*aggregate_inner\.bsl:13.*?'
              r'#2 abi_cross [^\n]*aggregate\.bsl:105.*?#0 \S+\.leaf [^\n]*aggregate_inner\.bsl:7.*?'
              r'#1 abi_cross [^\n]*aggregate\.bsl:106.*hits 2, ignore 0.*no breakpoints.*exited with code 0')
        assert out.count('breakpoint 1, ') == 2, out
        assert re.findall(r'local same: u64 = (\d+)', out) == ['7', '5', '3', '16', '3'], out
        # 在第一个落点停下时删断点，第二个落点也应一起移除。
        out = run(exe, [bp, 'c', 'p same', 'delete 1', 'c'])
        assert out.count('breakpoint 1, ') == 1 and 'same: u64 = 7' in out and 'exited with code 0' in out, out
    for mode in ('cond 1 same == 16', 'ignore 1 1'):
        out = run(generated, [bp, mode, 'c', 'p same', 'breaks', 'delete 1', 'c'])
        assert out.count('breakpoint 1, ') == 1 and 'same: u64 = 16' in out and 'hits 2,' in out, out
    dap(basalt, generated, inlined='cross')
    if not old_lldb:
        trace = lldb(tool, generated, 'cross_file_objects', ['b c_cross', 'run', 'bt', 'continue', 'bt'])
        check('LLDB 跨文件恢复内联函数和两个不同调用行', trace,
              r'frame #1: [^\n]*\.leaf[^\n]*aggregate_inner\.bsl:7\b.*'
              r'frame #2: [^\n]*\.middle[^\n]*aggregate_inner\.bsl:13\b.*'
              r'frame #3: [^\n]*abi_cross[^\n]*aggregate\.bsl:105\b.*'
              r'frame #1: [^\n]*\.leaf[^\n]*aggregate_inner\.bsl:7\b.*'
              r'frame #2: [^\n]*abi_cross[^\n]*aggregate\.bsl:106\b')


def aggregate_objects(basalt, tool, dest, suffix, link, inspect):
    """自研路径和 LLVM 分别编译同一份源文件，C 同时充当调用方和被调用方。"""
    windows = suffix == '.obj'
    names = ('small', 'odd', 'triple', 'pressure', 'wide', 'finish', 'large', 'identity', 'pages', 'deep', 'inline', 'cross')
    objects = {name: os.path.join(dest, 'abi_' + name + suffix) for name in names}
    for obj in objects.values():
        assert os.path.isfile(obj), obj
    # 在交给链接器前核对类型索引和展开记录，避免类型意外自引用。
    if windows:
        sites = inspect('llvm-readobj', '--codeview', objects['inline'])
        assert sites.count('Kind: S_INLINESITE (') == sites.count('Kind: S_INLINESITE_END (') == 3, sites
        assert sites.count('TypeLeafKind: LF_FUNC_ID (') == 3, sites
        cv = inspect('llvm-readobj', '--codeview', objects['triple'])
        check('CodeView 按值传入和返回结构体', cv,
              r'FieldList: .*?\(0x1000\).*ArgType: aggregate.Triple \(0x1001\).*'
              r'ReturnType: aggregate.Triple \(0x1001\).*FunctionType: [^\n]*\(0x1003\)')
        check('Windows 帧指针偏移和长栈分配', inspect('llvm-readobj', '--unwind', objects['pressure']),
              r'SET_FPREG reg=RBP, offset=0xB0.*ALLOC_LARGE size=176')
        check('Windows 大帧按固定栈指针展开', inspect('llvm-readobj', '--unwind', objects['large']),
              r'FrameRegister: -.*ALLOC_LARGE size=1008.*PUSH_NONVOL reg=RBP')
        for name, size in [('pages', 49232), ('deep', 524352)]:
            check('Windows 跨页分配的展开记录 ' + name, inspect('llvm-readobj', '--unwind', objects[name]),
                  rf'FrameRegister: -.*ALLOC_LARGE size={size}.*PUSH_NONVOL reg=RBP')
    else:
        for obj in objects.values():
            inspect('llvm-dwarfdump', '--verify', obj)
        check('Linux 大帧按指令位置更新 CFA', inspect('llvm-dwarfdump', '--eh-frame', objects['large']),
              r'CFA=RSP\+992:.*CFA=RBP\+16:.*CFA=RSP\+8:')

        sites = inspect('llvm-dwarfdump', '--debug-info', objects['inline'])
        assert sites.count('DW_TAG_inlined_subroutine') == 3 and sites.count('DW_AT_inline\t') == 2, sites
        assert re.findall(r'DW_AT_call_line\s+\((\d+)\)', sites) == ['96', '90', '97'], sites
        check('Linux 在逐页探测前固定 CFA', inspect('llvm-dwarfdump', '--eh-frame', objects['deep']),
              r'0x4: CFA=RBP\+16:.*CFA=RSP\+8:')

    baseline = os.path.join(dest, 'aggregate-llvm')
    subprocess.run([basalt, 'build', 'tests/debug/aggregate.bsl', '--objects=' + baseline],
                   cwd=ROOT, check=True, timeout=90)
    assert sorted(os.listdir(baseline)) == ['000.o', '001.o'], os.listdir(baseline)
    exe = os.path.join(dest, 'aggregate.exe' if windows else 'aggregate')
    control = os.path.join(dest, 'reference.exe' if windows else 'reference')
    link(exe, objects.values(), 'tests/debug/aggregate.c')
    link(control, [os.path.join(baseline, f) for f in ('000.o', '001.o')], 'tests/debug/aggregate.c')
    if not windows:
        inspect('llvm-dwarfdump', '--verify', exe)
    output = subprocess.check_output([exe], cwd=ROOT, timeout=15)
    assert output == subprocess.check_output([control], cwd=ROOT, timeout=15)
    check('聚合参数、寄存器不足、间接返回和独立副本', output.decode('ascii'), r'^aggregate ABI ok\s*$')

    inline_objects(basalt, tool, exe, control)
    cross_file_objects(basalt, tool, exe, control)

    commands = ['b aggregate.bsl:30', 'b c_large', 'b aggregate.bsl:51', 'b c_check', 'b aggregate.bsl:75',
                'c', 'p input.b', 'p changed.b', 'delete 1',
                'c', 'bt', 'frame 1', 'p input.words[39]', 'p k', 'delete 2',
                'c', 'p changed.words[0]', 'p changed.words[39]', 'delete 3',
                'c', 'bt', 'frame 1', 'p k', 'p value.words[32768]', 'delete 4',
                'c', 'p result', 'delete 5', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(commands) + '\n', encoding='utf-8', errors='replace', timeout=60)
    check('结构体输入和返回值各自可见', out,
          r'abi_triple .*aggregate\.bsl:30.*input\.b: i32 = -30.*changed\.b: i32 = 12')
    check('从 C 回调切回大帧读取参数和结果', out,
          r'#0 c_large .*#1 abi_large .*aggregate\.bsl:50.*#2 main .*aggregate\.c:.*'
          r'input\.words\[39\]: u64 = 39.*param k: u64 = 7.*aggregate\.bsl:51.*'
          r'changed\.words\[0\]: u64 = 7.*changed\.words\[39\]: u64 = 9.*exited with code 0')
    check('跨页帧中的最后一个元素和 C 回调结果', out,
          r'#0 c_check .*#1 abi_deep .*aggregate\.bsl:74.*#2 main .*aggregate\.c:.*param k: u64 = 7.*'
          r'value\.words\[32768\]: u64 = 32775.*aggregate\.bsl:75.*result: u64 = 32775.*exited with code 0')
    trace = lldb(tool, exe, 'aggregate', ['b c_large', 'run', 'bt', 'frame select 1', 'frame variable k'])
    check('LLDB 从 C 回调切回聚合调用者', trace,
          r'frame #0: [^\n]*c_large.*frame #1: [^\n]*abi_large.*frame #2: [^\n]*main.*\bk = 7\b')

    # 在循环第二次触页指令上停住。此时不能按完整帧的分配量展开。
    if not old_lldb:
        code = inspect('llvm-objdump', '-d', objects['deep'])
        test = re.search(r'^\s*([0-9a-f]+):[^\n]*\btestl\s+%eax, \(%(r11|rsp)\)', code, re.M)
        assert test and test[2] == ('r11' if windows else 'rsp'), code
        base, cursor = ('rsp', 'r11') if windows else ('rbp', 'rsp')
        trace = lldb(tool, exe, 'probe_loop', [
            f'breakpoint set -n abi_deep -K false -R {int(test[1], 16)} -o true -i 1',
            'b c_check', 'run', 'bt', f'register read {base} {cursor} rax', 'continue',
            'bt', 'frame select 1', 'frame variable k'])
        regs = {r: int(v, 16) for r, v in re.findall(r'\b(rsp|r11|rbp|rax) = (0x[0-9A-Fa-f]+)', trace)}
        assert regs[base] - regs[cursor] == 8192 and regs[base] - regs['rax'] == 524288, trace
        check('LLDB 在探测循环中和分配完成后分别回溯', trace,
              r'frame #0: [^\n]*abi_deep.*frame #1: [^\n]*main.*frame #0: [^\n]*c_check.*'
              r'frame #1: [^\n]*abi_deep.*frame #2: [^\n]*main.*\bk = 7\b')


def generator_object(basalt, clang, tool, dest, suffix, inspect):
    """自研恢复函数单独链接成库，宿主通过标准库 Gen 调用，与 LLVM 编译的生成器对照。"""
    windows = suffix == '.obj'
    obj = os.path.join(dest, 'sequence.series' + suffix)
    lib = os.path.join(dest, 'series.dll' if windows else 'series.so')
    flags = ['-shared', '-fuse-ld=lld']
    if windows:
        cv = inspect('llvm-readobj', '--codeview', obj)
        assert cv.count('Kind: S_LABEL32 ') == 4 and cv.count('Kind: S_DEFRANGE_REGISTER_REL_INDIR ') == 3, cv
        pdb = os.path.join(dest, 'series.pdb')
        flags += ['-gcodeview', '-Wl,--strip-debug', '-Wl,--export-all-symbols', '-Wl,--pdb=' + pdb]
    else:
        inspect('llvm-dwarfdump', '--verify', obj)
        dw = inspect('llvm-dwarfdump', '--debug-info', obj)
        assert dw.count('DW_TAG_label') == 4 and dw.count('DW_OP_deref') == 3, dw
    subprocess.run([clang, *flags, obj, '-o', lib], cwd=ROOT, check=True, timeout=60)
    if windows:
        check('独立 DLL 的函数标识流', inspect('llvm-pdbutil', 'dump', '-summary', pdb), r'Has IDs: true')
    else:
        inspect('llvm-dwarfdump', '--verify', lib)
    host = build(basalt, 'tests/debug/sequence_host.bsl')
    baseline = build(basalt, 'tests/debug/sequence.bsl')
    result = subprocess.check_output([host, lib], cwd=ROOT, timeout=15)
    assert result == subprocess.check_output([baseline], cwd=ROOT, timeout=15)
    check('自研生成器三次让出、回绕、正常结束和提前销毁', result.decode('ascii'), r'^series 42 52 104\s*$')
    # 在查询任何库内断点之前就展开帧，防止错误依赖上一次库枚举。
    cmds = [f'b sequence_host.bsl:{line}' for line in range(31, 36)]
    cmds += ['c', 'p g.frame', 'p g.frame.seed', 'b sequence.bsl:9', 'c', 'p g.frame', 'p g.frame.current',
             'c', 'bt', 'locals', 'delete 6', 'c', 'p g.frame', 'p g.frame.current',
             'c', 'p g.frame', 'p g.frame.twice', 'c', 'p g.frame', 'c']
    out = subprocess.check_output([basalt, 'debug', '--batch', '--exe', host, '--', lib], cwd=ROOT,
                                  input='\n'.join(cmds) + '\n', text=True, encoding='utf-8', errors='replace', timeout=60)
    check('从库内恢复函数回到宿主，再查看离栈的帧', out,
          r'sequence\.series \(initial\).*g\.frame\.seed: u64 = 41.*state 1 at [^\n]*sequence\.bsl:7\).*'
          r'g\.frame\.current: u64 = 42.*#0 sequence\.series [^\n]*:9.*#1 std\.core\.co\.Gen.*'
          r'param seed: u64 = 41.*local current: u64 = 52.*state 2 at [^\n]*sequence\.bsl:9\).*'
          r'g\.frame\.current: u64 = 52.*state 3 at [^\n]*sequence\.bsl:11\).*g\.frame\.twice: u64 = 104.*'
          r'sequence\.series \(completed\).*exited with code 0')
    assert 'local twice:' not in out, out
    dap(basalt, host, resume_library=lib)
    if not old_lldb:
        path = lib.replace('\\', '/')
        trace = lldb(tool, host, 'generator_object',
                     ['b sequence_host.bsl:31', f'run "{path}"', 'b sequence.bsl:9', 'continue',
                      'bt', 'frame variable seed current', 'breakpoint disable', 'continue'])
        check('LLDB 跨动态库核对自研恢复函数的变量位置', trace,
              r'frame #0: [^\n]*sequence\.series[^\n]*sequence\.bsl:9.*frame #1: [^\n]*Gen.*'
              r'seed = 41\b.*current = 52\b.*exited with status = 0')


def object_files(basalt, clang, tool):
    """独立写出的对象和 clang 编译的调用者链接；多份对象可检出调试段合并时遗漏的重定位。"""
    windows = sys.platform == 'win32'
    suffix = '.obj' if windows else '.o'
    llvm = os.path.dirname(clang)

    def inspect(program, *args):
        exe = os.path.join(llvm, program + ('.exe' if windows else ''))
        return subprocess.check_output([exe, *args], cwd=ROOT, text=True, encoding='utf-8',
                                       errors='replace', timeout=60)

    def link(output, inputs, caller='tests/debug/object.c'):
        flags = ['-g', '-O0', '-fno-omit-frame-pointer', '-fuse-ld=lld']
        if windows:
            flags += ['-gcodeview', '-Wl,--strip-debug', '-Wl,--pdb=' + os.path.splitext(output)[0] + '.pdb']
        subprocess.run([clang, *flags, caller, *inputs, '-o', output],
                       cwd=ROOT, check=True, timeout=60)

    with tempfile.TemporaryDirectory(prefix='objects-', dir=OUT) as dest:
        env = dict(os.environ, BASALT_OBJECT_TEST_DIR=dest, BASALT_DAEMON='0')
        subprocess.run([basalt, 'test', 'selfhost', '--', '目标文件写出'], cwd=ROOT, env=env, check=True, timeout=240)
        aggregate_objects(basalt, tool, dest, suffix, link, inspect)
        generator_object(basalt, clang, tool, dest, suffix, inspect)
        objects = [os.path.join(dest, name + suffix) for name in ('object_branch', 'object_second', 'object_mix', 'object_scope', 'object_record')]
        missing_objects = [os.path.basename(obj) for obj in objects if not os.path.isfile(obj)]
        if missing_objects:
            sys.exit(f'FAIL object generation did not produce {missing_objects!r}, check the test filter and output directory')
        exe = os.path.join(dest, 'probe.exe' if windows else 'probe')
        link(exe, objects)
        # 同一份源文件另走 LLVM，用同一份 C 调用方验证两条路径。纯导出模块应能独立链接。
        baseline = os.path.join(dest, 'llvm')
        control = os.path.join(dest, 'control.exe' if windows else 'control')
        source = 'tests/debug/object.bsl'
        missing = subprocess.run([basalt, 'build', source, '-o', control], cwd=ROOT, capture_output=True, timeout=60)
        assert missing.returncode != 0 and b"has no 'pub fn main()" in missing.stderr, missing
        subprocess.run([basalt, 'build', source, '--objects=' + baseline], cwd=ROOT, check=True, timeout=90)
        assert os.listdir(baseline) == ['000.o'], os.listdir(baseline)
        link(control, [os.path.join(baseline, '000.o')])
        result = subprocess.check_output([exe], cwd=ROOT, timeout=15)
        assert result == subprocess.check_output([control], cwd=ROOT, timeout=15)
        check('自研对象的分支、外部调用、混合整数参数与溢出回绕', result.decode('ascii'), r'^objects ok\s*$')
        for obj in objects:
            inspect_object(obj, windows, inspect)
        if windows:
            symbols = inspect('llvm-pdbutil', 'dump', '-symbols', os.path.join(dest, 'probe.pdb'))
            for name in ('object_branch', 'object_second'):
                check('PDB 中的函数和栈变量 ' + name, symbols, rf'S_GPROC32 [^\n]*{name}.*S_LOCAL [^\n]*`next`')
        else:
            inspect('llvm-dwarfdump', '--verify', exe)
        lines = [5, 7, 13, 18, 27, 32, 34, 44]
        commands = [f'b object.bsl:{line}' for line in lines] + ['c', 'locals', 'delete 1']
        for bp in (2, 3):
            commands += ['c', 'p x', 'p next', 'bt', f'delete {bp}']
        commands += ['c', 'locals', 'bt', 'delete 4']
        for bp in (5, 6, 7):
            commands += ['c', 'locals', f'delete {bp}']
        commands += ['cond 8 packet.samples[1] == -22', 'c', 'p packet.samples', 'p packet.samples[1]', 'p packet.point.y',
                     'p packet.cell.payload.raw', 'p packet.cell.payload.halves[0]', 'p packet.samples[2] + 9',
                     'delete 8', 'c']
        out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                      input='\n'.join(commands) + '\n', encoding='utf-8', errors='replace', timeout=60)
        check('赋值前只显示已经保存的形参', out, r'breakpoint 1, object_branch [^\n]*object\.bsl:5\s+param x: i32 = 7\s+ok\s+breakpoint 2,')
        for bp, name, line in ((2, 'object_branch', 7), (3, 'object_second', 13)):
            check('自研读取器核对源码行、参数、局部变量和调用者 ' + name, out,
                  rf'breakpoint {bp}, {name} [^\n]*object\.bsl:{line}\s+param x: i32 = 7\s+local next: i32 = 10\s+#0 {name} [^\n]*\s+#1 main [^\n]*object\.c:')
        mixed_stop = out.split('breakpoint 4, object_mix ', 1)[-1]
        check('混合整数函数回溯', mixed_stop, r'object\.bsl:18.*#0 object_mix .*#1 main [^\n]*object\.c:')
        for name, ty, value in [('small', 'i8', -17), ('digit', 'u8', 249), ('delta', 'i16', -12345),
                                ('count', 'u16', 65000), ('offset', 'i32', -1234567), ('mask', 'u32', 4000000000),
                                ('big', 'i64', -9000000000), ('wide', 'u64', 4294967331)]:
            assert f'param {name}: {ty} = {value}' in mixed_stop.splitlines(), mixed_stop
        assert 'local total: i64 = -706214349' in mixed_stop.splitlines(), mixed_stop
        # 对照 LLDB 和自研读取器的完整变量集合。复用槽以后，不能同时出现前后两个块的名字。
        expected = [
            {'seed': '7', 'result': '7', 'first': '8', 'child': '12'},
            {'seed': '7', 'result': '19', 'second': '5'},
            {'seed': '7', 'result': '14'},
        ]
        scopes = re.findall(r'breakpoint [567], object_scope [^\n]+\n(.*?)\nok\s', out, re.S)
        actual = [dict(re.findall(r'(?:param|local) (\w+): i32 = (-?\d+)', block)) for block in scopes]
        assert actual == expected, out
        check_packet(basalt, control, out)
        check('自研目标文件正常退出', out, r'exited with code 0')
        dap(basalt, exe, objects=True)
        text = lldb(tool, exe, 'objects', [
            *[f'breakpoint set --file object.bsl --line {n}' for n in (7, 18, 27, 32, 34, 44)],
            'run', 'frame variable x next', 'bt', 'breakpoint disable 1', 'continue',
            'frame variable mask big wide total', 'bt', 'breakpoint disable 2', 'continue',
            'frame variable', 'continue', 'frame variable', 'continue', 'frame variable',
            'breakpoint disable 3 4 5', 'continue',
            'frame variable packet.point.y packet.samples[1] packet.cell.payload.halves[0] packet.cell.payload.raw',
            'breakpoint disable', 'continue'])
        check('LLDB 核对嵌套字段、数组和联合',
              text, r'packet.point.y = 60000.*packet.samples\[1\] = -22.*halves\[0\] = 22136.*payload.raw = 305419896')
        scopes = re.findall(r'\(lldb\) frame variable\n(.*?)\(lldb\)', text.replace('\r\n', '\n'), re.S)
        actual = [dict(re.findall(r'\(int\) (\w+) = (-?\d+)', block)) for block in scopes]
        assert actual == expected, text
        print('ok   词法块进入、嵌套、退出和栈槽复用与 LLDB 一致')
        check('LLDB 读取宽参数、局部变量和返回地址', text,
              r'object_mix.*object\.bsl:18.*mask = 4000000000.*big = -9000000000.*wide = 4294967331.*total = -706214349.*frame #1: .*main.*object\.c:')
        check('LLDB 交叉核对源码、栈变量和回溯', text,
              r'object_branch.*object\.bsl:7.*x = 7\s+\([^)]+\) next = 10.*frame #1: .*main.*object\.c:.*exited with status = 0')


def coroutine_debug(basalt, tool):
    """交错恢复两个生成器，在调用者帧和 await 返回后回读跨挂起点的变量。"""
    source = 'tests/debug/coroutine.bsl'
    exe = build(basalt, source)
    # 经过完整 ThinLTO 链接，捕获清理调用缺失调试位置和 COFF 弱 TLS 重复定义。
    release = os.path.join(OUT, 'coroutine-release' + ('.exe' if sys.platform == 'win32' else ''))
    subprocess.run([basalt, 'build', source, '--release', '-o', release], cwd=ROOT, check=True, timeout=180)
    subprocess.run([release], cwd=ROOT, check=True, timeout=20)
    cmds = [f'b coroutine.bsl:{n}' for n in (11, 13, 6, 23, 31, 61, 63)]
    cmds += ['c', 'locals', 'c', 'locals', 'c', 'locals', 'c', 'bt', 'frame 1', 'locals', 'c', 'locals',
             'c', 'frame 1', 'locals', 'c', 'locals', 'c', 'locals',
             'c', 'p base.values[1]', 'p current.values[1]', 'c', 'p base.values[1]', 'p current.values[1]', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(cmds) + '\n', encoding='utf-8', errors='replace', timeout=60)
    assert re.findall(r'param seed: u32 = (\d+)', out) == ['41', '100', '41', '41', '100', '100'], out
    assert re.findall(r'local current: u32 = (\d+)', out) == ['42', '101', '42', '52', '101', '111'], out
    check('调用者中的协程帧和交错恢复后的等待结果', out,
          r'local one: u32 = 42.*local two: u32 = 101.*#0 coroutine\.bump .*#1 coroutine\.pairs [^\n]*:12.*'
          r'coroutine\.parent [^\n]*:23.*param start: u32 = 18.*local before: u32 = 20.*'
          r'local received: u32 = 21.*exited with code 0')
    assert re.findall(r'breakpoint \d+, coroutine\.records [^\n]*:(\d+)', out) == ['61', '63'], out
    assert re.findall(r'base\.values\[1\]: u64 = (\d+)', out) == ['20', '20'], out
    assert re.findall(r'current\.values\[1\]: u64 = (\d+)', out) == ['20', '27'], out
    assert '__basalt_coro_v1' not in out, out
    cmds = [f'b coroutine.bsl:{n}' for n in (29, 31, 32, 33, 37, 38, 39, 41, 44, 46)]
    cmds += ['c', 'p a.frame', 'p a.frame.seed', 'p b.frame.seed']
    for _ in range(3):
        cmds += ['c', 'p a.frame', 'p b.frame', 'p a.frame.current', 'p b.frame.current']
    cmds += ['c', 'p g.frame.base.values[1]', 'c', 'p g.frame.current.values[1]',
             'c', 'p g.frame.current.values[1]', 'c', 'p a.frame', 'p g.frame',
             'c', 'p pending.frame', 'p pending.frame.before', 'c', 'p pending.frame', 'c']
    out = subprocess.check_output([basalt, 'debug', '--exe', exe, '--batch'], cwd=ROOT, text=True,
                                  input='\n'.join(cmds) + '\n', encoding='utf-8', errors='replace', timeout=60)
    check('从句柄查看初始参数、挂起位置和完成状态', out,
          r'coroutine\.pairs \(initial\).*a\.frame\.seed: u32 = 41.*b\.frame\.seed: u32 = 100.*'
          r'coroutine\.pairs \(state 1 at [^\n]*coroutine\.bsl:11\).*'
          r'coroutine\.pairs \(state 2 at [^\n]*coroutine\.bsl:13\).*'
          r'coroutine\.pairs \(completed\).*coroutine\.records \(completed\).*'
          r'coroutine\.blocked \(state 1 at [^\n]*coroutine\.bsl:82\).*pending\.frame\.before: u32 = 12.*'
          r'coroutine\.blocked \(completed\).*exited with code 0')
    assert re.findall(r'a\.frame\.current: u32 = (\d+)', out) == ['42', '52', '52'], out
    assert re.findall(r'b\.frame\.current: u32 = (\d+)', out) == ['101', '101', '111'], out
    assert 'g.frame.base.values[1]: u64 = 20' in out, out
    assert re.findall(r'g\.frame\.current\.values\[1\]: u64 = (\d+)', out) == ['20', '27'], out
    dap(basalt, exe, coroutine=True)
    dap(basalt, exe, suspended=True)
    if not old_lldb:
        trace = lldb(tool, exe, 'coroutine', ['b coroutine.bsl:13', 'run', 'frame variable seed current',
                                             'continue', 'frame variable seed current', 'continue'])
        check('LLDB 从各自的协程帧读取形参和局部量', trace,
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
    exe = build(basalt, 'tests/debug/elf_lookup.bsl')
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
    bridge = build(basalt, 'tests/debug/bridge.bsl')
    args = ['--batch', '--exe', bridge, '--', lib]
    out = session(args, 'b before_call\nc\nb bridge_add\nc\np value\nbt\nframe 1\np value\nframe 0\nfinish\nc\n')
    check('跨动态库断点、寄存器形参、切帧和返回', out,
          r'breakpoint 2, bridge_add .*bridge\.c:9.*param value: (i32|int) = 40.*#1 .*before_call .*bridge\.bsl:8.*param value: i32 = 40.*before_call .*bridge\.bsl:8.*exited with code 0')
    out = session(args, 'b before_call\nc\nb bridge.c:10\nc\np increment\nc\n')
    check('动态库里的源码行断点和局部变量', out, r'bridge\.c:10.*increment: (i32|int) = 2.*exited with code 0')


def dap(basalt, hello, interrupt=False, objects=False, inlined=None, coroutine=False, suspended=False, resume_library=None):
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
        request('launch', program=hello, cwd=ROOT, args=[resume_library] if resume_library else [])
        event('initialized')
        if suspended or resume_library:
            src = {'path': os.path.join(ROOT, 'tests', 'debug', 'coroutine.bsl')}
            cases = [(29, 'a', {'seed': '41'}), (31, 'a', {'seed': '41', 'current': '42'}),
                     (32, 'b', {'seed': '100', 'current': '101'}), (33, 'b', {'seed': '100', 'current': '111'}),
                     (41, 'a', {}), (44, 'pending', {'seed': '7', 'before': '12'}), (46, 'pending', {})]
            if resume_library:
                src = {'path': os.path.join(ROOT, 'tests', 'debug', 'sequence_host.bsl')}
                cases = [(31, 'g', {'seed': '41'}), (32, 'g', {'seed': '41', 'current': '42'}),
                         (33, 'g', {'seed': '41', 'current': '52'}),
                         (34, 'g', {'seed': '41', 'current': '52', 'twice': '104'}), (35, 'g', {})]
            bps = request('setBreakpoints', source=src, breakpoints=[{'line': row[0]} for row in cases])['breakpoints']
            assert all(b['verified'] for b in bps), bps
            request('configurationDone')
            old_ref = 0
            for line, var, expected in cases:
                tid = event('stopped')['threadId']
                top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
                assert top['line'] == line, top
                if old_ref:
                    request('variables', ok=False, variablesReference=old_ref)
                value = request('evaluate', frameId=top['id'], expression=var)
                fields = request('variables', variablesReference=value['variablesReference'])['variables']
                assert [v['name'] for v in fields] == ['handle', 'frame'], fields
                frame = fields[1]
                ref = frame['variablesReference']
                assert request('evaluate', frameId=top['id'], expression=var + '.frame')['variablesReference'] == ref
                if expected:
                    assert ref > 0, frame
                    items = request('variables', variablesReference=ref)['variables']
                    assert {v['name']: v['value'] for v in items} == expected, items
                    for key, val in expected.items():
                        assert request('evaluate', frameId=top['id'], expression=var + '.frame.' + key)['result'] == val
                    old_ref = ref
                else:
                    assert ref == 0 and '(completed)' in frame['value'], frame
                if suspended and line in (29, 41, 44, 46):
                    key = 'current' if var == 'a' else 'received'
                    request('evaluate', ok=False, frameId=top['id'], expression=var + '.frame.' + key)
                request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   DAP 从动态库读取自研生成器状态' if resume_library else 'ok   DAP 展开挂起句柄、检查初始化范围、完成状态和旧引用失效')
            return
        if coroutine:
            src = {'path': os.path.join(ROOT, 'tests', 'debug', 'coroutine.bsl')}
            lines = (11, 6, 13, 23)
            bps = request('setBreakpoints', source=src, breakpoints=[{'line': n} for n in lines])['breakpoints']
            assert [b['line'] for b in bps if b['verified']] == list(lines), bps
            request('configurationDone')
            for line, seed, current in [(11, 41, 42), (11, 100, 101), (6, 41, 42),
                                        (13, 41, 52), (6, 100, 101), (13, 100, 111), (23, 18, 21)]:
                tid = event('stopped')['threadId']
                frames = request('stackTrace', threadId=tid, levels=2)['stackFrames']
                assert frames[0]['line'] == line, frames
                selected = frames[1] if line == 6 else frames[0]
                assert selected['name'] == ('coroutine.parent' if line == 23 else 'coroutine.pairs'), frames
                expected = {'start': seed, 'before': 20, 'received': current} if line == 23 else {'seed': seed, 'current': current}
                ref = request('scopes', frameId=selected['id'])['scopes'][0]['variablesReference']
                values = request('variables', variablesReference=ref)['variables']
                for name, value in expected.items():
                    assert [v['value'] for v in values if v['name'] == name] == [str(value)], values
                    assert request('evaluate', frameId=selected['id'], expression=name)['result'] == str(value)
                if line == 23:
                    request('setBreakpoints', source=src, breakpoints=[])
                request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   DAP 交错恢复、回调切帧和 await 后的局部变量')
            return
        if inlined == 'cross':
            src = {'path': os.path.join(ROOT, 'tests', 'debug', 'aggregate_inner.bsl')}
            bp = request('setBreakpoints', source=src, breakpoints=[{'line': 7}])['breakpoints'][0]
            assert bp['verified'] and bp['line'] == 7, bp
            request('configurationDone')
            for lines, values in [([7, 13, 105], ['7', '5', '3']), ([7, 106], ['16', '3'])]:
                stop = event('stopped')
                assert stop['hitBreakpointIds'] == [bp['id']], stop
                tid = stop['threadId']
                frames = request('stackTrace', threadId=tid, levels=len(lines))['stackFrames']
                assert [f['line'] for f in frames] == lines, frames
                assert len({f['instructionPointerReference'] for f in frames}) == 1, frames
                for f, value in zip(frames, values):
                    assert f['source']['name'] == ('aggregate.bsl' if f['line'] >= 100 else 'aggregate_inner.bsl'), f
                    assert request('evaluate', expression='same', frameId=f['id'])['result'] == value
                request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   DAP 跨文件内联断点共享编号并恢复调用方文件')
            return
        if inlined:
            if inlined == 'aggregate':
                name = 'c_capture'
                expected = [('aggregate.leaf', 84), ('aggregate.middle', 90), ('abi_inline', 96)]
                same = ('5', '4', '3')
                second = [('aggregate.leaf', 84), ('abi_inline', 97)]
                later = ('16', '3')
            else:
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
        if objects:
            source = os.path.join(ROOT, 'tests', 'debug', 'object.bsl')
            if sys.platform == 'win32' and source[1:2] == ':':
                source = source[0].swapcase() + source[1:]  # 编辑器发来的盘符可能与编译目录相反
            src = {'path': source}
            bp = request('setBreakpoints', source=src, breakpoints=[{'line': 13}])['breakpoints'][0]
            assert bp['verified'] and bp['line'] == 13, bp
            request('configurationDone')
            stop = event('stopped')
            assert stop['reason'] == 'breakpoint' and stop['hitBreakpointIds'] == [bp['id']], stop
            tid = stop['threadId']
            frames = request('stackTrace', threadId=tid, levels=2)['stackFrames']
            assert frames[0]['line'] == 13 and frames[0]['source']['name'] == 'object.bsl', frames
            assert frames[1]['source']['name'] == 'object.c', frames
            for name, value in [('x', '7'), ('next', '10')]:
                assert request('evaluate', expression=name, frameId=frames[0]['id'])['result'] == value
            bp = request('setBreakpoints', source=src, breakpoints=[{'line': 18}])['breakpoints'][0]
            assert bp['verified'] and bp['line'] == 18, bp
            request('continue', threadId=tid)
            stop = event('stopped')
            assert stop['hitBreakpointIds'] == [bp['id']], stop
            tid = stop['threadId']
            top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
            assert top['line'] == 18, top
            for name, value in [('digit', '249'), ('mask', '4000000000'), ('big', '-9000000000'),
                                ('wide', '4294967331'), ('total', '-706214349')]:
                assert request('evaluate', expression=name, frameId=top['id'])['result'] == value
            bp = request('setBreakpoints', source=src, breakpoints=[
                {'line': 44, 'condition': 'packet.samples[0] + packet.serial == 2'}])['breakpoints'][0]
            assert bp['verified'] and bp['line'] == 44, bp
            request('continue', threadId=tid)
            stop = event('stopped')
            assert stop['hitBreakpointIds'] == [bp['id']], stop
            tid = stop['threadId']
            top = request('stackTrace', threadId=tid, levels=1)['stackFrames'][0]
            assert top['line'] == 44, top
            def evaluate(expr, ok=True):
                return request('evaluate', ok=ok, expression=expr, frameId=top['id'])
            assert evaluate('packet.serial')['result'] == '-9'
            assert evaluate('packet.cell.payload.halves[1]')['result'] == '4660'
            assert evaluate('packet.samples[1] * 2')['result'] == '-44'
            for bad in ('packet.samples[-1]', 'packet.samples[3]', 'packet.samples[]',
                        'packet.samples[18446744073709551616]', 'packet.point[0]', 'packet.samples[1]x'):
                evaluate(bad, False)
            ref = evaluate('packet')['variablesReference']
            fields = request('variables', variablesReference=ref, filter='named', start=2, count=2)['variables']
            assert [f['name'] for f in fields] == ['samples', 'point'], fields
            assert fields[0]['indexedVariables'] == 3
            ref = fields[0]['variablesReference']
            assert evaluate('packet.samples')['variablesReference'] == ref
            chunk = request('variables', variablesReference=ref, filter='indexed', start=1, count=3)['variables']
            assert [(v['name'], v['value']) for v in chunk] == [('[1]', '-22'), ('[2]', '33')], chunk
            assert not request('variables', variablesReference=ref, start=3)['variables']
            assert not request('variables', variablesReference=ref, filter='named')['variables']
            request('setBreakpoints', source=src, breakpoints=[])
            request('continue', threadId=tid)
            assert event('exited')['exitCode'] == 0
            event('terminated')
            request('disconnect')
            assert p.wait(timeout=5) == 0
            print('ok   DAP 跨对象换断点，读取混合宽度形参、调用者和局部变量')
            return
        src = {'path': os.path.join(ROOT, 'tests', 'debug', 'hello.bsl')}
        bp = request('setBreakpoints', source=src, breakpoints=[{'line': 12}])['breakpoints'][0]
        assert bp['verified'] and bp['line'] == 12, bp
        request('configurationDone')
        stop = event('stopped')
        tid = stop['threadId']
        assert stop['reason'] == 'breakpoint' and stop['hitBreakpointIds'] == [bp['id']]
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
        for bad in ('name[6]', 'name[-1]', 'name.ptr[0]'):
            request('evaluate', ok=False, expression=bad, frameId=top['id'])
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
        request('continue', threadId=tid)
        assert event('exited')['exitCode'] == 0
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
        coroutine_debug(basalt, tool)
        if x64:
            object_files(basalt, env['clang'], tool)
            inline_debug(basalt, env['clang'], tool)
        probe = build(basalt, 'tests/debug/arguments.bsl')
        if sys.platform == 'linux' and x64 and env['target'].endswith('-gnu'):
            elf_runtime(basalt, env['clang'])
        native(basalt, hello, env['clang'], probe)
        dap(basalt, hello)
        dap(basalt, probe, interrupt=True)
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
    dz = build(basalt, 'tests/cases/run/div_zero.bsl')
    t = lldb(tool, dz, 'div_zero', ['b bs_panic', 'run', 'bt', 'kill'])
    check('panic stack: bs_panic <- div (div_zero.bsl:9) <- main (div_zero.bsl:13)', t,
          r'frame #0: [^\n]*`bs_panic\(.*frame #1: [^\n]*`div_zero\.div\(a=7, b=0\) at div_zero\.bsl:9.*frame #2: [^\n]*`div_zero\.main(\(\))? at div_zero\.bsl:13')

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
    t = lldb(tool, ct, 'containers', [f'command script import "{script}"', 'b containers.bsl:25', 'run', 'frame variable xs text m q s n', 'kill'])
    check('a List shows its items', t, r'\) xs = len=2 \{\s*\[0\] = 4\s*\[1\] = 5')
    check('a List(u8) shows as a string', t, r'\) text = "hey"')
    check('a HashMap shows [key] = value for the full slots only', t, r'\) m = len=2 \{\s*\[(7|9)\] = (70|90)\s*\[(7|9)\] = (70|90)\s*\}')
    check('a Deque shows its elements front to back (not the ring buffer)', t, r'\) q = len=2 \{\s*\[0\] = 2\s*\[1\] = 1\s*\}')
    check('a Set shows its keys', t, r'\) s = len=1 \{\s*\[0\] = 3\s*\}')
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
