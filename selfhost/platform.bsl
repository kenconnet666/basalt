//*
目标平台：CPU 架构 × 操作系统（AGENTS.md：目标按三元组参数化、只认某个架构的东西分开）。
编译器自己跑在哪（宿主）还是看 `builtin.os`；产物给哪个平台（目标）都看这里的 `Target`：检查（`builtin.os`、`builtin.arch`、`#lanes`）、
生成（三元组、CPU、C 的调用约定、调试信息的格式）、驱动（运行时、链接、缓存的目录）都从 `build.Options.target` 拿。
现在做了的：x86_64 的 Windows、Linux（两个主平台），aarch64 的 Linux（GitHub CI 上交叉编译、qemu 跑）；macOS（Apple Silicon）在
GitHub CI 的 macOS 机器上探路（苹果的 SDK 不能随工具链分发，不交叉编译；链接时用 Xcode 命令行工具的 SDK）。别的在 `parse` 里报不认。
*//

import builtin;
import std.core.c;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{List};

pub const Arch = enum { x86_64, aarch64, riscv64, loongarch64, powerpc64le, s390x, mips64el, i686, armv7, spirv }; // riscv64 以后的：只做 Linux（plan.md“其他操作系统和 CPU 架构”一行；别的系统 parse 不认）；spirv：GPU 的逻辑寻址的 SPIR-V，系统只有 vulkan
pub const Os = enum { windows, linux, macos, android, vulkan }; // 次序同检查器里的 builtin.Os；android 是 Linux 内核 + Bionic；vulkan：没有系统的 GPU 目标（Vulkan 的计算，syntax.md 第 19.2 节）

// 数据在内存里的布局里随目标变的几样（sema 自己算 #size_of、编译期常量时用；生成时以 LLVM 的 DataLayout 为准，测试里两边对拍）。
// 默认的就是 64 位目标的（LP64：指针 8 字节，i64、f64 按 8 对齐，x87 的 f80 占 16 按 16）
pub const Layout = struct {
    ptr: u64 = 8, // 指针、usize 的字节数（用户 2026-12-14 定 usize / isize 跟着指针宽度）
    i64_align: u64 = 8, // 33～64 位的整数在结构体里的对齐（i386 的 SysV 是 4）
    f64_align: u64 = 8, // 同上，f64（i386 的 SysV 是 4）
    f80_size: u64 = 16, // x87 的 80 位浮点占的大小、对齐（i386 上是 12、4）
    f80_align: u64 = 16,
    i128_align: u64 = 16, // 65 位以上的整数（s390x 是 8）
    v128_align: u64 = 16, // 16 字节的向量（s390x 是 8）
};

// Linux 上的 C 库：glibc，或者 musl（Alpine 这些；自己定的：静态链接，同 Rust、Zig 的 musl 目标，程序拷到哪台 Linux 都能跑）
pub const Libc = enum { gnu, musl };

pub const Target = struct {
    arch: Arch,
    os: Os,
    libc: Libc = .gnu, // 只对 Linux 有意义

    // clang / LLVM 的三元组（Windows 只用 llvm-mingw：*-w64-windows-gnu）
    pub fn triple(self: Target) [*:0]const u8 {
        if (self.libc == .musl) return switch (self.arch) {
            .x86_64 => "x86_64-linux-musl",
            .aarch64 => "aarch64-linux-musl",
            .riscv64 => "riscv64-linux-musl",
            .loongarch64 => "loongarch64-linux-musl",
            .powerpc64le => "powerpc64le-linux-musl",
            .s390x => "s390x-linux-musl",
            .mips64el => "mips64el-linux-musl",
            .i686 => "i686-linux-musl",
            .armv7 => "armv7-linux-musleabihf",
            .spirv => "spirv-unknown-vulkan1.3-compute", // 没有 musl 的说法：parse 不认，走不到这里
        };
        return switch (self.arch) {
            .x86_64 => switch (self.os) {
                .windows => "x86_64-w64-windows-gnu",
                .linux => "x86_64-linux-gnu",
                .macos => "x86_64-apple-macosx13.0", // 最低 macOS 13
                .android => "x86_64-linux-android28", // 最低 API 28（Android 9：posix_spawn、getrandom 从这一版起有）
                .vulkan => "x86_64-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .aarch64 => switch (self.os) {
                .windows => "aarch64-w64-windows-gnu",
                .linux => "aarch64-linux-gnu",
                .macos => "arm64-apple-macosx13.0",
                .android => "aarch64-linux-android28",
                .vulkan => "aarch64-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .riscv64 => switch (self.os) {
                .linux => "riscv64-linux-gnu",
                .android => "riscv64-linux-android35", // 安卓的 riscv64 从 API 35 起（parse 还不认它）
                .windows, .macos, .vulkan => "riscv64-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .loongarch64 => switch (self.os) {
                .linux => "loongarch64-linux-gnu",
                .android, .windows, .macos, .vulkan => "loongarch64-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .powerpc64le => switch (self.os) {
                .linux => "powerpc64le-linux-gnu",
                .android, .windows, .macos, .vulkan => "powerpc64le-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .s390x => switch (self.os) {
                .linux => "s390x-linux-gnu",
                .android, .windows, .macos, .vulkan => "s390x-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .mips64el => switch (self.os) {
                .linux => "mips64el-linux-gnuabi64", // Debian 的写法：N64 的 ABI
                .android, .windows, .macos, .vulkan => "mips64el-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .i686 => switch (self.os) {
                .linux => "i686-linux-gnu",
                .windows => "i686-w64-windows-gnu",
                .android, .macos, .vulkan => "i686-unknown-elf", // 没有这样的系统：parse 不认，走不到这里
            },
            .armv7 => switch (self.os) {
                .linux => "armv7-linux-gnueabihf", // 硬浮点（Debian 的 armhf）
                .android => "armv7-linux-androideabi28", // parse 还不认它
                .windows, .macos, .vulkan => "armv7-unknown-eabihf", // 没有这样的系统：parse 不认，走不到这里
            },
            .spirv => "spirv-unknown-vulkan1.3-compute", // Vulkan 1.3 的计算（Radeon、Mesa 的 lavapipe 都有）
        };
    }

    // 指令集的基线（函数的 target-cpu、clang 的 -march）：x86-64 是 Broadwell 的 AVX2（AGENTS.md）；
    // aarch64 先用 armv8-a（LLVM 的 generic：NEON 都有），以后按要支持的机器提（自己定的）
    pub fn cpu(self: Target) [*:0]const u8 {
        return switch (self.arch) {
            .x86_64 => if (self.os == .android) "x86-64-v2" else "x86-64-v3", // 安卓 x86_64 的 ABI 只保证到 SSE4.2、POPCNT（模拟器常没有 AVX2）
            .aarch64 => if (self.os == .macos) "apple-m1" else "generic", // Apple Silicon 最老的是 M1
            .riscv64 => "generic-rv64", // 本身不带扩展：RV64GC 的扩展在 features 里
            .loongarch64 => "loongarch64", // LA64 的基线（64 位、非对齐访存、双精度浮点）；LSX / LASX 向量扩展不算进去
            .powerpc64le => "pwr8", // ppc64le 的发行版的基线是 POWER8（VSX、ELFv2）
            .s390x => "z13", // 有向量扩展的第一代（自己定的：同 x86 的 AVX2、ppc 的 POWER8 按带 SIMD 的档；Ubuntu、RHEL、SLES 的基线已经更新）
            .mips64el => "mips64r2", // Debian 的 mips64el 的基线（MSA 向量扩展不算进去）
            .i686 => "pentium4", // 带 SSE2 的 i686（自己定的：同 Rust 的 i686 目标；浮点走 SSE2，不走 x87）
            .armv7 => "generic", // 特性在 features 里（同 Rust 的 armv7-unknown-linux-gnueabihf）
            .spirv => "", // SPIR-V 没有 CPU 的说法
        };
    }

    pub fn march(self: Target) []const u8 {
        return switch (self.arch) {
            .x86_64 => if (self.os == .android) "-march=x86-64-v2" else "-march=x86-64-v3",
            .aarch64 => if (self.os == .macos) "-mcpu=apple-m1" else "-march=armv8-a",
            .riscv64 => "-march=rv64gc", // clang 按它定 lp64d 的 ABI（Linux 的发行版都是这一档）
            .loongarch64 => "-march=loongarch64", // 写明：新的 clang 默认带 LSX
            .powerpc64le => "-mcpu=power8",
            .s390x => "-march=z13",
            .mips64el => "-march=mips64r2",
            .i686 => "-march=pentium4",
            .armv7 => "-mfpu=vfpv3-d16", // 三元组定了 ARMv7-A；clang 的 armv7-a 默认带 NEON（向量的传法跟着变），按 Debian armhf 的基线关掉
            .spirv => "", // GPU 的模块里没有 C
        };
    }

    // 建目标机器时另给的特性（函数上的 target-features 没写时用它）：riscv64 的 generic-rv64 本身不带扩展，
    // 照 Linux 的发行版要 RV64GC；带着 D 扩展 LLVM 默认的 ABI 就是 lp64d（和 clang -march=rv64gc 编的 C 对得上，lld 不链浮点 ABI 不一样的目标文件）
    pub fn features(self: Target) [*:0]const u8 {
        return switch (self.arch) {
            .x86_64, .aarch64 => "",
            .riscv64 => "+64bit,+m,+a,+f,+d,+c,+zicsr,+zifencei",
            .loongarch64 => "+64bit,+f,+d,+ual",
            .powerpc64le => "", // pwr8 本身带全（ELFv2 是 ppc64le 默认的 ABI）
            .s390x => "", // z13 本身带全
            .mips64el => "", // mips64r2 本身带全（N64 是三元组定的）
            .i686 => "", // pentium4 本身带全
            .armv7 => "+v7,+vfp3,-d32,+thumb2,-neon", // Debian armhf 的基线：ARMv7-A、VFPv3-D16、Thumb-2，没有 NEON（同 Rust）
            .spirv => "",
        };
    }

    // 调用约定的名字（LLVM 的 target-abi）：riscv64、loongarch64 要写
    pub fn abi(self: Target) [*:0]const u8 {
        return switch (self.arch) {
            .x86_64, .aarch64, .powerpc64le, .s390x, .mips64el, .i686, .armv7, .spirv => "", // armv7 的 AAPCS-VFP 由三元组定
            .riscv64, .loongarch64 => "lp64d",
        };
    }

    // 16 字节的原子要 libatomic（__atomic_*_16）：基础指令集没有 128 位的比较交换（riscv64 要 Zacas、loongarch64 的 sc.q 是选配、MIPS64 没有），
    // 同 gcc 在这两个架构上自己带的 --as-needed -latomic
    pub fn needs_libatomic(self: Target) bool {
        return self.os == .linux and (self.arch == .riscv64 or self.arch == .loongarch64 or self.arch == .mips64el or self.arch == .i686 or self.arch == .armv7);
    }

    // 经函数指针的调用能不能保证变成跳转（musttail）：ppc64le 的 ELFv2 在 POWER8（没有 PC 相对寻址）上调完要恢复调用方的 TOC（r2），
    // 被调的可能在别的 TOC 里，LLVM 做不了（同 clang 的 CoroSplit 在那里不加 musttail）；直接调同一个模块里的函数可以
    pub fn indirect_musttail(self: Target) bool {
        return self.arch != .powerpc64le and self.musttail();
    }

    // 能不能保证尾调用（musttail）：LLVM 的 MIPS 后端默认不做尾调用（-mips-tail-calls 默认关，musttail 在生成时整个崩掉）
    pub fn musttail(self: Target) bool {
        return self.arch != .mips64el and self.arch != .spirv; // SPIR-V 没有尾调用（GPU 上函数都内联）
    }

    // 没有系统的 GPU 目标（syntax.md 第 19.2 节）：没有运行时、没有 main，出 .spv；函数都内联、哪个档都先跑 O2 的 IR 优化
    pub fn is_gpu(self: Target) bool {
        return self.os == .vulkan;
    }

    // 大端的目标（builtin.endian；#bitmask 的分量照小端的位次排）
    pub fn big_endian(self: Target) bool {
        return self.arch == .s390x;
    }

    // 架构的名字（builtin.arch、用例的 #only、报错里用）
    pub fn arch_name(self: Target) []const u8 {
        return switch (self.arch) {
            .x86_64 => "x86_64",
            .aarch64 => "aarch64",
            .riscv64 => "riscv64",
            .loongarch64 => "loongarch64",
            .powerpc64le => "powerpc64le",
            .s390x => "s390x",
            .mips64el => "mips64el",
            .i686 => "i686",
            .armv7 => "armv7",
            .spirv => "spirv",
        };
    }

    pub fn is_windows(self: Target) bool {
        return self.os == .windows;
    }

    // C 库有四精度（f128）的数学函数：x86_64 的 glibc 有 sqrtf128 这些；aarch64 的 Linux、安卓（bionic）上 long double 就是四精度，
    // LLVM 调 sqrtl。Windows 的 UCRT / mingw、macOS 的 libSystem 都没有（检查器对 f128 的 #sqrt 这类报错，自己定的：不模拟）
    pub fn has_quad_math(self: Target) bool {
        // musl 没有 sqrtf128 这些：只有 long double 就是四精度的架构上有（sqrtl）；x86_64 的是 x87 的 80 位、powerpc64le 的是 double
        if (self.libc == .musl) return self.arch != .x86_64 and self.arch != .powerpc64le and self.arch != .i686 and self.arch != .armv7;
        if (self.arch == .armv7) return false; // ARM 的 long double 就是 double，glibc 也没有 _Float128 的函数
        return self.os == .linux or self.os == .android;
    }

    // 没有四精度数学函数的 C 库（报错里用；has_quad_math 是 false 时）
    pub fn no_quad_math(self: Target) []const u8 {
        if (self.libc == .musl) return "musl";
        return switch (self.os) {
            .windows => "Windows' C runtime",
            .macos => "macOS's libSystem",
            .linux, .android => "this target's C library (its long double is double)",
            .vulkan => "a GPU",
        };
    }

    // C 运行时没有 f128 的软件运算（__addtf3 这些）：aarch64 的 macOS、Windows 上 long double 只是 double，系统的 compiler-rt 不带。
    // 这些目标上源码里有 f128 时装模块会读 std.core.math.soft_f128_abi（selfhost/load.bsl）
    pub fn soft_f128(self: Target) bool {
        // i686：i386 的 libgcc 有 f128 的四则运算，但没有和 128 位整数之间的转换（__floattitf 这些：i386 上 C 没有 __int128）
        // armv7：ARM 上 C 没有四精度，libgcc 里也没有 __addtf3 这些
        return (self.arch == .aarch64 and (self.os == .macos or self.os == .windows)) or self.arch == .i686 or self.arch == .armv7;
    }

    // 给人看的系统名（报错里用）
    pub fn os_label(self: Target) []const u8 {
        return switch (self.os) {
            .windows => "Windows",
            .linux => "Linux",
            .macos => "macOS",
            .android => "Android",
            .vulkan => "Vulkan",
        };
    }

    pub fn exe_suffix(self: Target) []const u8 {
        return if (self.os == .windows) ".exe" else if (self.os == .vulkan) ".spv" else "";
    }

    pub fn dll_suffix(self: Target) []const u8 {
        return switch (self.os) {
            .windows => ".dll",
            .linux, .android => ".so",
            .macos => ".dylib",
            .vulkan => ".spv", // GPU 的模块只出 .spv
        };
    }

    // 编译器的 C 接口库（native/ 的薄层）：Windows 上 LLVM 在 libLLVM 的 DLL 里、薄层另是 basalt.dll；
    // Linux、macOS 上 LLVM 静态链在薄层里，一个库
    pub fn basalt_lib(self: Target) []const u8 {
        return switch (self.os) {
            .windows => "basalt.dll",
            .linux, .android, .vulkan => "libbasalt.so", // 编译器不跑在 GPU 上：走不到 vulkan
            .macos => "libbasalt.dylib",
        };
    }

    // 目标文件带的调试信息 / 位置无关的开关（clang 编运行时这些 C 时用）：Windows 出 CodeView、Linux 出 PIC
    pub fn c_flag(self: Target) []const u8 {
        return if (self.os == .windows) "-gcodeview" else "-fPIC";
    }

    // 短名字：缓存、产物的目录用（x86_64-windows、aarch64-linux）
    pub fn name(self: Target) []const u8 {
        if (self.libc == .musl) return span_z(self.triple()); // x86_64-linux-musl
        return switch (self.arch) {
            .x86_64 => switch (self.os) {
                .windows => "x86_64-windows",
                .linux => "x86_64-linux",
                .macos => "x86_64-macos",
                .android => "x86_64-android",
                .vulkan => "x86_64-unknown", // 没有这样的系统：parse 不认，走不到这里
            },
            .aarch64 => switch (self.os) {
                .windows => "aarch64-windows",
                .linux => "aarch64-linux",
                .macos => "aarch64-macos",
                .android => "aarch64-android",
                .vulkan => "aarch64-unknown", // 没有这样的系统：parse 不认，走不到这里
            },
            .riscv64 => switch (self.os) {
                .linux => "riscv64-linux",
                .android => "riscv64-android",
                .windows, .macos, .vulkan => "riscv64-unknown",
            },
            .loongarch64 => switch (self.os) {
                .linux => "loongarch64-linux",
                .android, .windows, .macos, .vulkan => "loongarch64-unknown",
            },
            .powerpc64le => switch (self.os) {
                .linux => "powerpc64le-linux",
                .android, .windows, .macos, .vulkan => "powerpc64le-unknown",
            },
            .s390x => switch (self.os) {
                .linux => "s390x-linux",
                .android, .windows, .macos, .vulkan => "s390x-unknown",
            },
            .mips64el => switch (self.os) {
                .linux => "mips64el-linux",
                .android, .windows, .macos, .vulkan => "mips64el-unknown",
            },
            .i686 => switch (self.os) {
                .linux => "i686-linux",
                .windows => "i686-windows",
                .android, .macos, .vulkan => "i686-unknown",
            },
            .armv7 => switch (self.os) {
                .linux => "armv7-linux",
                .android => "armv7-android",
                .windows, .macos, .vulkan => "armv7-unknown",
            },
            .spirv => "spirv-vulkan",
        };
    }

    pub fn eql(self: Target, o: Target) bool {
        return self.arch == o.arch and self.os == o.os and self.libc == o.libc;
    }

    pub fn is_musl(self: Target) bool {
        return self.libc == .musl;
    }

    // 数据的布局（Layout）：i686 的 Linux 照 i386 的 SysV（i64、f64 在结构体里按 4 对齐，long double 占 12），Windows 照 MSVC（按 8）
    pub fn layout(self: Target) Layout {
        if (self.arch == .i686) {
            if (self.os == .windows) return .{ .ptr = 4, .i64_align = 8, .f64_align = 8, .f80_size = 12, .f80_align = 4 };
            return .{ .ptr = 4, .i64_align = 4, .f64_align = 4, .f80_size = 12, .f80_align = 4 };
        }
        if (self.arch == .s390x) return .{ .i128_align = 8, .v128_align = 8 }; // DataLayout 的 v128:64，i128 没写、按 i64
        if (self.arch == .armv7) return .{ .ptr = 4, .i128_align = 8, .v128_align = 8 }; // AAPCS：i64、f64 按 8；DataLayout 的 v128:64:128，i128 没写、按 i64
        return .{};
    }

    // x86 的指令集（x86_64 和 i686）：只认 x86 的内建（AES-NI、MXCSR、__cpu_model、f80）两个都有
    pub fn is_x86(self: Target) bool {
        return self.arch == .x86_64 or self.arch == .i686;
    }
};

// ---------------------------------------------------------------- CPU 档（--cpu=，用户 2026-12-13 定照推荐做）

// 一个 CPU 档：LLVM 的 target-cpu、clang 编 C 的开关、这一档一定有的特性（#cpu_supports 的名字：检查时就折成 true）、向量寄存器的位数
pub const Cpu = struct {
    name: [:0]const u8,
    flag: []const u8,
    features: []const []const u8,
    vector_bits: u32,
};

// x86-64 的几档照 psABI（x86-64 / v2 / v3 / v4 一定有的特性，名字同 compiler-rt 的 __cpu_model）
const x86_v1 = [_][]const u8{ "64bit", "cmov", "mmx", "sse", "sse2", "x86-64" };
const x86_v2 = x86_v1 ++ [_][]const u8{ "cx16", "sahf", "popcnt", "sse3", "ssse3", "sse4.1", "sse4.2", "x86-64-v2" };
const x86_v3 = x86_v2 ++ [_][]const u8{ "avx", "avx2", "bmi", "bmi2", "f16c", "fma", "lzcnt", "movbe", "xsave", "x86-64-v3" };
const x86_v4 = x86_v3 ++ [_][]const u8{ "avx512f", "avx512bw", "avx512cd", "avx512dq", "avx512vl", "x86-64-v4" };
// aarch64：armv8-a 一定有浮点和 NEON；几个常见的 CPU 照它们实现的（名字同 #cpu_supports 在 aarch64 上认的，LLVM 函数多版本的叫法）
const arm_v8 = [_][]const u8{ "fp", "neon" };
const arm_n1 = arm_v8 ++ [_][]const u8{ "aes", "pmull", "sha1", "sha2", "crc", "lse", "fp16", "rdm", "rcpc", "dotprod" }; // Neoverse N1（armv8.2，Graviton 2 这一代）
const arm_m1 = arm_n1 ++ [_][]const u8{ "sha3", "jscvt", "fcma" }; // Apple M1
const arm_n2 = arm_n1 ++ [_][]const u8{ "sha3", "sve", "sve2", "bf16", "i8mm" }; // Neoverse N2（armv9）
// riscv64：RV64GC（Linux 的发行版的基线；向量扩展 V 不算进去）
const rv64gc = [_][]const u8{ "64bit", "m", "a", "f", "d", "c", "zicsr", "zifencei" };
// loongarch64：LA64 的基线（向量扩展 LSX / LASX 不算进去）
const la64 = [_][]const u8{ "64bit", "f", "d", "ual" };
// powerpc64le：POWER8（ppc64le 的发行版的基线）
const pwr8 = [_][]const u8{ "64bit", "altivec", "vsx", "power8-vector", "power8-altivec", "crypto", "direct-move", "htm", "quadword-atomics" };
// i686：pentium4（SSE2）
const pentium4 = [_][]const u8{ "cmov", "cx8", "fxsr", "mmx", "sse", "sse2", "x87" };
// spirv：没有 CPU 档
const spirv_none = [_][]const u8{};
// armv7：Debian armhf 的基线（没有 NEON）
const armv7a = [_][]const u8{ "v7", "vfp3", "thumb2" };
// mips64el：MIPS64 第二版（Debian 的基线）
const mips64r2 = [_][]const u8{"mips64r2"};
// s390x：z13（z196、zEC12 的那些加上向量扩展）
const z13 = [_][]const u8{ "distinct-ops", "fp-extension", "high-word", "interlocked-access1", "load-store-on-cond", "population-count", "load-and-trap", "miscellaneous-extensions", "transactional-execution", "load-store-on-cond-2", "load-and-zero-rightmost-byte", "vector" };

// 目标的默认档（不写 --cpu 时）
pub fn default_cpu(t: Target) Cpu {
    return cpu_of(t, "").?;
}

// --cpu= 的名字：几个有名字的档（特性检查时就知道），别的 LLVM 认的 CPU 名字（znver4、cortex-a76……：只算这个架构一定有的那些）；
// native 在驱动里问 LLVM（host_cpu）。不认的名字到 LLVM 建目标机器时报
pub fn cpu_of(t: Target, name0: []const u8) ?Cpu {
    const name = if (name0.len == 0) span_z(t.cpu()) else name0;
    switch (t.arch) {
        .x86_64 => {
            if (name == "x86-64") return .{ .name = "x86-64", .flag = "-march=x86-64", .features = &x86_v1, .vector_bits = 128 };
            if (name == "x86-64-v2") return .{ .name = "x86-64-v2", .flag = "-march=x86-64-v2", .features = &x86_v2, .vector_bits = 128 };
            if (name == "x86-64-v3") return .{ .name = "x86-64-v3", .flag = "-march=x86-64-v3", .features = &x86_v3, .vector_bits = 256 };
            if (name == "x86-64-v4") return .{ .name = "x86-64-v4", .flag = "-march=x86-64-v4", .features = &x86_v4, .vector_bits = 512 };
            return .{ .name = dupe_z(name), .flag = flag_of("-march=", name), .features = &x86_v1, .vector_bits = 128 };
        },
        .aarch64 => {
            if (name == "generic" or name == "armv8-a") return .{ .name = "generic", .flag = "-march=armv8-a", .features = &arm_v8, .vector_bits = 128 };
            if (name == "neoverse-n1") return .{ .name = "neoverse-n1", .flag = "-mcpu=neoverse-n1", .features = &arm_n1, .vector_bits = 128 };
            if (name == "apple-m1") return .{ .name = "apple-m1", .flag = "-mcpu=apple-m1", .features = &arm_m1, .vector_bits = 128 };
            if (name == "neoverse-n2") return .{ .name = "neoverse-n2", .flag = "-mcpu=neoverse-n2", .features = &arm_n2, .vector_bits = 128 };
            return .{ .name = dupe_z(name), .flag = flag_of("-mcpu=", name), .features = &arm_v8, .vector_bits = 128 };
        },
        .riscv64 => {
            if (name == "generic-rv64" or name == "rv64gc") return .{ .name = "generic-rv64", .flag = "-march=rv64gc", .features = &rv64gc, .vector_bits = 128 };
            return .{ .name = dupe_z(name), .flag = flag_of("-mcpu=", name), .features = &rv64gc, .vector_bits = 128 };
        },
        .loongarch64 => {
            if (name == "loongarch64") return .{ .name = "loongarch64", .flag = "-march=loongarch64", .features = &la64, .vector_bits = 128 };
            return .{ .name = dupe_z(name), .flag = flag_of("-march=", name), .features = &la64, .vector_bits = 128 };
        },
        .powerpc64le => {
            if (name == "pwr8" or name == "power8") return .{ .name = "pwr8", .flag = "-mcpu=power8", .features = &pwr8, .vector_bits = 128 };
            return .{ .name = dupe_z(name), .flag = flag_of("-mcpu=", name), .features = &pwr8, .vector_bits = 128 };
        },
        .s390x => {
            if (name == "z13" or name == "arch11") return .{ .name = "z13", .flag = "-march=z13", .features = &z13, .vector_bits = 128 };
            return .{ .name = dupe_z(name), .flag = flag_of("-march=", name), .features = &z13, .vector_bits = 128 };
        },
        .mips64el => {
            if (name == "mips64r2") return .{ .name = "mips64r2", .flag = "-march=mips64r2", .features = &mips64r2, .vector_bits = 64 };
            return .{ .name = dupe_z(name), .flag = flag_of("-march=", name), .features = &mips64r2, .vector_bits = 64 };
        },
        .i686 => {
            if (name == "pentium4") return .{ .name = "pentium4", .flag = "-march=pentium4", .features = &pentium4, .vector_bits = 128 };
            return .{ .name = dupe_z(name), .flag = flag_of("-march=", name), .features = &pentium4, .vector_bits = 128 };
        },
        .spirv => return .{ .name = "", .flag = "", .features = &spirv_none, .vector_bits = 128 }, // GPU：向量到 4 个 32 位
        .armv7 => { // 没有 NEON：向量拆成 VFP 的标量算（#lanes 按 64 位的 D 寄存器）
            if (name == "generic" or name == "armv7-a") return .{ .name = "generic", .flag = "-mfpu=vfpv3-d16", .features = &armv7a, .vector_bits = 64 };
            return .{ .name = dupe_z(name), .flag = flag_of("-mcpu=", name), .features = &armv7a, .vector_bits = 64 };
        },
    }
}

// 这台机器的 CPU（--cpu=native）：LLVM 给的名字和特性串（+avx2,+bmi2,-avx512f,…）；特性的名字照 #cpu_supports 的叫法
pub fn host_cpu(t: Target, llvm_name: []const u8, llvm_features: []const u8) Cpu {
    var feats: List([]const u8) = .{};
    const base = cpu_of(t, llvm_name).?;
    feats.append_slice(mem.gpa(), base.features).!;
    var it = llvm_features.split(",");
    while (it.next()) |f| {
        if (f.len < 2 or f[0] != '+') continue;
        const n = renamed(f[1..]);
        if (!feats.items.contains(n)) feats.push(mem.gpa(), mem.dupe(mem.gpa(), u8, n).!).!;
    }
    const wide: u32 = if (t.arch == .x86_64 and feats.items.contains("avx512f")) 512 else if (t.arch == .x86_64 and feats.items.contains("avx2")) 256 else 128;
    return .{ .name = base.name, .flag = if (t.arch == .x86_64) "-march=native" else "-mcpu=native", .features = feats.to_owned_slice(mem.gpa()).!, .vector_bits = wide };
}

// LLVM 的特性名和 #cpu_supports 的叫法不同的几个
fn renamed(f: []const u8) []const u8 {
    if (f == "fullfp16") return "fp16";
    if (f == "jsconv") return "jscvt";
    if (f == "complxnum") return "fcma";
    return f;
}

fn flag_of(prefix: []const u8, name: []const u8) []const u8 {
    return fmt.alloc_print(mem.gpa(), $"{prefix}{name}").!;
}

fn dupe_z(s: []const u8) [:0]const u8 {
    return c.dupe_z(mem.gpa(), s).!;
}

fn span_z(p: [*:0]const u8) []const u8 {
    return c.span(p);
}

// 编译器自己跑的平台：不写 --target 时的目标
// 系统按名字比：种子的 builtin.Os 还没有 macos（同 std/core/posix.bsl 的临时写法）
pub const host = Target{ .arch = if (builtin.arch == "aarch64") .aarch64 else if (builtin.arch == "riscv64") .riscv64 else if (builtin.arch == "loongarch64") .loongarch64 else if (builtin.arch == "powerpc64le") .powerpc64le else if (builtin.arch == "s390x") .s390x else if (builtin.arch == "mips64el") .mips64el else if (builtin.arch == "i686") .i686 else if (builtin.arch == "armv7") .armv7 else .x86_64, .os = if (builtin.os == .windows) .windows else if (#tag_name(builtin.os) == "macos") .macos else .linux };

// --target= 的写法：三元组（x86_64-w64-windows-gnu、aarch64-linux-gnu……）或者短名字（aarch64-linux）；
// 第一段是架构（arm64 / amd64 也认），后面哪段是 windows / linux / macos（darwin、macosx13.0、apple 也认）就是那个系统。不认的返回 null
// --target= 认的短名字（报错、用法说明里列；也认完整的三元组，见 parse）。别的 Linux 架构加 -musl 同样认
pub const known = "x86_64-linux, aarch64-linux, riscv64-linux, loongarch64-linux, powerpc64le-linux, s390x-linux, mips64el-linux, i686-linux, armv7-linux, spirv-vulkan, x86_64-linux-musl, x86_64-windows, aarch64-windows, aarch64-macos, x86_64-android, aarch64-android";

pub fn parse(s: []const u8) ?Target {
    if (s.index_of("android") != null) { // aarch64-linux-android24 / aarch64-android：linux 那段不算
        const a = s[0 .. s.index_of("-") orelse s.len];
        if (a == "x86_64" or a == "amd64") return .{ .arch = .x86_64, .os = .android };
        if (a == "aarch64" or a == "arm64") return .{ .arch = .aarch64, .os = .android };
        return null;
    }
    if (s == "spirv-vulkan" or s.starts_with("spirv-unknown-vulkan")) return .{ .arch = .spirv, .os = .vulkan }; // GPU 的计算核（syntax.md 第 19.2 节）
    var parts = s.split("-");
    const first = parts.next() orelse return null;
    const arch: Arch = if (first == "x86_64" or first == "amd64") .x86_64 else if (first == "aarch64" or first == "arm64") .aarch64 else if (first == "riscv64") .riscv64 else if (first == "loongarch64") .loongarch64 else if (first == "powerpc64le" or first == "ppc64le" or first == "ppc64el") .powerpc64le else if (first == "s390x") .s390x else if (first == "mips64el" or first == "mips64le") .mips64el else if (first == "i686" or first == "i586" or first == "i386" or first == "x86") .i686 else if (first == "armv7" or first == "armv7l" or first == "armv7a" or first == "armhf" or first == "arm") .armv7 else return null;
    while (parts.next()) |p| {
        if (arch != .x86_64 and arch != .aarch64 and p != "linux") continue; // riscv64、loongarch64、powerpc64le、s390x、mips64el、i686、armv7 只做 Linux（i686 的 Windows 还没做完）
        if (p == "windows") return .{ .arch, .os = .windows };
        if (p == "linux") return .{ .arch, .os = .linux, .libc = if (s.ends_with("-musl")) .musl else .gnu }; // x86_64-linux-musl、x86_64-alpine-linux-musl
        if (p == "macos" or p == "darwin" or p == "apple" or p.starts_with("macosx")) return .{ .arch, .os = .macos };
    }
    return null;
}

test "平台：--target 的写法" {
    try #expect(parse("x86_64-w64-windows-gnu").?.eql(.{ .arch = .x86_64, .os = .windows }));
    try #expect(parse("aarch64-linux-gnu").?.eql(.{ .arch = .aarch64, .os = .linux }));
    try #expect(parse("arm64-linux").?.eql(.{ .arch = .aarch64, .os = .linux }));
    try #expect(parse("x86_64-linux").?.name() == "x86_64-linux");
    try #expect(parse("x86_64-linux-musl").?.name() == "x86_64-linux-musl" and parse("aarch64-alpine-linux-musl").?.is_musl() and !parse("x86_64-linux-gnu").?.is_musl());
    try #expect(!parse("x86_64-linux-musl").?.eql(.{ .arch = .x86_64, .os = .linux }));
    var names = known.split(", "); // 列出来的都认得、名字照原样回来
    while (names.next()) |n| try #expect(parse(n).?.name() == n);
    try #expect(parse("riscv64-linux-gnu").?.eql(.{ .arch = .riscv64, .os = .linux }));
    try #expect(parse("riscv64-windows") == null); // riscv64 只做 Linux
    try #expect(parse("loongarch64-linux-gnu").?.name() == "loongarch64-linux");
    try #expect(parse("ppc64el-linux").?.name() == "powerpc64le-linux" and parse("powerpc64le-linux-gnu").?.arch == .powerpc64le);
    try #expect(parse("s390x-linux-gnu").?.name() == "s390x-linux" and parse("s390x-linux").?.big_endian() and parse("s390x-windows") == null);
    try #expect(parse("mips64el-linux-gnuabi64").?.name() == "mips64el-linux" and !parse("mips64el-linux").?.musttail());
    try #expect(parse("x86_64-apple-darwin").?.eql(.{ .arch = .x86_64, .os = .macos }));
    try #expect(parse("arm64-apple-macosx13.0").?.name() == "aarch64-macos");
    try #expect(parse("x86_64-freebsd") == null);
    try #expect(parse("spirv-vulkan").?.is_gpu() and parse("spirv-unknown-vulkan1.3-compute").?.name() == "spirv-vulkan");
    try #expect(parse("aarch64-linux-android28").?.eql(.{ .arch = .aarch64, .os = .android }));
    try #expect(parse("x86_64-android").?.name() == "x86_64-android");
    try #expect(parse(host.name()).?.eql(host));
}

test "平台：--cpu 的档" {
    const x = Target{ .arch = .x86_64, .os = .linux };
    try #expect(default_cpu(x).name == "x86-64-v3" and default_cpu(x).vector_bits == 256);
    try #expect(cpu_of(x, "x86-64-v4").?.features.contains("avx512f"));
    try #expect(!cpu_of(x, "x86-64-v2").?.features.contains("avx2"));
    try #expect(cpu_of(x, "znver4").?.flag == "-march=znver4");
    const a = Target{ .arch = .aarch64, .os = .linux };
    try #expect(cpu_of(a, "apple-m1").?.features.contains("dotprod"));
    const h = host_cpu(x, "znver3", "+avx2,+bmi2,-avx512f,+fma");
    try #expect(h.features.contains("avx2") and !h.features.contains("avx512f") and h.vector_bits == 256);
}
