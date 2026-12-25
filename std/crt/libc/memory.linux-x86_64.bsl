//! memcpy、memmove、memset（x86_64 的 Linux，System V 的调用约定：rdi、rsi、rdx，返回值在 rax）。
//! Windows 的在 memory.windows-x86_64.bsl（同一套分档，寄存器不一样），别的架构用 memory.bsl 的

// 分档（2026-12-24；以前整个是一条 rep movsb / stosb）：rep 启动一次要几十个周期，拷大块快、拷几个字节很亏——
// 往字符串缓冲里接几个字节这样的短拷贝最多（编译器检查 ORM 的测试包时，换成这一版以前 memcpy 自己占 4%）。
//   1～3 字节：头、中间、尾各一个字节；4～8：头尾各 4 个字节（中间重叠）；9～16：头尾各 8 个；
//   17～32：头尾各 16 个（SSE2，x86_64 都有）；33～64：头两个、尾两个 16 字节；
//   memcpy 的 65～128：前 64、后 64 各拷一遍；再大的 rep movsb（有 ERMS 的 CPU 上大块快）。
// 64 以内都是先全读出来再写：重叠也对，memmove 和 memcpy 共用这一段。同 Zig 的 compiler_rt、glibc 的小块做法。
// LLVM 把定长的小拷贝自己展开，调到这里的是变长的

// 这个文件是 tools/gen/libc_memory.py 生成的（两种调用约定同一份模板，只差寄存器）：改那个脚本，不改这里
@naked
export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) void { // C 的原型返回 dst：汇编把它放进 rax
    #asm(
        \\movq %rdi, %rax
        \\cmpq $16, %rdx
        \\ja 3f
        \\cmpq $8, %rdx
        \\ja 2f
        \\cmpq $4, %rdx
        \\jae 1f
        \\testq %rdx, %rdx
        \\je 0f
        \\movzbl (%rsi), %ecx
        \\movzbl -1(%rsi,%rdx), %r8d
        \\movq %rdx, %r10
        \\shrq $1, %r10
        \\movzbl (%rsi,%r10), %r9d
        \\movb %cl, (%rdi)
        \\movb %r9b, (%rdi,%r10)
        \\movb %r8b, -1(%rdi,%rdx)
        \\0:
        \\retq
        \\1:
        \\movl (%rsi), %ecx
        \\movl -4(%rsi,%rdx), %r8d
        \\movl %ecx, (%rdi)
        \\movl %r8d, -4(%rdi,%rdx)
        \\retq
        \\2:
        \\movq (%rsi), %rcx
        \\movq -8(%rsi,%rdx), %r8
        \\movq %rcx, (%rdi)
        \\movq %r8, -8(%rdi,%rdx)
        \\retq
        \\3:
        \\cmpq $32, %rdx
        \\ja 4f
        \\movups (%rsi), %xmm0
        \\movups -16(%rsi,%rdx), %xmm1
        \\movups %xmm0, (%rdi)
        \\movups %xmm1, -16(%rdi,%rdx)
        \\retq
        \\4:
        \\cmpq $64, %rdx
        \\ja 9f
        \\movups (%rsi), %xmm0
        \\movups 16(%rsi), %xmm1
        \\movups -32(%rsi,%rdx), %xmm2
        \\movups -16(%rsi,%rdx), %xmm3
        \\movups %xmm0, (%rdi)
        \\movups %xmm1, 16(%rdi)
        \\movups %xmm2, -32(%rdi,%rdx)
        \\movups %xmm3, -16(%rdi,%rdx)
        \\retq
        \\9:
        \\cmpq $128, %rdx
        \\ja 8f
        \\movups (%rsi), %xmm0
        \\movups 16(%rsi), %xmm1
        \\movups 32(%rsi), %xmm2
        \\movups 48(%rsi), %xmm3
        \\movups %xmm0, (%rdi)
        \\movups %xmm1, 16(%rdi)
        \\movups %xmm2, 32(%rdi)
        \\movups %xmm3, 48(%rdi)
        \\movups -64(%rsi,%rdx), %xmm0
        \\movups -48(%rsi,%rdx), %xmm1
        \\movups -32(%rsi,%rdx), %xmm2
        \\movups -16(%rsi,%rdx), %xmm3
        \\movups %xmm0, -64(%rdi,%rdx)
        \\movups %xmm1, -48(%rdi,%rdx)
        \\movups %xmm2, -32(%rdi,%rdx)
        \\movups %xmm3, -16(%rdi,%rdx)
        \\retq
        \\8:
        \\movq %rdx, %rcx
        \\rep movsb
        \\retq
    );
}

// 64 以内同 memcpy（先读完再写）；再大的：目标在源的后面、又有重叠就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rdi, %rax
        \\cmpq $16, %rdx
        \\ja 3f
        \\cmpq $8, %rdx
        \\ja 2f
        \\cmpq $4, %rdx
        \\jae 1f
        \\testq %rdx, %rdx
        \\je 0f
        \\movzbl (%rsi), %ecx
        \\movzbl -1(%rsi,%rdx), %r8d
        \\movq %rdx, %r10
        \\shrq $1, %r10
        \\movzbl (%rsi,%r10), %r9d
        \\movb %cl, (%rdi)
        \\movb %r9b, (%rdi,%r10)
        \\movb %r8b, -1(%rdi,%rdx)
        \\0:
        \\retq
        \\1:
        \\movl (%rsi), %ecx
        \\movl -4(%rsi,%rdx), %r8d
        \\movl %ecx, (%rdi)
        \\movl %r8d, -4(%rdi,%rdx)
        \\retq
        \\2:
        \\movq (%rsi), %rcx
        \\movq -8(%rsi,%rdx), %r8
        \\movq %rcx, (%rdi)
        \\movq %r8, -8(%rdi,%rdx)
        \\retq
        \\3:
        \\cmpq $32, %rdx
        \\ja 4f
        \\movups (%rsi), %xmm0
        \\movups -16(%rsi,%rdx), %xmm1
        \\movups %xmm0, (%rdi)
        \\movups %xmm1, -16(%rdi,%rdx)
        \\retq
        \\4:
        \\cmpq $64, %rdx
        \\ja 9f
        \\movups (%rsi), %xmm0
        \\movups 16(%rsi), %xmm1
        \\movups -32(%rsi,%rdx), %xmm2
        \\movups -16(%rsi,%rdx), %xmm3
        \\movups %xmm0, (%rdi)
        \\movups %xmm1, 16(%rdi)
        \\movups %xmm2, -32(%rdi,%rdx)
        \\movups %xmm3, -16(%rdi,%rdx)
        \\retq
        \\9:
        \\movq %rdx, %rcx
        \\cmpq %rsi, %rdi
        \\jbe 8f
        \\leaq (%rsi,%rcx), %r8
        \\cmpq %r8, %rdi
        \\jae 8f
        \\leaq -1(%rsi,%rcx), %rsi
        \\leaq -1(%rdi,%rcx), %rdi
        \\std
        \\rep movsb
        \\cld
        \\retq
        \\8:
        \\rep movsb
        \\retq
    );
}

// 那个字节先铺满 8 个字节（乘 0x0101…01）；64 以内头尾重叠着写，再大的 rep stosb
@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rdi, %r9
        \\movzbl %sil, %eax
        \\movabsq $0x0101010101010101, %r8
        \\imulq %rax, %r8
        \\movq %r9, %rax
        \\cmpq $16, %rdx
        \\ja 3f
        \\cmpq $8, %rdx
        \\ja 2f
        \\cmpq $4, %rdx
        \\jae 1f
        \\testq %rdx, %rdx
        \\je 0f
        \\movq %rdx, %r10
        \\shrq $1, %r10
        \\movb %r8b, (%rdi)
        \\movb %r8b, (%rdi,%r10)
        \\movb %r8b, -1(%rdi,%rdx)
        \\0:
        \\retq
        \\1:
        \\movl %r8d, (%rdi)
        \\movl %r8d, -4(%rdi,%rdx)
        \\retq
        \\2:
        \\movq %r8, (%rdi)
        \\movq %r8, -8(%rdi,%rdx)
        \\retq
        \\3:
        \\movq %r8, %xmm0
        \\punpcklqdq %xmm0, %xmm0
        \\cmpq $32, %rdx
        \\ja 4f
        \\movups %xmm0, (%rdi)
        \\movups %xmm0, -16(%rdi,%rdx)
        \\retq
        \\4:
        \\cmpq $64, %rdx
        \\ja 9f
        \\movups %xmm0, (%rdi)
        \\movups %xmm0, 16(%rdi)
        \\movups %xmm0, -32(%rdi,%rdx)
        \\movups %xmm0, -16(%rdi,%rdx)
        \\retq
        \\9:
        \\movq %rdx, %rcx
        \\movl %r8d, %eax
        \\rep stosb
        \\movq %r9, %rax
        \\retq
    );
}
