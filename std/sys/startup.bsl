// 宿主入口和 LLJIT 各自运行这份模块，保存当前映像的参数和哈希种子。
// 这里在分配器和错误报告准备好之前执行，只依赖 builtin 和平台 ABI。
import builtin;
import .pages;
import .debugging;

export fn bs_debugger_present() bool {
    return debugging.attached();
}

const fixed_seed: u64 = 0x2d358dccaa6c78a5;
const step: u64 = 0x9e3779b97f4a7c15;
const hosted = builtin.os == .windows or builtin.os == .linux or builtin.os == .macos or builtin.os == .android;
const Argv = [*][*:0]const u8;

var count: i32 = 0;
var arguments: ?Argv = null;
@export("bs_hash_seed")
var hash_seed: u64 = fixed_seed;

export fn bs_rt_init(argc: i32, argv: ?Argv) void {
    count = if (argv == null) 0 else #max(0, argc);
    arguments = argv;
    if (hosted) {
        hash_seed = process_seed();
        if (builtin.os == .windows) prepare_stdio();
        bs_crash_install(); // std.diag.runtime.crash
        if (builtin.hot) bs_hot_start(); // basalt run --hot 编的：起等补丁的线程（std.diag.hot）
    }
}

// 编成库的（basalt build --shared / --static）：装进来的时候跑，在别人的进程里——只备好自己要的，不装崩溃处理、不动控制台
export fn bs_rt_library() void {
    if (hosted) hash_seed = process_seed();
}

export fn bs_rt_args(argc: *i32) ?Argv {
    argc.* = count;
    return arguments;
}

// 测试运行器和模糊测试初始化时固定种子，保证同一输入的哈希顺序可以复现。
export fn bs_test_init() void {
    hash_seed = fixed_seed;
}

extern fn bs_crash_install() void;
extern fn bs_hot_start() void;
extern fn SetConsoleOutputCP(codepage: u32) i32;

// UCRT 文本模式会把输入中的 Ctrl-Z 当 EOF、折叠 CRLF，也会在输出的 LF 前插入 CR。
// 没有控制台或只重定向部分标准流时，_fileno 可能返回负值。
// 标准流直接读写句柄（std.diag.runtime.streams、io 的 bs_read_stdin），是字节；控制台按 UTF-8
fn prepare_stdio() void {
    _ = SetConsoleOutputCP(65001); // CP_UTF8
}

// 线程的栈溢出处理。Darwin 和 MIPS 把栈大小放在标志之前，其余 Linux 目标次序相反。
const size_first = builtin.os == .macos or builtin.arch == "mips64el";
const StackSizeFirst = struct { sp: ?[*]u8 = null, size: usize = 0, flags: i32 = 0 };
const StackFlagsFirst = struct { sp: ?[*]u8 = null, flags: i32 = 0, size: usize = 0 };
const SignalStack = if (size_first) StackSizeFirst else StackFlagsFirst;
const disabled: i32 = if (builtin.os == .macos) 4 else 2;
const alternate = hosted and builtin.os != .windows and builtin.sanitize == .none;
// 发布种子不能在 #compile_error 的条件里折叠局部常量。
const stack_word = #size_of(usize);
const size_offset = if (size_first) stack_word else 2 * stack_word;
const flags_offset = if (size_first) 2 * stack_word else stack_word;
const stack_bytes: usize = 256 * 1024; // 崩溃时还要读 DWARF，LoongArch 上 64 KiB 不够。
threadlocal var owned_stack: SignalStack = .{};
threadlocal var previous_stack: SignalStack = .{ .flags = disabled };

export fn bs_thread_init() void {
    pages.stack_thread_init();
    if (builtin.os == .windows) {
        // 崩溃过滤器还要在原线程上创建报告线程。
        var guarantee: u32 = 64 * 1024;
        _ = SetThreadStackGuarantee(&guarantee);
    } else if (alternate) {
        if (#size_of(SignalStack) != 3 * stack_word
                or #offset_of(SignalStack, "size") != size_offset
                or #offset_of(SignalStack, "flags") != flags_offset) {
            #compile_error("unexpected sigaltstack layout");
        }
        if (owned_stack.sp != null) return;
        var current: SignalStack = .{};
        if (sigaltstack(null, &current) != 0) return;
        const enabled = (current.flags & disabled) == 0 and current.sp != null;
        // 尊重现有的大栈。Bionic 等宿主已有的小栈只在注册期间借位，不能在其上执行时更换。
        if (enabled and (current.size >= stack_bytes or (current.flags & 1) != 0)) return;
        var bytes = stack_bytes;
        const p = pages.reserve_stack(&bytes) ?? return;
        const next = SignalStack{ .sp = p, .size = bytes };
        if (sigaltstack(&next, null) != 0) {
            pages.release_stack(p, bytes);
            return;
        }
        // Darwin 的 UNIX2003 接口在 SS_DISABLE 时也会检查最小长度，沿用刚安装的栈大小。
        // 有原栈时必须恢复它本身的地址与大小。
        previous_stack = if (enabled) current else SignalStack{ .flags = disabled, .size = bytes };
        owned_stack = next;
    }
}

export fn bs_thread_exit() void {
    pages.stack_thread_exit();
    if (alternate) {
        const p = owned_stack.sp ?? return;
        var current: SignalStack = .{};
        if (sigaltstack(null, &current) != 0) return;
        // 外部库可能已经换过栈。只撤销自己登记的那一块，撤销失败时不能释放仍在使用的内存。
        if (current.sp == p and (current.flags & disabled) == 0) {
            if (sigaltstack(&previous_stack, null) != 0) return;
        }
        previous_stack = .{ .flags = disabled };
        const bytes = owned_stack.size;
        owned_stack = .{};
        pages.release_stack(p, bytes);
    }
}

extern fn SetThreadStackGuarantee(size: *u32) i32;
extern fn sigaltstack(next: ?*const SignalStack, previous: ?*SignalStack) i32;

// 进程修改环境变量后，C 库可能已换掉整个表。枚举和启动子进程时都要重新取。
const Environment = ?[*]?[*:0]const u8;
extern var environ: Environment;
extern fn _NSGetEnviron() *Environment;

pub const environment = bs_environ;

export fn bs_environ() Environment {
    if (builtin.os == .macos) return _NSGetEnviron().*;
    if (builtin.os == .linux or builtin.os == .android or builtin.os == .wasi) return environ; // wasi-libc：用到 environ 就在启动时填好
    return null;
}

// Linux 和 Android 用 getrandom，Darwin、WASI 的 getentropy 单次至多 256 字节。
// 保留系统错误给上层：标准库随机源遇到 EINTR 会重试，进程哈希允许退回时间和地址。
pub fn random_read(p: [*]u8, n: usize) isize {
    if (builtin.os == .macos or builtin.os == .wasi) {
        const k = #min(n, 256);
        return if (getentropy(p, k) == 0) k as isize else -1;
    } else if (builtin.os == .linux or builtin.os == .android) {
        return getrandom(p, n, 0);
    }
    return -1;
}

// SplitMix64。Windows 启动时不用会额外加载 DLL 的 rand_s。这里只生成哈希种子，不能用作密码学随机数。
fn mix(x: u64) u64 {
    var z = x +% step;
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
    return z ^ (z >> 31);
}

fn process_seed() u64 {
    var s: u64 = 0;
    if (builtin.os == .windows) {
        var counter: u64 = 0;
        var ft: u64 = 0;
        _ = QueryPerformanceCounter(&counter);
        GetSystemTimePreciseAsFileTime(&ft);
        const ids = (GetCurrentProcessId() as u64) << 32 | (GetCurrentThreadId() as u64);
        s = mix(counter) ^ mix(ft) ^ mix(ids) ^ mix(#int_from_ptr(&s)) ^ mix(GetModuleHandleW(null));
    } else if (builtin.os == .android) {
        arc4random_buf(&s, 8);
    } else {
        if (random_read(&s as [*]u8, 8) != 8) s = 0;
    }
    if (s != 0) return s;
    var ft: u64 = 0;
    if (builtin.os == .windows) GetSystemTimePreciseAsFileTime(&ft);
    const seconds = if (builtin.os == .windows) #bit_cast(i64, ft / 10000000)
        else if (#size_of(usize) == 4) __time64(null)
        else time(null);
    return (#bit_cast(u64, seconds) *% step) ^ (#int_from_ptr(&s) as u64);
}

extern fn getentropy(buf: [*]u8, len: usize) i32;
extern fn getrandom(buf: [*]u8, len: usize, flags: u32) isize;
extern fn arc4random_buf(buf: *u64, len: usize) void;
extern fn QueryPerformanceCounter(value: *u64) i32;
extern fn GetSystemTimePreciseAsFileTime(value: *u64) void;
extern fn GetCurrentProcessId() u32;
extern fn GetCurrentThreadId() u32;
extern fn GetModuleHandleW(name: ?[*:0]const u16) usize;
extern fn time(out: ?*i64) i64;
extern fn __time64(out: ?*i64) i64;

test "进程哈希用的 SplitMix64 固定向量" {
    try #expect(mix(0) == 0xe220a8397b1dcdaf);
    try #expect(mix(step) == 0x6e789e6aa1b965f4);
}
