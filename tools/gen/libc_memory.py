"""生成 std/crt/libc/memory.{linux,windows}-x86_64.bsl：x86_64 的 memcpy / memmove / memset 按长度分档的汇编。
两种调用约定（System V、Win64）同一份模板，只是寄存器不一样——手写两份容易改了一边忘了另一边。
用法：python tools/gen/libc_memory.py（在仓库根；改了分档以后跑，再跑 tests/cases/run/libc_memory.bsl，Linux 的交叉编出来在 WSL 里跑）"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

HEAD = {
    "linux": '''//! memcpy、memmove、memset（x86_64 的 Linux，System V 的调用约定：rdi、rsi、rdx，返回值在 rax）。
//! Windows 的在 memory.windows-x86_64.bsl（同一套分档，寄存器不一样），别的架构用 memory.bsl 的
''',
    "windows": '''//! memcpy、memmove、memset（x86_64 的 Windows，Win64 的调用约定：rcx、rdx、r8，返回值在 rax；rdi、rsi 要还原）。
//! Linux 的在 memory.linux-x86_64.bsl（同一套分档，寄存器不一样），别的架构用 memory.bsl 的
''',
}

NOTE = '''
// 分档（2026-12-24；以前整个是一条 rep movsb / stosb）：rep 启动一次要几十个周期，拷大块快、拷几个字节很亏——
// 往字符串缓冲里接几个字节这样的短拷贝最多（编译器检查 ORM 的测试包时，换成这一版以前 memcpy 自己占 4%）。
//   1～3 字节：头、中间、尾各一个字节；4～8：头尾各 4 个字节（中间重叠）；9～16：头尾各 8 个；
//   17～32：头尾各 16 个（SSE2，x86_64 都有）；33～64：头两个、尾两个 16 字节；
//   memcpy 的 65～128：前 64、后 64 各拷一遍；再大的 rep movsb（有 ERMS 的 CPU 上大块快）。
// 64 以内都是先全读出来再写：重叠也对，memmove 和 memcpy 共用这一段。同 Zig 的 compiler_rt、glibc 的小块做法。
// LLVM 把定长的小拷贝自己展开，调到这里的是变长的
'''


def small(D, S, N, t0, t1, t2, t3, ret):
    """64 字节以内（先读完再写）；大于 64 的跳到 9:。t0～t3：四个能随便用的 64 位寄存器（不是 rax）"""
    b = lambda r: {"rcx": "cl", "rdx": "dl", "r8": "r8b", "r9": "r9b", "r10": "r10b", "r11": "r11b", "rsi": "sil",
                   "rdi": "dil"}[r]
    d = lambda r: {"rcx": "ecx", "rdx": "edx", "r8": "r8d", "r9": "r9d", "r10": "r10d", "r11": "r11d", "rsi": "esi",
                   "rdi": "edi"}[r]
    return f'''cmpq $16, %{N}
ja 3f
cmpq $8, %{N}
ja 2f
cmpq $4, %{N}
jae 1f
testq %{N}, %{N}
je 0f
movzbl (%{S}), %{d(t0)}
movzbl -1(%{S},%{N}), %{d(t1)}
movq %{N}, %{t3}
shrq $1, %{t3}
movzbl (%{S},%{t3}), %{d(t2)}
movb %{b(t0)}, (%{D})
movb %{b(t2)}, (%{D},%{t3})
movb %{b(t1)}, -1(%{D},%{N})
0:
{ret}
1:
movl (%{S}), %{d(t0)}
movl -4(%{S},%{N}), %{d(t1)}
movl %{d(t0)}, (%{D})
movl %{d(t1)}, -4(%{D},%{N})
{ret}
2:
movq (%{S}), %{t0}
movq -8(%{S},%{N}), %{t1}
movq %{t0}, (%{D})
movq %{t1}, -8(%{D},%{N})
{ret}
3:
cmpq $32, %{N}
ja 4f
movups (%{S}), %xmm0
movups -16(%{S},%{N}), %xmm1
movups %xmm0, (%{D})
movups %xmm1, -16(%{D},%{N})
{ret}
4:
cmpq $64, %{N}
ja 9f
movups (%{S}), %xmm0
movups 16(%{S}), %xmm1
movups -32(%{S},%{N}), %xmm2
movups -16(%{S},%{N}), %xmm3
movups %xmm0, (%{D})
movups %xmm1, 16(%{D})
movups %xmm2, -32(%{D},%{N})
movups %xmm3, -16(%{D},%{N})
{ret}'''


def mid(D, S, N, ret):
    """memcpy 的 65～128：前 64、后 64 各拷一遍（不重叠，或者两个地址一样）；更大的跳到 8:"""
    return f'''9:
cmpq $128, %{N}
ja 8f
movups (%{S}), %xmm0
movups 16(%{S}), %xmm1
movups 32(%{S}), %xmm2
movups 48(%{S}), %xmm3
movups %xmm0, (%{D})
movups %xmm1, 16(%{D})
movups %xmm2, 32(%{D})
movups %xmm3, 48(%{D})
movups -64(%{S},%{N}), %xmm0
movups -48(%{S},%{N}), %xmm1
movups -32(%{S},%{N}), %xmm2
movups -16(%{S},%{N}), %xmm3
movups %xmm0, -64(%{D},%{N})
movups %xmm1, -48(%{D},%{N})
movups %xmm2, -32(%{D},%{N})
movups %xmm3, -16(%{D},%{N})
{ret}'''


def set_small(D, N, v, t3, ret):
    """memset 的 64 字节以内：v 里是铺满 8 个字节的那个值；大于 64 的跳到 9:"""
    d = {"rcx": "ecx", "rdx": "edx", "r8": "r8d", "r9": "r9d", "r10": "r10d", "r11": "r11d", "rsi": "esi"}
    b = {"rcx": "cl", "rdx": "dl", "r8": "r8b", "r9": "r9b", "r10": "r10b", "r11": "r11b", "rsi": "sil"}
    return f'''cmpq $16, %{N}
ja 3f
cmpq $8, %{N}
ja 2f
cmpq $4, %{N}
jae 1f
testq %{N}, %{N}
je 0f
movq %{N}, %{t3}
shrq $1, %{t3}
movb %{b[v]}, (%{D})
movb %{b[v]}, (%{D},%{t3})
movb %{b[v]}, -1(%{D},%{N})
0:
{ret}
1:
movl %{d[v]}, (%{D})
movl %{d[v]}, -4(%{D},%{N})
{ret}
2:
movq %{v}, (%{D})
movq %{v}, -8(%{D},%{N})
{ret}
3:
movq %{v}, %xmm0
punpcklqdq %xmm0, %xmm0
cmpq $32, %{N}
ja 4f
movups %xmm0, (%{D})
movups %xmm0, -16(%{D},%{N})
{ret}
4:
cmpq $64, %{N}
ja 9f
movups %xmm0, (%{D})
movups %xmm0, 16(%{D})
movups %xmm0, -32(%{D},%{N})
movups %xmm0, -16(%{D},%{N})
{ret}'''


def asm(text):
    return "    #asm(\n" + "\n".join("        \\\\" + l for l in text.strip().split("\n")) + "\n    );"


def linux():
    D, S, N = "rdi", "rsi", "rdx"
    sm = small(D, S, N, "rcx", "r8", "r9", "r10", "retq")
    cpy = f"movq %rdi, %rax\n{sm}\n{mid(D, S, N, 'retq')}\n8:\nmovq %rdx, %rcx\nrep movsb\nretq"
    mov = f'''movq %rdi, %rax
{sm}
9:
movq %rdx, %rcx
cmpq %rsi, %rdi
jbe 8f
leaq (%rsi,%rcx), %r8
cmpq %r8, %rdi
jae 8f
leaq -1(%rsi,%rcx), %rsi
leaq -1(%rdi,%rcx), %rdi
std
rep movsb
cld
retq
8:
rep movsb
retq'''
    st = f'''movq %rdi, %r9
movzbl %sil, %eax
movabsq $0x0101010101010101, %r8
imulq %rax, %r8
movq %r9, %rax
{set_small("rdi", "rdx", "r8", "r10", "retq")}
9:
movq %rdx, %rcx
movl %r8d, %eax
rep stosb
movq %r9, %rax
retq'''
    return cpy, mov, st


def windows():
    D, S, N = "rcx", "rdx", "r8"
    sm = small(D, S, N, "r9", "r10", "r11", "rax", "movq %rcx, %rax\nretq")
    # 小块里 rax 当临时的用，出去以前再放回 dst；rep 的那几条要 rdi、rsi、rcx，rdi、rsi 用完还原
    cpy = f'''{sm}
{mid(D, S, N, 'movq %rcx, %rax' + chr(10) + 'retq')}
8:
movq %rcx, %rax
movq %rdi, %r9
movq %rsi, %r10
movq %rcx, %rdi
movq %rdx, %rsi
movq %r8, %rcx
rep movsb
movq %r9, %rdi
movq %r10, %rsi
retq'''
    mov = f'''{sm}
9:
movq %rcx, %rax
movq %rdi, %r9
movq %rsi, %r10
movq %rcx, %rdi
movq %rdx, %rsi
movq %r8, %rcx
cmpq %rsi, %rdi
jbe 8f
leaq (%rsi,%rcx), %r11
cmpq %r11, %rdi
jae 8f
leaq -1(%rsi,%rcx), %rsi
leaq -1(%rdi,%rcx), %rdi
std
rep movsb
cld
jmp 7f
8:
rep movsb
7:
movq %r9, %rdi
movq %r10, %rsi
retq'''
    st = f'''movzbl %dl, %eax
movabsq $0x0101010101010101, %r9
imulq %rax, %r9
{set_small("rcx", "r8", "r9", "r10", "movq %rcx, %rax" + chr(10) + "retq")}
9:
movq %rcx, %r11
movq %rdi, %r10
movq %rcx, %rdi
movl %r9d, %eax
movq %r8, %rcx
rep stosb
movq %r10, %rdi
movq %r11, %rax
retq'''
    return cpy, mov, st


def emit(which):
    cpy, mov, st = linux() if which == "linux" else windows()
    return f'''{HEAD[which]}{NOTE}
// 这个文件是 tools/gen/libc_memory.py 生成的（两种调用约定同一份模板，只差寄存器）：改那个脚本，不改这里
@naked
export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) void {{ // C 的原型返回 dst：汇编把它放进 rax
{asm(cpy)}
}}

// 64 以内同 memcpy（先读完再写）；再大的：目标在源的后面、又有重叠就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void {{ // 返回 dst（rax）
{asm(mov)}
}}

// 那个字节先铺满 8 个字节（乘 0x0101…01）；64 以内头尾重叠着写，再大的 rep stosb
@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void {{ // 返回 dst（rax）
{asm(st)}
}}
'''


for which in ("linux", "windows"):
    path = ROOT / "std" / "crt" / "libc" / f"memory.{which}-x86_64.bsl"
    path.write_text(emit(which), encoding="utf-8", newline="\n")
    print("wrote", path.relative_to(ROOT))
