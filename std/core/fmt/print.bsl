// 写成字符串（docs/std.md 第 5 节）：buf_print 写进调用方给的缓冲，alloc_print 写进新分配的；插值字符串的展开同 io.print。

import std.core.fmt.{Interp};
import std.core.io;
import std.core.mem;
import std.core.collections.list.{List};

// 写进调用方给的缓冲，返回写了的那段：fmt.buf_print(&buf, $"{x},{y}")；放不下是 error.no_space
pub fn buf_print(buf: []u8, s: Interp) io.Error![]u8 {
    var w = io.FixedWriter.init(buf);
    #write(&w, s) catch |err| return err;
    return w.written();
}

// 写进新分配的字符串（调用方 mem.free）：const name = try fmt.alloc_print(a, $"{base}_{i}.png");
pub fn alloc_print(a: mem.Allocator, s: Interp) mem.Error![]u8 {
    var list: List(u8) = .{};
    var w = io.ListWriter{ .list = &list, .a };
    #write(&w, s) catch {
        list.deinit(a);
        return error.out_of_memory;
    };
    return list.to_owned_slice(a);
}
