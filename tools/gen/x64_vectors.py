"""selfhost/x64/encode.bsl 和 assembler.bsl 的测试向量：每条指令用 clang 汇编、llvm-objcopy 取出字节，
生成 basalt 的测试块（一条指令一个比较，对不上时报是哪一条），替换两个文件结尾“测试”那一节：
encode.bsl 的是编码器的调用（Intel 语法的指令）、assembler.bsl 的是自己的汇编器（AT&T 语法的一行，同 #asm 的模板）。

    python tools/gen/x64_vectors.py          # 重新生成
"""
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TARGET = os.path.join(ROOT, 'selfhost', 'x64', 'encode.bsl')
ASM_TARGET = os.path.join(ROOT, 'selfhost', 'x64', 'assembler.bsl')
MARK = '// ---------------------------------------------------------------- 测试（期望的字节'

# （Intel 语法的指令，编码器的调用）。clang 对同一条指令有更短的写法时（rax 专用的 imm32、移 1 位的 D1）挑别的寄存器 / 位数，让两边一样
CASES = [
    ('传送', [
        ('mov rax, rbx', 'a.mov_rr(.q, .rax, .rbx)'),
        ('mov r8d, esi', 'a.mov_rr(.d, .r8, .rsi)'),
        ('mov sil, al', 'a.mov_rr(.b, .rsi, .rax)'),
        ('mov r15w, cx', 'a.mov_rr(.w, .r15, .rcx)'),
        ('mov rax, qword ptr [rbp - 8]', 'a.load(.q, .rax, Mem.at(.rbp, -8))'),
        ('mov r12d, dword ptr [rsp + 16]', 'a.load(.d, .r12, Mem.at(.rsp, 16))'),
        ('mov rdx, qword ptr [r13]', 'a.load(.q, .rdx, Mem.at(.r13, 0))'),
        ('mov dil, byte ptr [r12]', 'a.load(.b, .rdi, Mem.at(.r12, 0))'),
        ('mov rax, qword ptr [rbx + 8*rcx + 0x1000]', 'a.load(.q, .rax, .{ .base = .rbx, .index = .rcx, .scale = 8, .disp = 0x1000 })'),
        ('mov qword ptr [rbp - 400], r9', 'a.store(.q, Mem.at(.rbp, -400), .r9)'),
        ('mov word ptr [rax + 2], dx', 'a.store(.w, Mem.at(.rax, 2), .rdx)'),
        ('mov rax, 1', 'a.mov_ri(.q, .rax, 1)'),
        ('mov r10d, 0xffffffff', 'a.mov_ri(.q, .r10, 0xffffffff)'),
        ('movabs rcx, 0x123456789', 'a.mov_ri(.q, .rcx, 0x123456789)'),
        ('mov edi, -1', 'a.mov_ri(.d, .rdi, -1)'),
        ('mov sil, 5', 'a.mov_ri(.b, .rsi, 5)'),
        ('mov ax, 0x1234', 'a.mov_ri(.w, .rax, 0x1234)'),
        ('mov qword ptr [rbp - 16], -1', 'a.store_imm(.q, Mem.at(.rbp, -16), -1)'),
        ('mov byte ptr [rsp], 7', 'a.store_imm(.b, Mem.at(.rsp, 0), 7)'),
        ('movzx eax, sil', 'a.movzx(.d, .b, .rax, .{ .reg = 6 })'),
        ('movzx r9, word ptr [rbp - 2]', 'a.movzx(.q, .w, .r9, .{ .mem = Mem.at(.rbp, -2) })'),
        ('movsx rax, al', 'a.movsx(.q, .b, .rax, .{ .reg = 0 })'),
        ('movsxd rcx, edx', 'a.movsx(.q, .d, .rcx, .{ .reg = 2 })'),
        ('movsx r8d, word ptr [rax]', 'a.movsx(.d, .w, .r8, .{ .mem = Mem.at(.rax, 0) })'),
        ('lea rax, [rbp - 32]', 'a.lea(.rax, Mem.at(.rbp, -32))'),
        ('lea r11, [rsp + 8]', 'a.lea(.r11, Mem.at(.rsp, 8))'),
        ('mov rax, qword ptr fs:[0]', 'a.thread_pointer(.rax)'),
        ('mov r9, qword ptr fs:[0]', 'a.thread_pointer(.r9)'),
        ('push rbp', 'a.push(.rbp)'),
        ('push r12', 'a.push(.r12)'),
        ('pop r15', 'a.pop(.r15)'),
    ]),
    ('算术', [
        ('add rax, rcx', 'a.alu_rr(.add, .q, .rax, .rcx)'),
        ('sub r10d, r11d', 'a.alu_rr(.sub, .d, .r10, .r11)'),
        ('cmp sil, dil', 'a.alu_rr(.cmp, .b, .rsi, .rdi)'),
        ('xor eax, eax', 'a.alu_rr(.xor, .d, .rax, .rax)'),
        ('add rax, qword ptr [rbp - 8]', 'a.alu_rm(.add, .q, .rax, Mem.at(.rbp, -8))'),
        ('and rcx, 0xff', 'a.alu_ri(.and_, .q, .rcx, 0xff)'),
        ('cmp edx, 7', 'a.alu_ri(.cmp, .d, .rdx, 7)'),
        ('sub rsp, 40', 'a.alu_ri(.sub, .q, .rsp, 40)'),
        ('add cx, 1000', 'a.alu_ri(.add, .w, .rcx, 1000)'),
        ('cmp cl, 9', 'a.alu_ri(.cmp, .b, .rcx, 9)'),
        ('cmp qword ptr [rbp - 8], 0', 'a.alu_mi(.cmp, .q, Mem.at(.rbp, -8), 0)'),
        ('test rax, rax', 'a.test_rr(.q, .rax, .rax)'),
        ('test dil, dil', 'a.test_rr(.b, .rdi, .rdi)'),
        ('imul rax, r8', 'a.imul_rr(.q, .rax, .r8)'),
        ('imul rcx, rcx, 24', 'a.imul_rri(.q, .rcx, .rcx, 24)'),
        ('imul rax, rdx, 1000', 'a.imul_rri(.q, .rax, .rdx, 1000)'),
        ('neg rcx', 'a.unary(.neg, .q, .{ .reg = 1 })'),
        ('not r8d', 'a.unary(.not, .d, .{ .reg = 8 })'),
        ('idiv rbx', 'a.unary(.idiv, .q, .{ .reg = 3 })'),
        ('div cl', 'a.unary(.div, .b, .{ .reg = 1 })'),
        ('mul qword ptr [rbp - 8]', 'a.unary(.mul, .q, .{ .mem = Mem.at(.rbp, -8) })'),
        ('shl rax, cl', 'a.shift_cl(.shl, .q, .rax)'),
        ('sar r9d, cl', 'a.shift_cl(.sar, .d, .r9)'),
        ('shr rdx, 3', 'a.shift_ri(.shr, .q, .rdx, 3)'),
        ('rol sil, 2', 'a.shift_ri(.rol, .b, .rsi, 2)'),
        ('cqo', 'a.sign_extend_rdx(.q)'),
        ('cdq', 'a.sign_extend_rdx(.d)'),
        ('sete al', 'a.setcc(.e, .rax)'),
        ('setl sil', 'a.setcc(.l, .rsi)'),
        ('seta r9b', 'a.setcc(.a, .r9)'),
        ('cmovne rax, rcx', 'a.cmov(.ne, .q, .rax, .rcx)'),
        ('bsf rax, rcx', 'a.bsf(.q, .rax, .rcx)'),
        ('bsr r9d, edx', 'a.bsr(.d, .r9, .rdx)'),
        ('bswap rax', 'a.bswap(.q, .rax)'),
        ('bswap r10d', 'a.bswap(.d, .r10)'),
    ]),
    ('双精度移位', [
        ('shld rdx, rax, cl', 'a.shld_cl(.q, .rdx, .rax)'),
        ('shrd rax, rdx, cl', 'a.shrd_cl(.q, .rax, .rdx)'),
        ('shld r9, r10, cl', 'a.shld_cl(.q, .r9, .r10)'),
    ]),
    ('Windows 的尾声和线程局部变量', [
        ('lea rsp, [rbp]', 'a.lea(.rsp, Mem.at(.rbp, 0))'),
        ('mov rax, qword ptr [rax + 8*r11]', 'a.load(.q, .rax, .{ .base = .rax, .index = .r11, .scale = 8 })'),
        ('mov r11d, dword ptr [rcx + 4*rdx + 16]', 'a.load(.d, .r11, .{ .base = .rcx, .index = .rdx, .scale = 4, .disp = 16 })'),
    ]),
    ('原子操作', [
        ('lock xadd qword ptr [rdx], rax', 'a.lock_xadd(.q, Mem.at(.rdx, 0), .rax)'),
        ('lock xadd dword ptr [rcx + 8], r9d', 'a.lock_xadd(.d, Mem.at(.rcx, 8), .r9)'),
        ('lock cmpxchg qword ptr [rdx], rcx', 'a.lock_cmpxchg(.q, Mem.at(.rdx, 0), .rcx)'),
        ('lock cmpxchg byte ptr [rdx], sil', 'a.lock_cmpxchg(.b, Mem.at(.rdx, 0), .rsi)'),
        ('xchg qword ptr [rdx], rax', 'a.xchg(.q, Mem.at(.rdx, 0), .rax)'),
        ('xchg word ptr [r8], cx', 'a.xchg(.w, Mem.at(.r8, 0), .rcx)'),
        ('mfence', 'a.mfence()'),
        ('pause', 'a.pause()'),
    ]),
    ('跳转和调用', [
        ('ret', 'a.ret()'),
        ('ud2', 'a.ud2()'),
        ('int3', 'a.int3()'),
        ('call rax', 'a.call_r(.rax)'),
        ('call r11', 'a.call_r(.r11)'),
        ('jmp rcx', 'a.jmp_r(.rcx)'),
    ]),
    ('浮点', [
        ('movsd xmm0, qword ptr [rbp - 8]', 'a.fload(true, .xmm0, Mem.at(.rbp, -8))'),
        ('movss dword ptr [rsp + 4], xmm9', 'a.fstore(false, Mem.at(.rsp, 4), .xmm9)'),
        ('movaps xmm1, xmm10', 'a.fmov(.xmm1, .xmm10)'),
        ('addsd xmm0, xmm1', 'a.farith(.add, true, .xmm0, .xmm1)'),
        ('divss xmm8, xmm2', 'a.farith(.div, false, .xmm8, .xmm2)'),
        ('sqrtsd xmm3, xmm3', 'a.farith(.sqrt, true, .xmm3, .xmm3)'),
        ('ucomisd xmm0, xmm1', 'a.ucomi(true, .xmm0, .xmm1)'),
        ('ucomiss xmm12, xmm0', 'a.ucomi(false, .xmm12, .xmm0)'),
        ('cvtsi2sd xmm0, rax', 'a.int_to_float(true, .q, .xmm0, .rax)'),
        ('cvtsi2ss xmm2, r9d', 'a.int_to_float(false, .d, .xmm2, .r9)'),
        ('cvttsd2si rax, xmm0', 'a.float_to_int(true, .q, .rax, .xmm0)'),
        ('cvtsd2ss xmm0, xmm1', 'a.float_resize(false, .xmm0, .xmm1)'),
        ('cvtss2sd xmm0, xmm1', 'a.float_resize(true, .xmm0, .xmm1)'),
        ('movq xmm0, rax', 'a.gpr_to_xmm(.q, .xmm0, .rax)'),
        ('movd ecx, xmm3', 'a.xmm_to_gpr(.d, .rcx, .xmm3)'),
        ('xorpd xmm0, xmm1', 'a.fxor(true, .xmm0, .xmm1)'),
        ('andps xmm2, xmm2', 'a.fand(false, .xmm2, .xmm2)'),
    ]),
    ('整块的 xmm、AES-NI、pclmulqdq、FMA、MXCSR', [
        ('movdqu xmm0, xmmword ptr [rax]', 'a.movdqu_load(.xmm0, Mem.at(.rax, 0))'),
        ('movdqu xmmword ptr [rbp - 16], xmm2', 'a.movdqu_store(Mem.at(.rbp, -16), .xmm2)'),
        ('aesenc xmm0, xmm1', 'a.aes(.enc, .xmm0, .xmm1)'),
        ('aesdeclast xmm3, xmm0', 'a.aes(.dec_last, .xmm3, .xmm0)'),
        ('aesimc xmm0, xmm0', 'a.aes(.imc, .xmm0, .xmm0)'),
        ('aeskeygenassist xmm0, xmm0, 1', 'a.aeskeygenassist(.xmm0, .xmm0, 1)'),
        ('pclmulqdq xmm3, xmm1, 0x10', 'a.pclmulqdq(.xmm3, .xmm1, 0x10)'),
        ('pxor xmm3, xmm0', 'a.pxor(.xmm3, .xmm0)'),
        ('pslldq xmm3, 8', 'a.pslldq(.xmm3, 8)'),
        ('vfmadd213sd xmm0, xmm1, xmm2', 'a.vfmadd213(true, .xmm0, .xmm1, .xmm2)'),
        ('vfmadd213ss xmm0, xmm1, xmm2', 'a.vfmadd213(false, .xmm0, .xmm1, .xmm2)'),
        ('stmxcsr dword ptr [rax]', 'a.stmxcsr(Mem.at(.rax, 0))'),
        ('ldmxcsr dword ptr [rsp + 8]', 'a.ldmxcsr(Mem.at(.rsp, 8))'),
    ]),
]


# 汇编器（AT&T 语法，同 #asm 的模板）：跳到标签的不在这里比（clang 挑短跳转，自己的都是 rel32），由用例跑出来对；
# 同编码器的向量，clang 有更短的写法时（rax 专用的 imm32）挑别的寄存器
ATT_CASES = [
    ('传送和地址', [
        'movq %rax, %rbx', 'movl %ecx, %r8d', 'movb %al, %sil', 'movw %dx, %r15w', 'movq -8(%rbp), %rax', 'movl 16(%rsp), %r12d',
        'movq (%r13), %rdx', 'movq 0x1000(%rbx,%rcx,8), %rax', 'movq %r9, -400(%rbp)', 'movw %dx, 2(%rax)', 'movl $1, %eax',
        'movl $-1, %edi', 'movabsq $0x123456789, %rcx', 'movq $-1, -16(%rbp)', 'movb $7, (%rsp)', 'movq %gs:0x20, %rax',
        'movq %fs:0, %r9', 'leaq 24(%rsp), %rcx', 'leaq (%rsi,%rcx), %r11', 'leaq _tls_used(%rip), %rax', 'pushq %rbp', 'pushq %r12',
        'popq %r15', 'movzbl %sil, %eax', 'movzwq -2(%rbp), %r9', 'movsbq %al, %rax', 'movslq %edx, %rcx', 'movq %xmm0, %rax',
        'movq %rax, %xmm1', 'movd %xmm3, %ecx',
    ]),
    ('算术和位运算', [
        'addq %rcx, %rax', 'subl %r11d, %r10d', 'cmpb %dil, %sil', 'xorl %eax, %eax', 'addq -8(%rbp), %rax', 'orq %rax, -8(%rbp)',
        'andq $0xff, %rcx', 'cmpl $7, %edx', 'subq $40, %rsp', 'subq $0x1000, %rcx', 'orq $0, (%rcx)', 'cmpq %rsi, %rdi',
        'testq %rax, %rax', 'testl $0x200, %ecx', 'shlq $3, %rax', 'sarl $1, %edx', 'shrq %cl, %r8', 'rolw $8, %ax', 'notq %rcx',
        'negl %eax', 'mulq %rcx', 'divq %r8', 'idivl %r9d', 'imulq %rcx, %rax', 'imulq $24, %rdx, %rax', 'incl %eax', 'decq (%rdi)',
        'bswapq %rax', 'bsfq %rcx, %rax', 'cmovneq %rcx, %rax', 'sete %al', 'setb %r10b', 'xchgq %rax, (%rdi)', 'adcq %rdx, %rax',
        'sbbq $0, %rcx',
    ]),
    ('固定的和别的', [
        'ret', 'ud2', 'int3', 'pause', 'cpuid', 'xgetbv', 'rdtsc', 'fninit', 'syscall', 'mfence', 'cqto', 'rep movsb', 'rep stosb',
        'fnstcw 4(%rsp)', 'fldcw 4(%rsp)', 'stmxcsr (%rsp)', 'ldmxcsr 8(%rsp)', 'callq *%r12', 'jmpq *%rax', 'callq *8(%rax)',
        'callq bs_linux_start', 'jmp memcpy', 'movups %xmm6, 0(%rsp)', 'movups 16(%rsp), %xmm15', 'movaps %xmm7, -32(%rbp)',
        'movdqu (%rax), %xmm1', 'pushq 0x08(%r10)', 'popq (%rsp)', 'pushq $0', 'pushq $-1', 'pushq $0x12345', 'leaq 0(%rip), %rax', 'movq 16(%rip), %rcx',
    ]),
]


def toolchain():
    out = subprocess.run(['powershell', '-NoProfile', '-File', os.path.join(ROOT, 'tools', 'toolchain', 'toolchain.ps1'), '-Print'],
                         capture_output=True, text=True, check=True).stdout.strip()
    return os.path.join(out, 'bin')


def encode(lines, att=False):
    bin_dir = toolchain()
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, 'v.s')
        obj = os.path.join(d, 'v.o')
        with open(src, 'w') as f:
            f.write('.text\n' if att else '.intel_syntax noprefix\n.text\n')
            for i, line in enumerate(lines):
                f.write(f'L{i}:\n  {line}\n')
            f.write(f'L{len(lines)}:\n')
        subprocess.run([os.path.join(bin_dir, 'clang'), '--target=x86_64-linux-gnu', '-c', src, '-o', obj], check=True)
        dump = subprocess.run([os.path.join(bin_dir, 'llvm-objdump'), '-d', '--no-show-raw-insn', '-t', obj],
                              capture_output=True, text=True, check=True).stdout
        raw = subprocess.run([os.path.join(bin_dir, 'llvm-objcopy'), '-O', 'binary', '--only-section=.text', obj, os.path.join(d, 't.bin')], check=True)
        data = open(os.path.join(d, 't.bin'), 'rb').read()
    # 标签的地址：符号表里 L0 … Ln（局部标签 .L 不进符号表，这里用的 L 会进）
    addr = {}
    for m in re.finditer(r'^([0-9a-f]{16})\s.*\s(L\d+)$', dump, re.M):
        addr[int(m.group(2)[1:])] = int(m.group(1), 16)
    out = []
    for i in range(len(lines)):
        out.append(data[addr[i]:addr[i + 1]])
    return out


def main():
    groups = []
    for title, cases in CASES:
        groups.append((title, cases, encode([c[0] for c in cases])))
    text = [MARK + '：同样的指令用 clang 汇编、llvm-objdump 读出；tools/gen/x64_vectors.py 生成，别手改）', '']
    text.append('fn same(a: *const Asm, from: u32, want: []const u8) bool {')
    text.append('    return a.bytes()[from..] == want;')
    text.append('}')
    for title, cases, encoded in groups:
        text.append('')
        text.append(f'test "x64 编码：{title}" {{')
        text.append('    var arena = mem.Arena.init(mem.c_allocator());')
        text.append('    defer arena.deinit();')
        text.append('    var a = Asm.init(&arena);')
        text.append('    var at: u32 = 0;')
        for (asm, call), b in zip(cases, encoded):
            want = ', '.join(f'0x{x:02x}' for x in b)
            text.append('    at = a.pos();')
            text.append(f'    {call};')
            text.append(f'    try #expect(same(&a, at, &.{{ {want} }})); // {asm}')
        text.append('}')
    src = open(TARGET, encoding='utf-8').read()
    i = src.index(MARK)
    open(TARGET, 'w', encoding='utf-8', newline='\n').write(src[:i] + '\n'.join(text) + '\n')
    print(f'{sum(len(c) for _, c, _ in groups)} vectors')
    att(sum(len(c) for _, c in ATT_CASES))


# 汇编器的测试：一行交给 Assembler.text，比编出来的字节
def att(n):
    text = [MARK + '：同样的一行用 clang 汇编、llvm-objcopy 取出；tools/gen/x64_vectors.py 生成，别手改）', '']
    text.append('fn assembles(line: []const u8, want: []const u8) bool {')
    text.append('    var arena = mem.Arena.init(mem.c_allocator());')
    text.append('    defer arena.deinit();')
    text.append('    var a = Asm.init(&arena);')
    text.append('    var s = Assembler.init(&arena, &a, |_| => 0);')
    text.append('    s.text(line) catch return false;')
    text.append('    return a.bytes() == want;')
    text.append('}')
    for title, lines in ATT_CASES:
        encoded = encode(lines, att=True)
        text.append('')
        text.append(f'test "x64 汇编器：{title}" {{')
        for line, b in zip(lines, encoded):
            want = ', '.join(f'0x{x:02x}' for x in b)
            text.append(f'    try #expect(assembles("{line}", &.{{ {want} }}));')
        text.append('}')
    src = open(ASM_TARGET, encoding='utf-8').read()
    i = src.find(MARK)
    if i < 0:
        i = len(src)
        src = src.rstrip('\n') + '\n\n'
    open(ASM_TARGET, 'w', encoding='utf-8', newline='\n').write(src[:i] + '\n'.join(text) + '\n')
    print(f'{n} assembler vectors')


if __name__ == '__main__':
    sys.exit(main())
