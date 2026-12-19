//! memcpy、memmove、memset（x86_64 的 Windows，Win64 的调用约定）。Linux 的在 memory.linux-x86_64.bsl，别的架构用 memory.bsl 的

// rep movsb / stosb：有 ERMS 的 CPU 上大块快，小块（几十字节）也过得去；LLVM 把定长的小拷贝自己展开，调到这里的多是变长的

@naked
export fn memcpy(dst: [*]u8, src: [*]const u8, n: usize) void { // C 的原型返回 dst：汇编把它放进 rax
    #asm(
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

// 重叠时：目标在源的后面就从后往前拷（方向标志拷完复位）
@naked
export fn memmove(dst: [*]u8, src: [*]const u8, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rcx, %rax
        \\movq %rdi, %r9
        \\movq %rsi, %r10
        \\movq %rcx, %rdi
        \\movq %rdx, %rsi
        \\movq %r8, %rcx
        \\cmpq %rsi, %rdi
        \\jbe 1f
        \\leaq (%rsi,%rcx), %r11
        \\cmpq %r11, %rdi
        \\jae 1f
        \\leaq -1(%rsi,%rcx), %rsi
        \\leaq -1(%rdi,%rcx), %rdi
        \\std
        \\rep movsb
        \\cld
        \\jmp 2f
        \\1:
        \\rep movsb
        \\2:
        \\movq %r9, %rdi
        \\movq %r10, %rsi
        \\retq
    );
}

@naked
export fn memset(dst: [*]u8, byte: i32, n: usize) void { // 返回 dst（rax）
    #asm(
        \\movq %rcx, %r9
        \\movq %rdi, %r10
        \\movq %rcx, %rdi
        \\movl %edx, %eax
        \\movq %r8, %rcx
        \\rep stosb
        \\movq %r10, %rdi
        \\movq %r9, %rax
        \\retq
    );
}
