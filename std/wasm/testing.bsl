//*
裸的 wasm 上的测试运行器（basalt test --target=wasm64-none）：编译器的测试入口 bs_main 调 bs_test_main，这里筛选、跑、打结果。
和宿主的 std.diag.runner 比去掉了线程、捕获、分配记录、语料（那些要线程和 io）：单线程、一个进程里按先后跑；
panic 直接结束整个进程（wasm 没有切栈），所以 basalt test 一个测试起一个进程（selfhost/driver/commands/wasm_test.bsl：先 --list、再一个个 --exact 名字）。
选项：--list（只打名字）、--exact（名字片段按整个名字比）、别的 -- 开头的忽略，其余是名字里含有的片段。
同时给 #expect 系的失败说明（bs_expect*，格式同 std.diag.testing.expect 的）。
*//

import std.core.c;
import .host;

const Z = [*:0]const u8;

// 测试表的一行：同 std.diag.testing.test_case.Test（那边的 import 带进 std.io，这里照布局复写一份）
const Test = struct {
    name: Z,
    run: ?*anyopaque,
    file: Z,
    line: i32,
    each: ?*anyopaque,
    cases: u32,
    fuzz: ?*anyopaque,
    corpus: ?Z,
    tags: Z,
};

const Plain = *fn () u16;
const Each = *fn (usize) u16;

// ---------------------------------------------------------------- 输出

const Buffer = struct {
    bytes: [512]u8 = undefined,
    len: usize = 0,

    fn flush(self: *Buffer) void {
        if (self.len == 0) return;
        host.print(self.bytes[0..self.len]);
        self.len = 0;
    }

    fn byte(self: *Buffer, ch: u8) void {
        if (self.len == self.bytes.len) self.flush();
        self.bytes[self.len] = ch;
        self.len += 1;
    }

    fn text(self: *Buffer, s: []const u8) void {
        for ch in s { self.byte(ch); }
    }

    fn string(self: *Buffer, s: Z) void {
        self.text(c.span(s));
    }

    fn number(self: *Buffer, value: u64) void {
        var digits: [20]u8 = undefined;
        var i: usize = digits.len;
        var n = value;
        while (true) {
            i -= 1;
            digits[i] = '0' + #trunc(u8, n % 10);
            n /= 10;
            if (n == 0) break;
        }
        self.text(digits[i..]);
    }

    fn signed(self: *Buffer, value: i64) void {
        if (value < 0) self.byte('-');
        self.number(if (value < 0) (0 as u64) -% #bit_cast(u64, value) else value as u64);
    }
};

// ---------------------------------------------------------------- #expect 的失败说明

fn start(out: *Buffer, text: Z, file: Z, line: i32, kind: []const u8) void {
    out.string(file);
    out.text(":");
    out.signed(line);
    out.text(": ");
    out.text(kind);
    out.text("(");
    out.string(text);
    out.text(") failed");
}

fn finish(out: *Buffer) void {
    out.text("\n");
    out.flush();
}

fn compare_tail(out: *Buffer, op: Z) void {
    out.text(" (");
    out.string(op);
    out.text(")");
}

export fn bs_expect(ok: bool, code: u16, text: Z, file: Z, line: i32) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    finish(&out);
    return code;
}

export fn bs_expect_i64(ok: bool, code: u16, text: Z, left: i64, op: Z, right: i64, file: Z, line: i32) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": left ");
    out.signed(left);
    out.text(", right ");
    out.signed(right);
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_u64(ok: bool, code: u16, text: Z, left: u64, op: Z, right: u64, file: Z, line: i32) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": left ");
    out.number(left);
    out.text(", right ");
    out.number(right);
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_bool(ok: bool, code: u16, text: Z, left: bool, op: Z, right: bool, file: Z, line: i32) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": left ");
    out.text(if (left) "true" else "false");
    out.text(", right ");
    out.text(if (right) "true" else "false");
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_f64(ok: bool, code: u16, text: Z, _left: f64, op: Z, _right: f64, file: Z, line: i32) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": (floating-point values differ)"); // 格式化浮点要整个 std.core.fmt：这里不带，宿主上的测试看得到具体的数
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_ptr(
    ok: bool, code: u16, text: Z, left: ?*const anyopaque, op: Z, right: ?*const anyopaque, file: Z, line: i32
) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": left ");
    out.number(if (left) |l| #int_from_ptr(l) as u64 else 0);
    out.text(", right ");
    out.number(if (right) |r| #int_from_ptr(r) as u64 else 0);
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_str(
    ok: bool, code: u16, text: Z, lp: [*]const u8, ll: usize, op: Z, rp: [*]const u8, rl: usize, file: Z, line: i32
) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": left \"");
    out.text(lp[0..#min(ll, 120)]);
    out.text("\", right \"");
    out.text(rp[0..#min(rl, 120)]);
    out.text("\"");
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_error_cmp(
    ok: bool, code: u16, text: Z, left: u16, op: Z, right: u16, names: [*]const Z, file: Z, line: i32
) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect");
    out.text(": left error.");
    out.string(names[left]);
    out.text(", right error.");
    out.string(names[right]);
    compare_tail(&out, op);
    finish(&out);
    return code;
}

export fn bs_expect_error(
    ok: bool, code: u16, text: Z, got: u16, want: u16, names: [*]const Z, file: Z, line: i32
) u16 {
    if (ok) return 0;
    var out = Buffer{};
    start(&out, text, file, line, "#expect_error");
    out.text(": got ");
    if (got == 0) out.text("no error") else {
        out.text("error.");
        out.string(names[got]);
    }
    if (want != 0) {
        out.text(", want error.");
        out.string(names[want]);
    }
    finish(&out);
    return code;
}

// ---------------------------------------------------------------- std.testing.allocator() 的底层（宿主上在 std.diag.runtime.test_alloc：记账查泄漏）
// 这里直接走系统分配器（线性内存里的堆），不查泄漏

extern fn bs_sys_alloc(size: usize, align: usize) ?[*]u8;
extern fn bs_sys_free(p: ?[*]u8, size: usize, align: usize) void;

var alloc_state: u8 = 0;

export fn bs_test_alloc_state() *anyopaque {
    return &alloc_state as *anyopaque;
}

// 这个测试已经结束、别的线程还在用它的分配器：这里没有线程，不会有
export fn bs_test_alloc_ended(state: *anyopaque) bool {
    _ = state;
    return false;
}

export fn bs_test_alloc(state: *anyopaque, size: usize, align: usize) ?[*]u8 {
    _ = state;
    return bs_sys_alloc(size, align);
}

export fn bs_test_free(state: *anyopaque, p: [*]u8, size: usize, align: usize) void {
    _ = state;
    bs_sys_free(p, size, align);
}

export fn bs_test_resize(state: *anyopaque, p: [*]u8, old: usize, new: usize, align: usize) bool {
    _ = state;
    _ = p;
    _ = old;
    _ = new;
    _ = align;
    return false; // 原地改不了大小：调用方退回分配、拷贝、释放
}

// 哈希的种子：宿主上是每个进程随机的（std.sys.startup），测试里固定、遍历顺序每次一样
@export("bs_hash_seed")
var hash_seed: u64 = 0x2d358dccaa6c78a5;

// 时钟：裸的 wasm 宿主没给（以后可以加一个导入）；计时的地方读到 0
export fn clock_gettime(clock: i32, ts: *[2]i64) i32 {
    _ = clock;
    ts[0] = 0;
    ts[1] = 0;
    return 0;
}

// ---------------------------------------------------------------- 运行器

fn selected(name: []const u8, filters: []const []const u8, exact: bool) bool {
    if (filters.len == 0) return true;
    for f in filters {
        if (if (exact) name == f else name.index_of(f) != null) return true;
    }
    return false;
}

const max_filters: usize = 16;

export fn bs_test_main(tests: [*]const Test, count: u32, argc: i32, argv: ?[*]const Z, error_names: [*]const Z) i32 {
    _ = argc;
    _ = argv;
    // 命令行：宿主给的（basalt_args，参数之间 NUL 分开）
    var args_buf: [2048]u8 = undefined;
    const n = host.args(&args_buf);
    var list_only = false;
    var exact = false;
    var filters: [max_filters][]const u8 = undefined;
    var nf: usize = 0;
    var at: usize = 0;
    while (at < n) {
        var end = at;
        while (end < n and args_buf[end] != 0) end += 1;
        const arg = args_buf[at..end];
        at = end + 1;
        if (arg == "--list") {
            list_only = true;
        } else if (arg == "--exact") {
            exact = true;
        } else if (!arg.starts_with("--") and nf < max_filters) {
            filters[nf] = arg;
            nf += 1;
        }
    }
    var passed: u32 = 0;
    var failed: u32 = 0;
    var out = Buffer{};
    for i in [0..count) {
        const t = &tests[i];
        if (t.fuzz != null) continue; // 模糊测试要语料目录：这里不跑
        const name = c.span(t.name);
        const runs: usize = if (t.each != null) t.cases else 1;
        for k in [0..runs) {
            var full_buf: [256]u8 = undefined;
            var full: []const u8 = name;
            if (t.each != null) {
                var b = Buffer{};
                b.text(name);
                b.text("[");
                b.number(k as u64);
                b.text("]");
                const len = #min(b.len, full_buf.len);
                for j in [0..len) { full_buf[j] = b.bytes[j]; }
                full = full_buf[0..len];
            }
            if (!selected(full, filters[0..nf], exact)) continue;
            if (list_only) {
                out.text(full);
                out.text("\n");
                continue;
            }
            const err: u16 = if (t.each) |f| (f as Each)(k) else (t.run.! as Plain)();
            if (err == 0) {
                passed += 1;
                out.text("ok   ");
                out.text(full);
                out.text("\n");
            } else {
                failed += 1;
                out.text("FAIL ");
                out.text(full);
                out.text("  (");
                out.string(t.file);
                out.text(":");
                out.signed(t.line);
                out.text(")\n");
                const en = c.span(error_names[err]);
                if (en != "expect_failed") {
                    out.text("  error.");
                    out.text(en);
                    out.text("\n");
                }
            }
            out.flush();
        }
    }
    if (!list_only) {
        out.number(passed as u64);
        out.text(" passed, ");
        out.number(failed as u64);
        out.text(" failed\n");
    }
    out.flush();
    return if (failed > 0) 1 else 0;
}
