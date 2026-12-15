// 错误返回追踪（syntax.md 第 10.2 节）。记录编译器提供的静态文件名和函数名；
// 每线程只保留最后 32 处，测试和模糊测试复用线程时由运行时重置。
import .output.{Buffer};

const Entry = struct { file: [*:0]const u8, line: i32, func: [*:0]const u8 };
const capacity = 32;
const History = struct {
    entries: [capacity]Entry = undefined,
    count: u64 = 0,
    printing: bool = false,
};

threadlocal var history: History = .{};

export fn bs_trace_reset() void {
    history.count = 0;
    history.printing = false;
}

export fn bs_err_trace(begin: bool, file: [*:0]const u8, line: i32, func: [*:0]const u8) void {
    // 输出重定向的回调也可能返回错误，不让回调改写正在输出的路径。
    if (history.printing) return;
    if (begin) history.count = 0;
    history.entries[(history.count % capacity) as usize] = .{ .file, .line, .func };
    history.count += 1;
}

extern fn bs_flush_stderr() void;

// e 为空时只打印路径（.! 的错误名交给 panic），否则先输出名称或数字编号。
pub fn print(e: ?u16, names: ?[*]const [*:0]const u8) void {
    if (history.printing) return;
    history.printing = true;
    defer history.printing = false;
    var out: Buffer = .{};
    if (e) |code| {
        if (names) |ns| {
            out.text("error.");
            out.string(ns[code]);
        } else {
            out.text("error #");
            out.number(code);
        }
        out.text("\n");
        out.flush();
    }
    const skipped = history.count -| capacity;
    if (skipped != 0) {
        out.text("  … (");
        out.number(skipped);
        out.text(" earlier)\n");
        out.flush();
    }
    var i = skipped;
    while (i < history.count) : (i += 1) {
        const entry = history.entries[(i % capacity) as usize];
        out.text("  ");
        out.string(entry.file);
        out.text(":");
        const line = entry.line as i64;
        if (line < 0) out.text("-");
        out.number(#abs(line) as u64);
        out.text("  ");
        out.string(entry.func);
        out.text("\n");
        out.flush();
    }
    bs_flush_stderr();
}
