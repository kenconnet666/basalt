"""selfhost/a64/encode.bsl 的测试向量：每条指令（或一串，';' 分开）用 clang 汇编（--target=aarch64-linux-gnu）、
llvm-objcopy 取出字节，生成 basalt 的测试块（一条一个比较，对不上时报是哪一条），替换文件结尾“测试”那一节。

    python tools/gen/a64_vectors.py          # 重新生成
"""
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TARGET = os.path.join(ROOT, 'selfhost', 'a64', 'encode.bsl')
MARK = '// ---------------------------------------------------------------- 测试（期望的字节'

# （汇编，编码器的调用）。返回 bool 的调用写成 '_ = …'
CASES = [
    ('传送和立即数', [
        ('mov x0, x1', 'a.mov_rr(.x, .x0, .x1)'),
        ('mov w3, w30', 'a.mov_rr(.w, .x3, .x30)'),
        ('mov x29, sp', 'a.mov_rr(.x, .x29, .sp)'),
        ('mov sp, x29', 'a.mov_rr(.x, .sp, .x29)'),
        ('movz x0, #0x1234, lsl #16', 'a.movz(.x, .x0, 0x1234, 1)'),
        ('movk x5, #0xbeef, lsl #48', 'a.movk(.x, .x5, 0xbeef, 3)'),
        ('movn w2, #7', 'a.movn(.w, .x2, 7, 0)'),
        ('mov x0, #0', 'a.mov_imm(.x, .x0, 0)'),
        ('mov x1, #42', 'a.mov_imm(.x, .x1, 42)'),
        ('mov x2, #-1', 'a.mov_imm(.x, .x2, 0xffffffffffffffff)'),
        ('mov w3, #-2', 'a.mov_imm(.w, .x3, 0xfffffffe)'),
        ('mov x4, #0x10000', 'a.mov_imm(.x, .x4, 0x10000)'),
        ('mov x5, #0xffffffffffff1234', 'a.mov_imm(.x, .x5, 0xffffffffffff1234)'),
        ('mov x6, #0x5555555555555555', 'a.mov_imm(.x, .x6, 0x5555555555555555)'),
        ('mov w7, #0xff00ff00', 'a.mov_imm(.w, .x7, 0xff00ff00)'),
        ('movz x8, #0x5678; movk x8, #0x1234, lsl #16', 'a.mov_imm(.x, .x8, 0x12345678)'),
        ('movz x9, #0x9abc; movk x9, #0x5678, lsl #16; movk x9, #0x1234, lsl #32; movk x9, #0xf, lsl #48', 'a.mov_imm(.x, .x9, 0x000f123456789abc)'),
        ('movn x10, #0x1233; movk x10, #0xfff0, lsl #48', 'a.mov_imm(.x, .x10, 0xfff0ffffffffedcc)'),
        ('movz w11, #0x5678; movk w11, #0x1234, lsl #16', 'a.mov_imm(.w, .x11, 0x12345678)'),
    ]),
    ('加减', [
        ('add x0, x1, x2', 'a.add_rr(.x, .x0, .x1, .x2)'),
        ('add w0, w1, w2', 'a.add_rr(.w, .x0, .x1, .x2)'),
        ('sub x3, x4, x5', 'a.sub_rr(.x, .x3, .x4, .x5)'),
        ('adds x6, x7, x8', 'a.adds_rr(.x, .x6, .x7, .x8)'),
        ('subs w9, w10, w11', 'a.subs_rr(.w, .x9, .x10, .x11)'),
        ('add x0, x1, x2, lsl #3', 'a.add_shifted(.x, .x0, .x1, .x2, .lsl, 3)'),
        ('sub x0, x1, x2, asr #7', 'a.sub_shifted(.x, .x0, .x1, .x2, .asr, 7)'),
        ('add sp, sp, x16', 'a.add_rr(.x, .sp, .sp, .x16)'),
        ('sub x0, sp, x1', 'a.sub_rr(.x, .x0, .sp, .x1)'),
        ('cmp x1, x2', 'a.cmp_rr(.x, .x1, .x2)'),
        ('cmn w3, w4', 'a.cmn_rr(.w, .x3, .x4)'),
        ('neg x5, x6', 'a.neg(.x, .x5, .x6)'),
        ('add x0, x1, #4095', '_ = a.add_imm(.x, .x0, .x1, 4095)'),
        ('add x0, x1, #1, lsl #12', '_ = a.add_imm(.x, .x0, .x1, 4096)'),
        ('sub sp, sp, #32', '_ = a.sub_imm(.x, .sp, .sp, 32)'),
        ('add x29, sp, #16', '_ = a.add_imm(.x, .x29, .sp, 16)'),
        ('subs w0, w1, #10', '_ = a.subs_imm(.w, .x0, .x1, 10)'),
        ('cmp x2, #255', '_ = a.cmp_imm(.x, .x2, 255)'),
        ('cmn w3, #1', '_ = a.cmn_imm(.w, .x3, 1)'),
        ('sub x4, x5, #0xabc, lsl #12', '_ = a.sub_imm(.x, .x4, .x5, 0xabc000)'),
    ]),
    ('逻辑', [
        ('and x0, x1, x2', 'a.and_rr(.x, .x0, .x1, .x2)'),
        ('orr w3, w4, w5', 'a.orr_rr(.w, .x3, .x4, .x5)'),
        ('eor x6, x7, x8', 'a.eor_rr(.x, .x6, .x7, .x8)'),
        ('ands x9, x10, x11', 'a.ands_rr(.x, .x9, .x10, .x11)'),
        ('bic x0, x1, x2', 'a.bic_rr(.x, .x0, .x1, .x2)'),
        ('orn w0, w1, w2', 'a.orn_rr(.w, .x0, .x1, .x2)'),
        ('mvn x3, x4', 'a.mvn(.x, .x3, .x4)'),
        ('tst w5, w6', 'a.tst_rr(.w, .x5, .x6)'),
        ('and x0, x1, #0xff', '_ = a.and_imm(.x, .x0, .x1, 0xff)'),
        ('and w0, w1, #0xffff', '_ = a.and_imm(.w, .x0, .x1, 0xffff)'),
        ('orr x2, x3, #0x8000000000000000', '_ = a.orr_imm(.x, .x2, .x3, 0x8000000000000000)'),
        ('eor x4, x5, #0xaaaaaaaaaaaaaaaa', '_ = a.eor_imm(.x, .x4, .x5, 0xaaaaaaaaaaaaaaaa)'),
        ('and x6, x7, #0xfffffffffffffff0', '_ = a.and_imm(.x, .x6, .x7, 0xfffffffffffffff0)'),
        ('tst x8, #0x1', '_ = a.tst_imm(.x, .x8, 1)'),
        ('ands w9, w10, #0x7ffffffe', '_ = a.ands_imm(.w, .x9, .x10, 0x7ffffffe)'),
        ('and x11, x12, #0x00ff00ff00ff00ff', '_ = a.and_imm(.x, .x11, .x12, 0x00ff00ff00ff00ff)'),
        ('orr w13, w14, #0x3c3c3c3c', '_ = a.orr_imm(.w, .x13, .x14, 0x3c3c3c3c)'),
    ]),
    ('移位、扩展、位段', [
        ('lsl x0, x1, x2', 'a.shift_rr(.x, .lsl, .x0, .x1, .x2)'),
        ('lsr w3, w4, w5', 'a.shift_rr(.w, .lsr, .x3, .x4, .x5)'),
        ('asr x6, x7, x8', 'a.shift_rr(.x, .asr, .x6, .x7, .x8)'),
        ('ror x9, x10, x11', 'a.shift_rr(.x, .ror, .x9, .x10, .x11)'),
        ('lsl x0, x1, #3', 'a.shift_ri(.x, .lsl, .x0, .x1, 3)'),
        ('lsl w0, w1, #31', 'a.shift_ri(.w, .lsl, .x0, .x1, 31)'),
        ('lsr x2, x3, #63', 'a.shift_ri(.x, .lsr, .x2, .x3, 63)'),
        ('asr w4, w5, #1', 'a.shift_ri(.w, .asr, .x4, .x5, 1)'),
        ('ror x6, x7, #13', 'a.shift_ri(.x, .ror, .x6, .x7, 13)'),
        ('sxtb x0, w1', 'a.sext(.x, .x0, .x1, .b)'),
        ('sxth w2, w3', 'a.sext(.w, .x2, .x3, .h)'),
        ('sxtw x4, w5', 'a.sext(.x, .x4, .x5, .w)'),
        ('uxtb w6, w7', 'a.zext(.x6, .x7, .b)'),
        ('uxth w8, w9', 'a.zext(.x8, .x9, .h)'),
        ('mov w10, w11', 'a.zext(.x10, .x11, .w)'),
        ('ubfx x0, x1, #4, #8', 'a.ubfx(.x, .x0, .x1, 4, 8)'),
        ('sbfx w2, w3, #0, #5', 'a.sbfx(.w, .x2, .x3, 0, 5)'),
        ('bfi x4, x5, #16, #8', 'a.bfi(.x, .x4, .x5, 16, 8)'),
    ]),
    ('乘除、位运算', [
        ('mul x0, x1, x2', 'a.mul(.x, .x0, .x1, .x2)'),
        ('mul w3, w4, w5', 'a.mul(.w, .x3, .x4, .x5)'),
        ('madd x6, x7, x8, x9', 'a.madd(.x, .x6, .x7, .x8, .x9)'),
        ('msub w10, w11, w12, w13', 'a.msub(.w, .x10, .x11, .x12, .x13)'),
        ('smulh x0, x1, x2', 'a.smulh(.x0, .x1, .x2)'),
        ('umulh x3, x4, x5', 'a.umulh(.x3, .x4, .x5)'),
        ('smull x6, w7, w8', 'a.smull(.x6, .x7, .x8)'),
        ('umull x9, w10, w11', 'a.umull(.x9, .x10, .x11)'),
        ('sdiv x0, x1, x2', 'a.sdiv(.x, .x0, .x1, .x2)'),
        ('udiv w3, w4, w5', 'a.udiv(.w, .x3, .x4, .x5)'),
        ('clz x6, x7', 'a.clz(.x, .x6, .x7)'),
        ('rbit w8, w9', 'a.rbit(.w, .x8, .x9)'),
        ('rev x10, x11', 'a.rev(.x, .x10, .x11)'),
        ('rev w12, w13', 'a.rev(.w, .x12, .x13)'),
        ('rev16 w14, w15', 'a.rev16(.w, .x14, .x15)'),
    ]),
    ('条件选择', [
        ('csel x0, x1, x2, eq', 'a.csel(.x, .x0, .x1, .x2, .eq)'),
        ('csel w3, w4, w5, lt', 'a.csel(.w, .x3, .x4, .x5, .lt)'),
        ('csinc x6, x7, x8, hi', 'a.csinc(.x, .x6, .x7, .x8, .hi)'),
        ('csinv x9, x10, x11, ge', 'a.csinv(.x, .x9, .x10, .x11, .ge)'),
        ('csneg w12, w13, w14, mi', 'a.csneg(.w, .x12, .x13, .x14, .mi)'),
        ('cset w0, ne', 'a.cset(.w, .x0, .ne)'),
        ('cset x1, lo', 'a.cset(.x, .x1, .lo)'),
        ('csetm x2, gt', 'a.csetm(.x, .x2, .gt)'),
    ]),
    ('跳转和其他', [
        ('br x16', 'a.br(.x16)'),
        ('blr x8', 'a.blr(.x8)'),
        ('ret', 'a.ret()'),
        ('nop', 'a.nop()'),
        ('brk #0x3e8', 'a.brk(1000)'),
        ('svc #0', 'a.svc(0)'),
        ('dmb ish', 'a.dmb_ish()'),
        ('mrs x0, TPIDR_EL0', 'a.read_tp(.x0)'),
    ]),
    ('读写内存', [
        ('ldr x0, [x1]', '_ = a.load(.x, .x0, .x1, 0)'),
        ('ldr x0, [sp, #8]', '_ = a.load(.x, .x0, .sp, 8)'),
        ('ldr w2, [x3, #16380]', '_ = a.load(.w, .x2, .x3, 16380)'),
        ('ldrh w4, [x5, #2]', '_ = a.load(.h, .x4, .x5, 2)'),
        ('ldrb w6, [x7, #4095]', '_ = a.load(.b, .x6, .x7, 4095)'),
        ('ldur x8, [x29, #-8]', '_ = a.load(.x, .x8, .x29, -8)'),
        ('ldur w9, [x10, #3]', '_ = a.load(.w, .x9, .x10, 3)'),
        ('ldrsb x0, [x1, #1]', '_ = a.load_signed(.b, .x, .x0, .x1, 1)'),
        ('ldrsb w2, [x3]', '_ = a.load_signed(.b, .w, .x2, .x3, 0)'),
        ('ldrsh x4, [x5, #6]', '_ = a.load_signed(.h, .x, .x4, .x5, 6)'),
        ('ldrsw x6, [x7, #12]', '_ = a.load_signed(.w, .x, .x6, .x7, 12)'),
        ('ldursw x8, [x9, #-4]', '_ = a.load_signed(.w, .x, .x8, .x9, -4)'),
        ('str x0, [sp, #24]', '_ = a.store(.x, .x0, .sp, 24)'),
        ('str w1, [x2, #4]', '_ = a.store(.w, .x1, .x2, 4)'),
        ('strh w3, [x4]', '_ = a.store(.h, .x3, .x4, 0)'),
        ('strb wzr, [x5, #7]', '_ = a.store(.b, .zr, .x5, 7)'),
        ('stur x6, [x29, #-16]', '_ = a.store(.x, .x6, .x29, -16)'),
        ('ldr x0, [x1, x2, lsl #3]', 'a.load_indexed(.x, .x0, .x1, .x2, true)'),
        ('ldrb w3, [x4, x5]', 'a.load_indexed(.b, .x3, .x4, .x5, false)'),
        ('str w6, [x7, x8, lsl #2]', 'a.store_indexed(.w, .x6, .x7, .x8, true)'),
        ('str x30, [sp, #-16]!', 'a.store_pre(.x30, .sp, -16)'),
        ('ldr x30, [sp], #16', 'a.load_post(.x30, .sp, 16)'),
        ('stp x29, x30, [sp, #-32]!', 'a.stp(.x29, .x30, .sp, -32, .pre)'),
        ('ldp x29, x30, [sp], #32', 'a.ldp(.x29, .x30, .sp, 32, .post)'),
        ('stp x19, x20, [sp, #16]', 'a.stp(.x19, .x20, .sp, 16, .offset)'),
        ('ldp x21, x22, [x29, #-48]', 'a.ldp(.x21, .x22, .x29, -48, .offset)'),
        ('stp d8, d9, [sp, #48]', 'a.stp_d(.v8, .v9, .sp, 48, .offset)'),
        ('ldp d10, d11, [sp], #16', 'a.ldp_d(.v10, .v11, .sp, 16, .post)'),
        ('ldr s0, [x1, #4]', '_ = a.fload(.s, .v0, .x1, 4)'),
        ('ldr d2, [sp, #16]', '_ = a.fload(.d, .v2, .sp, 16)'),
        ('ldr h3, [x4, #2]', '_ = a.fload(.h, .v3, .x4, 2)'),
        ('ldur d5, [x29, #-8]', '_ = a.fload(.d, .v5, .x29, -8)'),
        ('str s6, [x7]', '_ = a.fstore(.s, .v6, .x7, 0)'),
        ('str d8, [sp, #32760]', '_ = a.fstore(.d, .v8, .sp, 32760)'),
        ('ldr q0, [x1, #32]', '_ = a.load_q(.v0, .x1, 32)'),
        ('str q2, [sp, #16]', '_ = a.store_q(.v2, .sp, 16)'),
        ('ldur q3, [x4, #-16]', '_ = a.load_q(.v3, .x4, -16)'),
    ]),
    ('标量浮点', [
        ('fmov d0, d1', 'a.fmov(.d, .v0, .v1)'),
        ('fmov s2, s3', 'a.fmov(.s, .v2, .v3)'),
        ('fadd d0, d1, d2', 'a.fadd(.d, .v0, .v1, .v2)'),
        ('fsub s3, s4, s5', 'a.fsub(.s, .v3, .v4, .v5)'),
        ('fmul d6, d7, d8', 'a.fmul(.d, .v6, .v7, .v8)'),
        ('fdiv s9, s10, s11', 'a.fdiv(.s, .v9, .v10, .v11)'),
        ('fmax d0, d1, d2', 'a.fmax(.d, .v0, .v1, .v2)'),
        ('fmin s0, s1, s2', 'a.fmin(.s, .v0, .v1, .v2)'),
        ('fmaxnm d3, d4, d5', 'a.fmaxnm(.d, .v3, .v4, .v5)'),
        ('fminnm d6, d7, d8', 'a.fminnm(.d, .v6, .v7, .v8)'),
        ('fneg d0, d1', 'a.fneg(.d, .v0, .v1)'),
        ('fabs s2, s3', 'a.fabs(.s, .v2, .v3)'),
        ('fsqrt d4, d5', 'a.fsqrt(.d, .v4, .v5)'),
        ('frintn d0, d1', 'a.frint(.d, .n, .v0, .v1)'),
        ('frintm s2, s3', 'a.frint(.s, .m, .v2, .v3)'),
        ('frintz d4, d5', 'a.frint(.d, .z, .v4, .v5)'),
        ('frinta d6, d7', 'a.frint(.d, .a, .v6, .v7)'),
        ('frintp s8, s9', 'a.frint(.s, .p, .v8, .v9)'),
        ('frintx d10, d11', 'a.frint(.d, .x, .v10, .v11)'),
        ('fmadd d0, d1, d2, d3', 'a.fmadd(.d, .v0, .v1, .v2, .v3)'),
        ('fmsub s4, s5, s6, s7', 'a.fmsub(.s, .v4, .v5, .v6, .v7)'),
        ('fcvt d0, s1', 'a.fcvt(.d, .s, .v0, .v1)'),
        ('fcvt s2, d3', 'a.fcvt(.s, .d, .v2, .v3)'),
        ('fcvt h4, s5', 'a.fcvt(.h, .s, .v4, .v5)'),
        ('fcvt d6, h7', 'a.fcvt(.d, .h, .v6, .v7)'),
        ('fcmp d0, d1', 'a.fcmp(.d, .v0, .v1)'),
        ('fcmp s2, #0.0', 'a.fcmp_zero(.s, .v2)'),
        ('fcsel d0, d1, d2, gt', 'a.fcsel(.d, .v0, .v1, .v2, .gt)'),
        ('scvtf d0, x1', 'a.scvtf(.d, .x, .v0, .x1)'),
        ('scvtf s2, w3', 'a.scvtf(.s, .w, .v2, .x3)'),
        ('ucvtf d4, w5', 'a.ucvtf(.d, .w, .v4, .x5)'),
        ('fcvtzs x0, d1', 'a.fcvtzs(.x, .d, .x0, .v1)'),
        ('fcvtzs w2, s3', 'a.fcvtzs(.w, .s, .x2, .v3)'),
        ('fcvtzu x4, s5', 'a.fcvtzu(.x, .s, .x4, .v5)'),
        ('fmov d0, x1', 'a.fmov_from_gp(.d, .v0, .x1)'),
        ('fmov s2, w3', 'a.fmov_from_gp(.s, .v2, .x3)'),
        ('fmov x4, d5', 'a.fmov_to_gp(.d, .x4, .v5)'),
        ('fmov w6, s7', 'a.fmov_to_gp(.s, .x6, .v7)'),
    ]),
]


def toolchain():
    out = subprocess.run(['powershell', '-NoProfile', '-File', os.path.join(ROOT, 'tools', 'toolchain', 'toolchain.ps1'), '-Print'],
                         capture_output=True, text=True, check=True).stdout.strip()
    return os.path.join(out, 'bin')


def encode(lines):
    bin_dir = toolchain()
    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, 'v.s')
        obj = os.path.join(d, 'v.o')
        with open(src, 'w') as f:
            f.write('.text\n')
            for i, line in enumerate(lines):
                f.write(f'L{i}:\n')
                for part in line.split(';'):
                    f.write(f'  {part.strip()}\n')
            f.write(f'L{len(lines)}:\n')
        subprocess.run([os.path.join(bin_dir, 'clang'), '--target=aarch64-linux-gnu', '-c', src, '-o', obj], check=True)
        dump = subprocess.run([os.path.join(bin_dir, 'llvm-objdump'), '-t', obj], capture_output=True, text=True, check=True).stdout
        subprocess.run([os.path.join(bin_dir, 'llvm-objcopy'), '-O', 'binary', '--only-section=.text', obj, os.path.join(d, 't.bin')], check=True)
        data = open(os.path.join(d, 't.bin'), 'rb').read()
    addr = {}
    for m in re.finditer(r'^([0-9a-f]{16})\s.*\s(L\d+)$', dump, re.M):
        addr[int(m.group(2)[1:])] = int(m.group(1), 16)
    return [data[addr[i]:addr[i + 1]] for i in range(len(lines))]


def main():
    text = [MARK + '：同样的指令用 clang 汇编、llvm-objcopy 取出；tools/gen/a64_vectors.py 生成，别手改）', '']
    text.append('fn same(a: *const Asm, from: u32, want: []const u8) bool {')
    text.append('    return a.bytes()[from..] == want;')
    text.append('}')
    n = 0
    for title, cases in CASES:
        encoded = encode([c[0] for c in cases])
        text.append('')
        text.append(f'test "a64 编码：{title}" {{')
        text.append('    var arena = mem.Arena.init(mem.c_allocator());')
        text.append('    defer arena.deinit();')
        text.append('    var a = Asm.init(&arena);')
        text.append('    var at: u32 = 0;')
        for (asm, call), b in zip(cases, encoded):
            want = ', '.join(f'0x{x:02x}' for x in b)
            text.append('    at = a.pos();')
            text.append(f'    {call};')
            text.append(f'    try #expect(same(&a, at, &.{{ {want} }})); // {asm}')
            n += 1
        text.append('}')
    src = open(TARGET, encoding='utf-8').read()
    i = src.find(MARK)
    if i < 0:
        src = src.rstrip('\n') + '\n\n'
        i = len(src)
    open(TARGET, 'w', encoding='utf-8', newline='\n').write(src[:i] + '\n'.join(text) + '\n')
    print(f'{n} vectors')


if __name__ == '__main__':
    sys.exit(main())
