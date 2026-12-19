//! memcpy、memmove、memset（x86_64 的 Linux）：rep movsb / stosb。Windows 的在 memory.windows-x86_64.bsl，别的架构用 memory.bsl 的

// System V 的调用约定：rdi、rsi、rdx，返回值在 rax。rep movsb / stosb：有 ERMS 的 CPU 上大块快，小块也过得去；
// LLVM 把定长的小拷贝自己展开，调到这里的多是变长的

@naked
export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) void { // C 的原型返回 dst：汇编把它放进 rax
    #asm(
        \\movq %rdi, %rax
        \\movq %rdx, %rcx
        \\rep movsb
        \\retq
    );
}

// 重叠时：目标在源的后面就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rdi, %rax
        \\movq %rdx, %rcx
        \\cmpq %rsi, %rdi
        \\jbe 1f
        \\leaq (%rsi,%rcx), %r8
        \\cmpq %r8, %rdi
        \\jae 1f
        \\leaq -1(%rsi,%rcx), %rsi
        \\leaq -1(%rdi,%rcx), %rdi
        \\std
        \\rep movsb
        \\cld
        \\retq
        \\1:
        \\rep movsb
        \\retq
    );
}

@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rdi, %r8
        \\movl %esi, %eax
        \\movq %rdx, %rcx
        \\rep stosb
        \\movq %r8, %rax
        \\retq
    );
}
