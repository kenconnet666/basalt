import builtin;
import .output.{Buffer};
import .streams;

pub const capture_stack = bs_capture_stack;
pub const print_frames = bs_print_frames;

// Windows 由系统抓返回地址。其他目标直接使用平台展开器，采集阶段不初始化符号库。wasm 上抓不到（栈在宿主手里）：没有帧。
// C ABI 的转接层与 .impl 都禁止内联和相互尾调，跳过这两帧后才是调用者。
@inline(.never)
export fn bs_capture_stack(pcs: [*]usize, max: u32, skip: u32) u32 {
    if (max == 0 or skip > 0xfffffffd) return 0;
    if (builtin.os == .windows) {
        return RtlCaptureStackBackTrace(skip + 2, max, pcs, null) as u32;
    } else if (builtin.os == .wasi) {
        return 0;
    } else {
        var trace = Capture{ .pcs, .max, .skip = skip + 2 };
        _ = _Unwind_Backtrace(collect, &trace);
        return trace.count;
    }
}

/// 从这里往外一直走到头（POSIX；Windows 的崩溃处理按寄存器走）
@inline(.never)
pub fn capture_deep(to: *Deep) void {
    if (builtin.os == .windows or builtin.os == .wasi) return;
    var trace = Capture{ .pcs = &to.pcs, .max = 0, .skip = 1, .deep = to };
    _ = _Unwind_Backtrace(collect, &trace);
}

const Capture = struct {
    pcs: [*]usize,
    max: u32,
    skip: u32,
    count: u32 = 0,
    deep: ?*Deep = null // 走到头的那种：交给它，不看 max
};

const end_of_stack: i32 = 5; // _URC_END_OF_STACK

fn collect(ctx: *anyopaque, trace: *Capture) i32 {
    if (trace.skip != 0) {
        trace.skip -= 1;
        return 0;
    }
    if (trace.deep == null and trace.count >= trace.max) return end_of_stack;
    var pc: usize = 0;
    if (builtin.arch == "armv7") {
        // ARM EHABI 的 _Unwind_GetIP 是内联函数，取核心寄存器 r15 并去掉 Thumb 模式位。
        if (_Unwind_VRS_Get(ctx, 0, 15, 0, &pc) != 0) return end_of_stack;
        pc &= ~(1 as usize);
    } else {
        var before: i32 = 0;
        pc = _Unwind_GetIPInfo(ctx, &before);
        // 信号帧有时直接给出出错的指令。统一按返回地址存储，符号化时减一。
        if (before != 0) pc +%= 1;
    }
    if (pc == 0) return end_of_stack;
    if (trace.deep) |to| return if (to.add(pc)) 0 else end_of_stack;
    trace.pcs[trace.count] = pc;
    trace.count += 1;
    return if (trace.count == trace.max) end_of_stack else 0;
}

extern fn RtlCaptureStackBackTrace(skip: u32, max: u32, pcs: [*]usize, hash: ?*u32) u16;
extern fn _Unwind_Backtrace(callback: *fn (*anyopaque, *Capture) i32, trace: *Capture) i32;
extern fn _Unwind_GetIPInfo(ctx: *anyopaque, before: *i32) usize;
extern fn _Unwind_VRS_Get(ctx: *anyopaque, group: i32, reg: u32, rep: i32, value: *usize) i32;

// 运行时共用的符号化结果。与 basalt_rt.h 的 BsFrameInfo 对齐，不引入堆和格式化模块。
pub const FrameInfo = struct {
    func: [256]u8,
    file: [512]u8,
    line: i32,

    pub fn resolve(self: *FrameInfo, pc: usize) void {
        if (#offset_of(FrameInfo, "file") != 256
                or #offset_of(FrameInfo, "line") != 768
                or #size_of(FrameInfo) != 772) {
            #compile_error("FrameInfo must match BsFrameInfo in basalt_rt.h");
        }
        bs_symbolize(#ptr_from_int(*const anyopaque, pc), self);
    }

    pub fn function(self: *const FrameInfo) []const u8 {
        return terminated(&self.func);
    }

    // 运行时自己的帧：C 运行时和导出的入口（bs_ 开头）、这个文件夹里的函数（panic、崩溃处理）、std.crt（代替 C 库的）。
    // 无 import 的宿主程序也能打栈，不能依赖 std.core 的字符串扩展方法。
    pub fn runtime(self: *const FrameInfo) bool {
        const name = self.function();
        return starts(name, "bs_") or starts(name, "std.diag.runtime.") or starts(name, "std.crt."); // std.crt：不链 C 库时的线程入口这些
    }

    // 编译器造的转接函数自己占的一层：*fn 的 go.cfn（没有行号）、Fn 的 go.fn（同 std/diag/sym/frame.bsl 的 is_thunk）
    pub fn thunk(self: *const FrameInfo) bool {
        const name = self.function();
        return ends(name, ".fn") or self.line == 0 and ends(name, ".cfn");
    }

    pub fn path(self: *const FrameInfo) []const u8 {
        return terminated(&self.file);
    }
};

fn starts(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and s[0..prefix.len] == prefix;
}

fn ends(s: []const u8, suffix: []const u8) bool {
    return s.len >= suffix.len and s[s.len - suffix.len ..] == suffix;
}

fn terminated(bytes: []const u8) []const u8 {
    for c, i in bytes, [0..) {
        if (c == 0) return bytes[0..i];
    }
    return bytes;
}

extern fn bs_symbolize_frames(pc: *const anyopaque, out: *FrameInfo, max: u32) u32;

// pcs[at] 起的 wide 层和它前面的 wide 层一样
fn again(pcs: []const usize, at: usize, wide: usize) bool {
    if (at + wide > pcs.len) return false;
    for k in [0..wide) { if (pcs[at + k] != pcs[at + k - wide]) return false; }
    return true;
}

// pcs[at] 起的几层是不是前面刚来过的几层：几层一圈，不是的 0
fn cycle(pcs: []const usize, at: usize) usize {
    for wide in [1 .. #min(at, 24) + 1) { if (again(pcs, at, wide)) return wide; }
    return 0;
}

/// 崩溃时走栈记下的返回地址：最里面的 near 层、最外面的 far 层，中间的只数个数（栈溢出有几万层，看得见从哪进来的）
pub const Deep = struct {
    pcs: [near + far]usize = undefined,
    total: usize = 0,

    const near = 44;
    const far = 20;
    const most = 1 << 20; // 再多就不走了：信息坏了会原地打转

    /// 记一层；该停了是 false
    pub fn add(self: *Deep, pc: usize) bool {
        self.pcs[if (self.total < near) self.total else near + (self.total - near) % far] = pc;
        self.total += 1;
        return self.total < most;
    }

    /// 排好先后打出来
    pub fn print(self: *Deep) void {
        const n = #min(self.total, near + far);
        var outer: [far]usize = undefined; // 外面那截是转着圈写的：最老的挪到头里
        for i in [near..#max(n, near)) {
            outer[i - near] = self.pcs[near + (if (self.total > near + far) (self.total - near + i - near) % far else i - near)];
        }
        for i in [near..#max(n, near)) { self.pcs[i] = outer[i - near]; }
        var trace: Trace = .{};
        trace.out.text("stack trace:\n");
        trace.out.flush();
        trace.crash_frames(self.pcs[0..n], near, self.total - n);
        trace.bare(self.pcs[0..n]);
        streams.flush_stderr();
    }
};

// 一个地址的函数、文件、行（内联的展开成几帧）；没有符号化的目标（wasm）是 "?"
pub fn symbolize(pc: *const anyopaque, out: [*]FrameInfo, max: u32) u32 {
    if (builtin.os == .wasi) {
        out[0].func[0] = '?';
        out[0].func[1] = 0;
        out[0].file[0] = 0;
        out[0].line = 0;
        return 1;
    }
    return bs_symbolize_frames(pc, &out[0], max);
}

export fn bs_symbolize(pc: *const anyopaque, out: *FrameInfo) void {
    _ = symbolize(pc, out as [*]FrameInfo, 1);
}

var crash_entries: [16]FrameInfo = undefined;
var crash_busy: bool = false;

const Trace = struct {
    out: Buffer = .{},
    shown: u32 = 0,

    fn write(self: *Trace, frame: *const FrameInfo) void {
        self.out.text("  #");
        self.out.number(self.shown);
        self.out.byte(' ');
        self.out.text(frame.function());
        if (frame.line != 0) {
            self.out.text("  ");
            self.out.text(frame.path());
            self.out.byte(':');
            self.out.signed_number(frame.line);
        }
        self.out.byte('\n');
        self.out.flush();
        self.shown += 1;
    }

    // 前面 wide 层又来了 n 遍
    fn repeat(self: *Trace, wide: u32, n: u32) void {
        if (n == 0) return;
        self.out.text("  … the same ");
        if (wide == 1) {
            self.out.text("frame ");
        } else {
            self.out.number(wide);
            self.out.text(" frames ");
        }
        self.out.number(n);
        self.out.text(" more times\n");
        self.out.flush();
    }

    // 一帧都没认出来（没带调试信息、符号化的库用不了）：把地址打出来，拿 llvm-symbolizer / atos 还能查——
    // 原来只剩一行 "stack trace:"（2026-12-23 macOS 的 CI 上崩了什么都看不到）
    fn bare(self: *Trace, pcs: []const usize) void {
        if (self.shown != 0) return;
        for pc in pcs[0..#min(pcs.len, 32)] {
            self.out.text("  #");
            self.out.number(self.shown);
            self.out.byte(' ');
            self.out.hex(pc as u64);
            self.out.text("  (no symbols)\n");
            self.shown += 1;
        }
        self.out.flush();
    }

    @inline(.never)
    fn panic_frames(self: *Trace, pcs: []const usize) void {
        var entries: [16]FrameInfo = undefined;
        for pc in pcs {
            if (self.layers(pc, &entries)) return;
        }
    }

    // 崩溃：可能只有一小段备用栈，展开内联层的地方用静态的那块（几个线程同时崩时别的线程用一层的）。
    // 递归爆了栈的有几千层一样的：几个函数绕着调自己也是，刚打过的几层原样又来的只数遍数。
    // skipped 不是 0 时 pcs 中间断开过：第 near 个以后是最外面的几层，中间有这么多层没记下
    fn crash_frames(self: *Trace, pcs: []const usize, near: usize, skipped: usize) void {
        const own = !#atomic_rmw(&crash_busy, .xchg, true, .acquire);
        defer { if (own) #atomic_store(&crash_busy, false, .release); }
        var i: usize = 0;
        while (i < pcs.len) {
            if (skipped != 0 and i == near) {
                self.out.text("  … ");
                self.out.number(skipped);
                self.out.text(" more frames\n");
                self.out.flush();
            }
            const from = if (skipped != 0 and i >= near) near else 0; // 断开的两截不连着比
            const to = if (skipped != 0 and i < near) near else pcs.len;
            const wide = cycle(pcs[from..to], i - from);
            if (wide != 0) {
                var n: u32 = 0;
                while (again(pcs[0..to], i, wide)) : (i += wide) n += 1;
                self.repeat(wide as u32, n);
                continue;
            }
            var one: [1]FrameInfo = undefined;
            if (self.layers(pcs[i], if (own) crash_entries[0..] else one[0..])) return;
            i += 1;
        }
    }

    // 一个返回地址的全部内联层（最内层在前）；到 main 了给 true
    fn layers(self: *Trace, pc: usize, entries: []FrameInfo) bool {
        const n = symbolize(#ptr_from_int(*const anyopaque, pc), entries.ptr, entries.len as u32);
        for *frame in entries[0..n] {
            const name = frame.function();
            if (frame.runtime() or frame.thunk()) continue;
            // 最前面的信号跳板不算：Linux 的可能既没有名字也没有行号，macOS 的是 libsystem_platform 导出的 _sigtramp
            if (self.shown == 0 and frame.line == 0 and name.len != 0 and (name[0] == '?' or ends(name, "!_sigtramp")))
                continue;
            self.write(frame);
            if (name == "main") return true;
        }
        return false;
    }
};

export fn bs_print_frames(pcs: [*]const usize, n: u32, expand_inline: bool) void {
    var trace: Trace = .{};
    trace.out.text("stack trace:\n");
    trace.out.flush();
    if (expand_inline) {
        trace.panic_frames(pcs[0..n]);
    } else {
        trace.crash_frames(pcs[0..n], 0, 0);
    }
    trace.bare(pcs[0..n]);
    if (!expand_inline) streams.flush_stderr();
}
