// 测试断言的失败说明。代码生成器按 runtime/basalt_rt.h 的 C ABI 传入已经求过值的操作数。
// 成功路径不做格式化。失败时使用栈缓冲和运行器的标准输出，保留测试并行捕获与编辑器事件的先后顺序。
import builtin;
import std.core.fmt;
import ..runtime.output.{Buffer};

const Z = [*:0]const u8;
const Names = [*]const Z;

extern fn bs_stop_in_debugger() void;
extern fn bs_flush_stdout() void;
extern fn bs_err_trace(begin: bool, file: Z, line: i32, func: Z) void;

const Site = struct {
    code: u16,
    text: Z,
    file: Z,
    line: i32,

    fn start(self: Site, out: *Buffer, kind: Z) void {
        out.string(self.file);
        out.text(":");
        out.signed_number(self.line);
        out.text(": ");
        out.string(kind);
        out.text("(");
        out.string(self.text);
        out.text(") failed");
    }

    fn finish(self: Site, out: *Buffer, kind: Z) u16 {
        out.text("\n");
        out.flush();
        bs_flush_stdout();
        bs_stop_in_debugger();
        bs_err_trace(true, self.file, self.line, kind);
        return self.code;
    }

    fn compare(self: Site, left: $T, op: Z, right: T) u16 {
        var out = Buffer{ .stdout = true };
        self.start(&out, "#expect");
        out.text(": left ");
        value(&out, left);
        out.text(", right ");
        value(&out, right);
        out.text(" (");
        out.string(op);
        out.text(")");
        return self.finish(&out, "#expect");
    }
};

const ErrorName = struct { name: Z };
const Window = struct { ptr: [*]const u8, len: usize, start: usize };

fn value(out: *Buffer, x: $T) void {
    if (T == bool) {
        out.text(if (x) "true" else "false");
    } else if (T == i64) {
        out.signed_number(x);
    } else if (T == u64) {
        out.number(x);
    } else if (T == f64) {
        var buf: [32]u8 = undefined;
        out.text(fmt.diagnostic_f64(&buf, x));
    } else if (T == ErrorName) {
        out.text("error.");
        out.string(x.name);
    } else if (T == Window) {
        quote(out, x);
    } else if (T == ?*const anyopaque) {
        pointer(out, if (x != null) #int_from_ptr(x) else 0);
    } else {
        #compile_error("unsupported assertion operand");
    }
}

fn pointer(out: *Buffer, addr: usize) void {
    // Win32 的 %p 为指针宽度的大写十六进制，POSIX 非空指针带 0x 前缀。
    const win = builtin.os == .windows;
    if (!win) {
        if (addr == 0) {
            out.text(if (builtin.os == .macos or builtin.os == .android) "0x0" else "(nil)");
            return;
        }
        out.text("0x");
    }
    var buf: [#size_of(usize) * 2]u8 = undefined;
    var i: usize = buf.len;
    var n = addr;
    const digits = if (win) "0123456789ABCDEF" else "0123456789abcdef";
    while (i > 0) {
        i -= 1;
        buf[i] = digits[n & 15];
        n >>= 4;
        if (!win and n == 0) break;
    }
    out.text(buf[i..]);
}

// 显示首个差异前的 40 字节和之后的内容，共至多 120 字节（不切开一个 UTF-8 的字）。按字节转义，不要求输入是 UTF-8。
fn quote(out: *Buffer, w: Window) void {
    var end = w.start + #min(w.len - w.start, 120);
    while (end < w.len and w.ptr[end] & 0xc0 == 0x80) end += 1; // 末尾也不切开一个字
    if (w.start != 0) out.text("…");
    out.byte('"');
    const digits = "0123456789abcdef";
    for i in [w.start..end) {
        const c = w.ptr[i];
        switch (c) {
            '\r' => out.text("\\r"),
            '\n' => out.text("\\n"),
            '\t' => out.text("\\t"),
            '"', '\\' => {
                out.byte('\\');
                out.byte(c);
            },
            else => {
                if (c < 0x20 or c == 0x7f) {
                    out.text("\\x");
                    out.byte(digits[c >> 4]);
                    out.byte(digits[c & 15]);
                } else out.byte(c);
            },
        }
    }
    out.byte('"');
    if (end < w.len) out.text("…");
}

export fn bs_expect(ok: bool, code: u16, text: Z, file: Z, line: i32) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    var out = Buffer{ .stdout = true };
    site.start(&out, "#expect");
    return site.finish(&out, "#expect");
}

export fn bs_expect_i64(ok: bool, code: u16, text: Z, left: i64, op: Z, right: i64, file: Z, line: i32) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    return site.compare(left, op, right);
}

export fn bs_expect_u64(ok: bool, code: u16, text: Z, left: u64, op: Z, right: u64, file: Z, line: i32) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    return site.compare(left, op, right);
}

export fn bs_expect_bool(ok: bool, code: u16, text: Z, left: bool, op: Z, right: bool, file: Z, line: i32) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    return site.compare(left, op, right);
}

export fn bs_expect_f64(ok: bool, code: u16, text: Z, left: f64, op: Z, right: f64, file: Z, line: i32) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    return site.compare(left, op, right);
}

export fn bs_expect_ptr(
    ok: bool, code: u16, text: Z, left: ?*const anyopaque, op: Z, right: ?*const anyopaque, file: Z, line: i32
) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    return site.compare(left, op, right);
}

export fn bs_expect_str(
    ok: bool, code: u16, text: Z, lp: [*]const u8, ll: usize, op: Z, rp: [*]const u8, rl: usize, file: Z, line: i32
) u16 {
    if (ok) return 0;
    var diff: usize = 0;
    while (diff < ll and diff < rl and lp[diff] == rp[diff]) diff += 1;
    var start = diff -| 40;
    while (start > 0 and lp[start] & 0xc0 == 0x80) start -= 1; // 别从一个字的中间切开
    const site = Site{ .code, .text, .file, .line };
    _ = site.compare(Window{ .ptr = lp, .len = ll, .start }, op, Window{ .ptr = rp, .len = rl, .start });
    if (ll > 120 or rl > 120 or start != 0) {
        var out = Buffer{ .stdout = true };
        out.text("  (lengths ");
        out.number(ll);
        out.text(" and ");
        out.number(rl);
        out.text(", first difference at byte ");
        out.number(diff);
        out.text(")\n");
        out.flush();
        bs_flush_stdout();
    }
    return code;
}

export fn bs_expect_error_cmp(
    ok: bool, code: u16, text: Z, left: u16, op: Z, right: u16, names: Names, file: Z, line: i32
) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    return site.compare(ErrorName{ .name = names[left] }, op, ErrorName{ .name = names[right] });
}

export fn bs_expect_error(ok: bool, code: u16, text: Z, got: u16, want: u16, names: Names, file: Z, line: i32) u16 {
    if (ok) return 0;
    const site = Site{ .code, .text, .file, .line };
    var out = Buffer{ .stdout = true };
    site.start(&out, "#expect_error");
    out.text(": got ");
    if (got == 0) out.text("no error") else value(&out, ErrorName{ .name = names[got] });
    if (want != 0) {
        out.text(", want ");
        value(&out, ErrorName{ .name = names[want] });
    }
    return site.finish(&out, "#expect_error");
}
