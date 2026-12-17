//! Windows 上不链 C 运行时（toolchain.md 第 3 节的 ④）时生成的代码、LLVM 和系统要的那几样：进程入口、TLS 目录、
//! memcpy 这几个、栈探测、__main。只在这样的构建里读进来（load.Program.nocrt；消毒器、覆盖率、PGO、模糊测试、--profile、
//! 热重载、带 C / C++ 源码的包照旧链 C 运行时）。宿主运行时的模块（带 no-builtins：循环不会又换成调 memcpy 这些）。
//! 数学函数在 std/core/math/libm/。现在只有 x86_64（ARM64 的在 CI 上验证以后再加）。

extern fn main(argc: i32, argv: ?*anyopaque) i32; // 编译器生成的 C 的 main（调 bs_rt_init、程序的 main）
extern fn ExitProcess(code: u32) noreturn;
extern fn TerminateProcess(process: *anyopaque, code: u32) i32;
extern fn GetCurrentProcess() *anyopaque;

// 进程入口（lld 的 MinGW 模式默认找 mainCRTStartup）。std.sys.startup 自己读宽字符的命令行（GetCommandLineW），argc / argv 不用。
// 引用一下 TLS 目录（tls_directory 里的 _tls_used）：链接器按名字把它填进 PE 头，有引用才不会被当成没人用的删掉
export fn mainCRTStartup() noreturn {
    _ = #asm("leaq _tls_used(%rip), {0}", .{ .out = .{ "=r", usize } });
    // x87 按扩展精度算（f80）：Windows 起进程时精度控制是 53 位，MinGW 的 C 运行时启动时同样改成 64 位（fninit：控制字 0x037F）
    #asm("fninit", .{ .clobber = .{"memory"} });
    detect_cpu();
    exit(main(0, null));
}

// C 库的 abort（diag.fuzz 这些调的）：同 MSVC 的退出码 3
export fn abort() noreturn {
    _ = TerminateProcess(GetCurrentProcess(), 3);
    unreachable;
}

// C 库的 exit（main 返回、std.io.process.exit）：倒着跑 atexit 登记的，再结束进程（没有 C 运行时就没有要刷的 FILE）。
// panic、崩溃不经这里（std.diag.runtime 的 bs_exit_now：不跑 atexit）
export fn exit(code: i32) noreturn {
    var n = #atomic_rmw(&exit_count, .xchg, 0, .acq_rel);
    while (n > 0) {
        n -= 1;
        exit_handlers[n]();
    }
    ExitProcess(#bit_cast(u32, code));
}

// atexit：程序自己（C 的写法）登记的；C 标准保证至少 32 个
var exit_handlers: [32]*fn () void = undefined;
var exit_count: u32 = 0;
var exit_lock: u32 = 0;

export fn atexit(f: *fn () void) i32 {
    while (#atomic_cmpxchg(&exit_lock, 0, 1, .acquire, .relaxed) != null) {}
    defer #atomic_store(&exit_lock, 0, .release);
    if (exit_count == exit_handlers.len) return -1;
    exit_handlers[exit_count] = f;
    exit_count += 1;
    return 0;
}

// f32 → bf16（compiler-rt 的 __truncsfbf2）：就近舍入到偶数，NaN 留成 NaN（静默的）
export fn __truncsfbf2(a: f32) bf16 {
    const bits = #bit_cast(u32, a);
    if ((bits & 0x7fffffff) > 0x7f800000) return #bit_cast(bf16, #trunc(u16, (bits >> 16) | 0x40));
    const rounded = bits +% 0x7fff +% ((bits >> 16) & 1);
    return #bit_cast(bf16, #trunc(u16, rounded >> 16));
}

// LLVM 把数到 0 为止的循环认成 strlen / wcslen 的调用（这个模块带 no-builtins，这两个自己不会被换）
export fn strlen(s: [*:0]const u8) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

export fn wcslen(s: [*:0]const u16) usize {
    var n: usize = 0;
    while (s[n] != 0) n += 1;
    return n;
}

// 生成的 main（函数名是 main）开头调它：MinGW 的约定是跑 .ctors 里的构造函数。basalt 的程序没有（要构造函数的
// 消毒器、覆盖率这些构建照旧链 C 运行时）
export fn __main() void {}

// ---------------------------------------------------------------- TLS（同 MinGW 的 tlssup.c）
// 编译器把线程局部变量放进 .tls$ 节、按 _tls_index 和段内偏移访问；系统按 _tls_used 这个目录（IMAGE_TLS_DIRECTORY64）
// 给每个线程拷一份 [_tls_start, _tls_end)。开头、结尾的标记各一个字节（.tls 排在 .tls$ 前面、.tls$ZZZ 在后面）。
// 目录里是几个地址：basalt 的全局变量的初值还不能是别的变量的地址，用汇编写数据（这个函数本身不调；导出才会生成）
@naked
export fn bs_tls_directory() void {
    #asm(
        \\.pushsection .tls,"dw"
        \\_tls_start:
        \\.byte 0
        \\.popsection
        \\.pushsection .tls$ZZZ,"dw"
        \\_tls_end:
        \\.byte 0
        \\.popsection
        \\.pushsection .data$_tls_index,"dw"
        \\.globl _tls_index
        \\.p2align 2
        \\_tls_index:
        \\.long 0
        \\.popsection
        \\.pushsection .rdata$T,"dr"
        \\.globl _tls_used
        \\.p2align 3
        \\_tls_used:
        \\.quad _tls_start
        \\.quad _tls_end
        \\.quad _tls_index
        \\.quad _tls_no_callbacks
        \\.long 0
        \\.long 0
        \\_tls_no_callbacks:
        \\.quad 0
        \\.popsection
        \\retq
    );
}

// ---------------------------------------------------------------- memcpy 这几个（Win64：rcx、rdx、r8；rdi、rsi 是被调用方保存的）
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

export fn memcmp(a: [*]const u8, b: [*]const u8, n: usize) i32 {
    for i in [0..n) {
        if (a[i] != b[i]) return a[i] as i32 - b[i] as i32;
    }
    return 0;
}

// 栈探测（MinGW 的 ___chkstk_ms，同 compiler-rt 的 chkstk.S）：rax 是这一帧要的字节数，一页一页往下碰（Windows 的栈按需提交，
// 跳过保护页会访问违例）；除了标志不动别的寄存器，rsp 不动（调用方自己减）
@naked
export fn ___chkstk_ms() void {
    #asm(
        \\pushq %rcx
        \\pushq %rax
        \\cmpq $0x1000, %rax
        \\leaq 24(%rsp), %rcx
        \\jb 1f
        \\2:
        \\subq $0x1000, %rcx
        \\orq $0, (%rcx)
        \\subq $0x1000, %rax
        \\cmpq $0x1000, %rax
        \\ja 2b
        \\1:
        \\subq %rax, %rcx
        \\orq $0, (%rcx)
        \\popq %rax
        \\popq %rcx
        \\retq
    );
}

// ---------------------------------------------------------------- #cpu_supports 读的 __cpu_model / __cpu_features2
// 照 compiler-rt 的 cpu_model/x86.c（getAvailableFeatures）：位号是 LLVM 的 ProcessorFeatures（selfhost/sema/builtins.bsl 的
// cpu_features 的下标），0～31 在 __cpu_model.features、32～127 在 __cpu_features2。进程开头（mainCRTStartup）填一次

const CpuModel = struct { vendor: u32 = 0, kind: u32 = 0, subtype: u32 = 0, features: u32 = 0 };

@export("__cpu_model")
var cpu_model: CpuModel = .{};

@export("__cpu_features2")
var cpu_features2: [3]u32 = .{ 0, 0, 0 };

// cpuid(leaf, sub)：eax、ebx、ecx、edx（rbx 是被调用方保存的）
@naked
fn cpuid(leaf: u32, sub: u32, out: *[4]u32) void {
    #asm(
        \\movq %rbx, %r10
        \\movl %ecx, %eax
        \\movl %edx, %ecx
        \\cpuid
        \\movl %eax, (%r8)
        \\movl %ebx, 4(%r8)
        \\movl %ecx, 8(%r8)
        \\movl %edx, 12(%r8)
        \\movq %r10, %rbx
        \\retq
    );
}

fn set(f: *[4]u32, n: u32) void {
    f[n / 32] |= (1 as u32) << ((n % 32) as u5);
}

fn bit(f: *const [4]u32, n: u32) bool {
    return (f[n / 32] >> ((n % 32) as u5)) & 1 != 0;
}

fn has(r: u32, n: u5) bool {
    return (r >> n) & 1 != 0;
}

fn detect_cpu() void {
    var f = [4]u32{ 0, 0, 0, 0 };
    var r: [4]u32 = undefined;
    cpuid(0, 0, &r);
    const max_leaf = r[0];
    cpu_model.vendor = if (r[1] == 0x756e6547) 1 else if (r[1] == 0x68747541) 2 else 3; // Intel、AMD、别的
    if (max_leaf < 1) return;
    cpuid(1, 0, &r);
    const ecx1 = r[2];
    const edx1 = r[3];
    if (has(edx1, 15)) set(&f, 0); // cmov
    if (has(edx1, 23)) set(&f, 1); // mmx
    if (has(edx1, 25)) set(&f, 3); // sse
    if (has(edx1, 26)) set(&f, 4); // sse2
    if (has(ecx1, 0)) set(&f, 5); // sse3
    if (has(ecx1, 1)) set(&f, 19); // pclmul
    if (has(ecx1, 9)) set(&f, 6); // ssse3
    if (has(ecx1, 13)) set(&f, 39); // cx16
    if (has(ecx1, 19)) set(&f, 7); // sse4.1
    if (has(ecx1, 20)) set(&f, 8); // sse4.2
    if (has(ecx1, 22)) set(&f, 47); // movbe
    if (has(ecx1, 23)) set(&f, 2); // popcnt
    if (has(ecx1, 25)) set(&f, 18); // aes
    if (has(ecx1, 26)) set(&f, 68); // xsave
    if (has(ecx1, 30)) set(&f, 56); // rdrnd
    // 系统存不存 AVX、AVX-512 的寄存器（XCR0）
    var xcr0: u32 = 0;
    if (has(ecx1, 27)) xcr0 = #asm("xgetbv", .{ .out = .{ "={eax}", u32 }, .in = .{.{ "{ecx}", 0 as u32 }}, .clobber = .{"edx"} });
    const avx_save = has(ecx1, 27) and (xcr0 & 6) == 6;
    const avx512_save = avx_save and (xcr0 & 0xe0) == 0xe0;
    if (avx_save and has(ecx1, 28)) set(&f, 9); // avx
    if (avx_save and has(ecx1, 12)) set(&f, 14); // fma
    if (avx_save and has(ecx1, 29)) set(&f, 41); // f16c
    if (max_leaf >= 7) {
        cpuid(7, 0, &r);
        const b = r[1];
        const c = r[2];
        const d = r[3];
        if (has(b, 0)) set(&f, 42); // fsgsbase
        if (has(b, 2)) set(&f, 60); // sgx
        if (has(b, 3)) set(&f, 16); // bmi
        if (avx_save and has(b, 5)) set(&f, 10); // avx2
        if (has(b, 8)) set(&f, 17); // bmi2
        if (has(b, 11)) set(&f, 58); // rtm
        if (avx512_save and has(b, 16)) set(&f, 15); // avx512f
        if (avx512_save and has(b, 17)) set(&f, 22); // avx512dq
        if (has(b, 18)) set(&f, 57); // rdseed
        if (has(b, 19)) set(&f, 34); // adx
        if (avx512_save and has(b, 21)) set(&f, 25); // avx512ifma
        if (has(b, 23)) set(&f, 36); // clflushopt
        if (has(b, 24)) set(&f, 37); // clwb
        if (avx512_save and has(b, 28)) set(&f, 23); // avx512cd
        if (has(b, 29)) set(&f, 61); // sha
        if (avx512_save and has(b, 30)) set(&f, 21); // avx512bw
        if (avx512_save and has(b, 31)) set(&f, 20); // avx512vl
        if (avx512_save and has(c, 1)) set(&f, 24); // avx512vbmi
        if (has(c, 4)) set(&f, 52); // pku
        if (has(c, 5)) set(&f, 66); // waitpkg
        if (avx512_save and has(c, 6)) set(&f, 27); // avx512vbmi2
        if (has(c, 7)) set(&f, 62); // shstk
        if (has(c, 8)) set(&f, 28); // gfni
        if (avx_save and has(c, 9)) set(&f, 65); // vaes
        if (avx_save and has(c, 10)) set(&f, 29); // vpclmulqdq
        if (avx512_save and has(c, 11)) set(&f, 30); // avx512vnni
        if (avx512_save and has(c, 12)) set(&f, 31); // avx512bitalg
        if (avx512_save and has(c, 14)) set(&f, 26); // avx512vpopcntdq
        if (has(c, 22)) set(&f, 55); // rdpid
        if (has(c, 25)) set(&f, 35); // cldemote
        if (has(c, 27)) set(&f, 49); // movdiri
        if (has(c, 28)) set(&f, 48); // movdir64b
        if (has(c, 29)) set(&f, 40); // enqcmd
        if (avx512_save and has(d, 8)) set(&f, 33); // avx512vp2intersect
        if (has(d, 14)) set(&f, 59); // serialize
        if (has(d, 16)) set(&f, 64); // tsxldtrk
        if (has(d, 18)) set(&f, 51); // pconfig
        if (avx512_save and has(d, 23)) set(&f, 80); // avx512fp16
        cpuid(7, 1, &r);
        if (avx_save and has(r[0], 4)) set(&f, 79); // avxvnni
        if (avx512_save and has(r[0], 5)) set(&f, 32); // avx512bf16
    }
    if (max_leaf >= 0xd) {
        cpuid(0xd, 1, &r);
        if (has(r[0], 0)) set(&f, 70); // xsaveopt
        if (has(r[0], 1)) set(&f, 69); // xsavec
        if (has(r[0], 3)) set(&f, 71); // xsaves
    }
    cpuid(0x80000000, 0, &r);
    const max_ext = r[0];
    if (max_ext >= 0x80000001) {
        cpuid(0x80000001, 0, &r);
        const c = r[2];
        if (has(c, 0)) set(&f, 43); // sahf
        if (has(c, 5)) set(&f, 46); // lzcnt
        if (has(c, 6)) set(&f, 11); // sse4a
        if (has(c, 8)) set(&f, 53); // prfchw
        if (avx_save and has(c, 11)) set(&f, 13); // xop
        if (has(c, 15)) set(&f, 45); // lwp
        if (avx_save and has(c, 16)) set(&f, 12); // fma4
        if (has(c, 21)) set(&f, 63); // tbm
        if (has(c, 29)) set(&f, 50); // mwaitx
        if (has(r[3], 29)) set(&f, 44); // 64bit
    }
    if (max_ext >= 0x80000008) {
        cpuid(0x80000008, 0, &r);
        if (has(r[1], 0)) set(&f, 38); // clzero
        if (has(r[1], 9)) set(&f, 67); // wbnoinvd
    }
    // x86-64 的级别（同 compiler-rt：基线是 64 位都有的那几样）
    const v1 = bit(&f, 0) and bit(&f, 1) and bit(&f, 3) and bit(&f, 4);
    const v2 = v1 and bit(&f, 39) and bit(&f, 43) and bit(&f, 2) and bit(&f, 5) and bit(&f, 7) and bit(&f, 8) and bit(&f, 6);
    const v3 = v2 and bit(&f, 9) and bit(&f, 10) and bit(&f, 16) and bit(&f, 17) and bit(&f, 41) and bit(&f, 14) and bit(&f, 46) and bit(&f, 47) and bit(&f, 68);
    const v4 = v3 and bit(&f, 21) and bit(&f, 23) and bit(&f, 22) and bit(&f, 20);
    if (v1) set(&f, 81);
    if (v2) set(&f, 82);
    if (v3) set(&f, 83);
    if (v4) set(&f, 84);
    cpu_model.features = f[0];
    cpu_features2 = .{ f[1], f[2], f[3] };
}
