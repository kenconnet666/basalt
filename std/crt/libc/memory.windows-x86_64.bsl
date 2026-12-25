//! memcpy、memmove、memset（x86_64 的 Windows，Win64 的调用约定：rcx、rdx、r8，返回值在 rax；rdi、rsi 要还原）。
//! Linux 的在 memory.linux-x86_64.bsl（同一套分档，寄存器不一样），别的架构用 memory.bsl 的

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
        \\cmpq $16, %r8
        \\ja 3f
        \\cmpq $8, %r8
        \\ja 2f
        \\cmpq $4, %r8
        \\jae 1f
        \\testq %r8, %r8
        \\je 0f
        \\movzbl (%rdx), %r9d
        \\movzbl -1(%rdx,%r8), %r10d
        \\movq %r8, %rax
        \\shrq $1, %rax
        \\movzbl (%rdx,%rax), %r11d
        \\movb %r9b, (%rcx)
        \\movb %r11b, (%rcx,%rax)
        \\movb %r10b, -1(%rcx,%r8)
        \\0:
        \\movq %rcx, %rax
        \\retq
        \\1:
        \\movl (%rdx), %r9d
        \\movl -4(%rdx,%r8), %r10d
        \\movl %r9d, (%rcx)
        \\movl %r10d, -4(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\2:
        \\movq (%rdx), %r9
        \\movq -8(%rdx,%r8), %r10
        \\movq %r9, (%rcx)
        \\movq %r10, -8(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\3:
        \\cmpq $32, %r8
        \\ja 4f
        \\movups (%rdx), %xmm0
        \\movups -16(%rdx,%r8), %xmm1
        \\movups %xmm0, (%rcx)
        \\movups %xmm1, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\4:
        \\cmpq $64, %r8
        \\ja 9f
        \\movups (%rdx), %xmm0
        \\movups 16(%rdx), %xmm1
        \\movups -32(%rdx,%r8), %xmm2
        \\movups -16(%rdx,%r8), %xmm3
        \\movups %xmm0, (%rcx)
        \\movups %xmm1, 16(%rcx)
        \\movups %xmm2, -32(%rcx,%r8)
        \\movups %xmm3, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\9:
        \\cmpq $128, %r8
        \\ja 8f
        \\movups (%rdx), %xmm0
        \\movups 16(%rdx), %xmm1
        \\movups 32(%rdx), %xmm2
        \\movups 48(%rdx), %xmm3
        \\movups %xmm0, (%rcx)
        \\movups %xmm1, 16(%rcx)
        \\movups %xmm2, 32(%rcx)
        \\movups %xmm3, 48(%rcx)
        \\movups -64(%rdx,%r8), %xmm0
        \\movups -48(%rdx,%r8), %xmm1
        \\movups -32(%rdx,%r8), %xmm2
        \\movups -16(%rdx,%r8), %xmm3
        \\movups %xmm0, -64(%rcx,%r8)
        \\movups %xmm1, -48(%rcx,%r8)
        \\movups %xmm2, -32(%rcx,%r8)
        \\movups %xmm3, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\8:
        \\movq %rcx, %rax
        \\movq %rdi, %r9
        \\movq %rsi, %r10
        \\movq %rcx, %rdi
        \\movq %rdx, %rsi
        \\movq %r8, %rcx
        \\rep movsb
        \\movq %r9, %rdi
        \\movq %r10, %rsi
        \\retq
    );
}

// 64 以内同 memcpy（先读完再写）；再大的：目标在源的后面、又有重叠就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void { // 返回 dst（rax）
    #asm(
        \\cmpq $16, %r8
        \\ja 3f
        \\cmpq $8, %r8
        \\ja 2f
        \\cmpq $4, %r8
        \\jae 1f
        \\testq %r8, %r8
        \\je 0f
        \\movzbl (%rdx), %r9d
        \\movzbl -1(%rdx,%r8), %r10d
        \\movq %r8, %rax
        \\shrq $1, %rax
        \\movzbl (%rdx,%rax), %r11d
        \\movb %r9b, (%rcx)
        \\movb %r11b, (%rcx,%rax)
        \\movb %r10b, -1(%rcx,%r8)
        \\0:
        \\movq %rcx, %rax
        \\retq
        \\1:
        \\movl (%rdx), %r9d
        \\movl -4(%rdx,%r8), %r10d
        \\movl %r9d, (%rcx)
        \\movl %r10d, -4(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\2:
        \\movq (%rdx), %r9
        \\movq -8(%rdx,%r8), %r10
        \\movq %r9, (%rcx)
        \\movq %r10, -8(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\3:
        \\cmpq $32, %r8
        \\ja 4f
        \\movups (%rdx), %xmm0
        \\movups -16(%rdx,%r8), %xmm1
        \\movups %xmm0, (%rcx)
        \\movups %xmm1, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\4:
        \\cmpq $64, %r8
        \\ja 9f
        \\movups (%rdx), %xmm0
        \\movups 16(%rdx), %xmm1
        \\movups -32(%rdx,%r8), %xmm2
        \\movups -16(%rdx,%r8), %xmm3
        \\movups %xmm0, (%rcx)
        \\movups %xmm1, 16(%rcx)
        \\movups %xmm2, -32(%rcx,%r8)
        \\movups %xmm3, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\9:
        \\movq %rcx, %rax
        \\movq %rdi, %r9
        \\movq %rsi, %r10
        \\movq %rcx, %rdi
        \\movq %rdx, %rsi
        \\movq %r8, %rcx
        \\cmpq %rsi, %rdi
        \\jbe 8f
        \\leaq (%rsi,%rcx), %r11
        \\cmpq %r11, %rdi
        \\jae 8f
        \\leaq -1(%rsi,%rcx), %rsi
        \\leaq -1(%rdi,%rcx), %rdi
        \\std
        \\rep movsb
        \\cld
        \\jmp 7f
        \\8:
        \\rep movsb
        \\7:
        \\movq %r9, %rdi
        \\movq %r10, %rsi
        \\retq
    );
}

// 那个字节先铺满 8 个字节（乘 0x0101…01）；64 以内头尾重叠着写，再大的 rep stosb
@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movzbl %dl, %eax
        \\movabsq $0x0101010101010101, %r9
        \\imulq %rax, %r9
        \\cmpq $16, %r8
        \\ja 3f
        \\cmpq $8, %r8
        \\ja 2f
        \\cmpq $4, %r8
        \\jae 1f
        \\testq %r8, %r8
        \\je 0f
        \\movq %r8, %r10
        \\shrq $1, %r10
        \\movb %r9b, (%rcx)
        \\movb %r9b, (%rcx,%r10)
        \\movb %r9b, -1(%rcx,%r8)
        \\0:
        \\movq %rcx, %rax
        \\retq
        \\1:
        \\movl %r9d, (%rcx)
        \\movl %r9d, -4(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\2:
        \\movq %r9, (%rcx)
        \\movq %r9, -8(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\3:
        \\movq %r9, %xmm0
        \\punpcklqdq %xmm0, %xmm0
        \\cmpq $32, %r8
        \\ja 4f
        \\movups %xmm0, (%rcx)
        \\movups %xmm0, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\4:
        \\cmpq $64, %r8
        \\ja 9f
        \\movups %xmm0, (%rcx)
        \\movups %xmm0, 16(%rcx)
        \\movups %xmm0, -32(%rcx,%r8)
        \\movups %xmm0, -16(%rcx,%r8)
        \\movq %rcx, %rax
        \\retq
        \\9:
        \\movq %rcx, %r11
        \\movq %rdi, %r10
        \\movq %rcx, %rdi
        \\movl %r9d, %eax
        \\movq %r8, %rcx
        \\rep stosb
        \\movq %r10, %rdi
        \\movq %r11, %rax
        \\retq
    );
}
