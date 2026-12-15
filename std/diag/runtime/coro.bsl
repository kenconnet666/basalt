// Basalt 无栈协程的帧头，代码生成和运行时共同使用。每个函数地址占一个 8 字节槽，
// 32 位目标只读每个槽前面的 4 字节。其余空间不保证初始化。
import .output.{Buffer};

pub const CoroHeader = struct {
    resume: [8]u8,
    destroy: [8]u8,
    state: u32,
    waiter_at: u32, // promise 里等待者相对帧开头的字节偏移，生成器为 0
};

// 与 runtime/basalt_rt.c 的 BsFrameInfo 一致。符号化负责锁、平台后备和路径裁剪。
const FrameInfo = struct { func: [256]u8, file: [512]u8, line: i32 };
extern fn bs_symbolize(pc: *const anyopaque, out: *FrameInfo) void;

// 等待者的地址从 promise 读，不假设对齐。逐字节拷入本机宽度的值，大小端均按目标布局。
fn address(p: [*]const u8) usize {
    var bytes: [#size_of(usize)]u8 = undefined;
    inline for (0..#size_of(usize)) |i| bytes[i] = p[i];
    return #bit_cast(usize, bytes);
}

fn function_address(h: *const CoroHeader) usize {
    const resume = address(&h.resume);
    return if (resume != 0) resume else address(&h.destroy);
}

fn terminated(bytes: []const u8) []const u8 {
    for (bytes, 0..) |c, i| {
        if (c == 0) return bytes[0..i];
    }
    return bytes;
}

// 只读仍然存活的帧。最多显示 32 层，出错时不分配链表，也不递归。
pub fn print(cur: [*]const u8) void {
    if (#offset_of(FrameInfo, "file") != 256 or #offset_of(FrameInfo, "line") != 768 or #size_of(FrameInfo) != 772) {
        #compile_error("FrameInfo must match BsFrameInfo in basalt_rt.c");
    }
    var out: Buffer = .{};
    out.text("async stack (the tasks awaiting this one):\n");
    out.flush();
    var frame = cur;
    for (0..32) |depth| {
        const header = #ptr_from_int(*const CoroHeader, #int_from_ptr(frame));
        const pc = function_address(header);
        out.text("  #");
        out.number(depth);
        out.text(" ");
        if (pc == 0) {
            out.text("?");
        } else {
            var entry: FrameInfo = undefined;
            // 符号化按返回地址查前一字节，函数入口加 1 后交给它。
            bs_symbolize(#ptr_from_int(*const anyopaque, pc + 1), &entry);
            const name = terminated(&entry.func);
            const suffix = ".resume";
            if (name.len > suffix.len and name[name.len - suffix.len ..] == suffix) {
                out.text(name[0 .. name.len - suffix.len]);
            } else {
                out.text(name);
            }
            if (entry.line > 0) {
                out.text("  ");
                out.text(terminated(&entry.file));
                out.text(":");
                out.number(entry.line as u32);
            }
        }
        out.text("\n");
        out.flush();
        if (header.waiter_at == 0) break;
        const next = address(frame + header.waiter_at);
        if (next == 0) break;
        frame = #ptr_from_int([*]const u8, next);
    }
}
