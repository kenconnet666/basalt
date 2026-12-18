//! memcpy 这几个（System V 的调用约定：rdi、rsi、rdx；返回值在 rax）。生成的代码、LLVM 后端都会调到这里。
//! rep movsb / stosb：有 ERMS 的 CPU 上大块快，小块也过得去；LLVM 把定长的小拷贝自己展开，调到这里的多是变长的。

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

export fn strcmp(a: [*:0]const u8, b: [*:0]const u8) i32 {
    var i: usize = 0;
    while (a[i] != 0 and a[i] == b[i]) i += 1;
    return a[i] as i32 - b[i] as i32;
}

export fn strncmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i] or a[i] == 0) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// LLVM 在 Linux 上把只和 0 比的 memcmp 换成 bcmp
export fn bcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return 1;
    }
    return 0;
}
