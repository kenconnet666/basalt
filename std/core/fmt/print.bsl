// 写成字符串（docs/std.md 第 5 节）：buf_print 写进调用方给的缓冲，alloc_print 写进新分配的；插值字符串的展开同 io.print。

import std.core.fmt.{Interp};
import std.core.io;
import std.core.mem;
import std.core.collections.list.{RawList};

// 写进调用方给的缓冲，返回写了的那段：fmt.buf_print(&buf, $"{x},{y}")；放不下是 error.no_space
pub fn buf_print(buf: []u8, s: Interp) ![]u8 {
    var w = io.FixedWriter.init(buf);
    try #write(&w, s);
    return buf[0..w.len]; // 直接切 buf（不写 w.written()）：看得出给回来的就是交进来的那一段（S031）
}

// #panic($"… {v}") 的文字（编译器调它）：写进这个线程自己的一小块里，放不下的截掉——停下的时候不分配
threadlocal var last_words: [1024]u8 = #zero([1024]u8);

const LastWords = struct {
    len: usize = 0,

    pub fn write(self: *LastWords, bytes: []const u8) !void {
        const n = #min(bytes.len, last_words.len - self.len);
        mem.copy(last_words[self.len..], bytes[0..n]);
        self.len += n;
    }
};

pub fn panic_text(s: Interp) []const u8 {
    var w = LastWords{};
    #write(&w, s) catch {};
    return last_words[0..w.len];
}

// $"{m}" == "e2e4" 就是调它：排出来的字和 text 一样不一样。边排边比，不另外拼；text 那边先算
pub fn reads(s: Interp, text: []const u8) bool {
    var w = Matching{ .left = text };
    #write(&w, s) catch {};
    return w.same and w.left.len == 0;
}

const Matching = struct {
    left: []const u8, // 还没对上的
    same: bool = true,

    pub fn write(self: *Matching, bytes: []const u8) !void {
        self.same = self.same and self.left.starts_with(bytes);
        if (self.same) self.left = self.left[bytes.len..]; // 不一样了也接着走：后面的洞照样算
    }
};

// text.starts_with($"{key}=")、text.strip_prefix($"{key}=") 就是调它：排出来的字是 text 的开头，给后面剩下的；不是是 null
pub fn past_prefix(text: []const u8, s: Interp) ?[]const u8 {
    var w = Matching{ .left = text };
    #write(&w, s) catch {};
    return if (w.same) w.left else null;
}

// text.ends_with($"/{name}")、strip_suffix：排出来的字是 text 的末尾，给前面剩下的。要先知道有多长：短的攒在栈上，256 个字节以上的
// 临时分配
pub fn before_suffix(text: []const u8, s: Interp) ?[]const u8 {
    var tail = Tail{};
    defer tail.more.deinit(mem.c_allocator());
    #write(&tail, s) catch {};
    return text.strip_suffix(tail.said());
}

const Tail = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    more: RawList(u8) = .{}, // buf 放不下以后整段都在这里

    pub fn write(self: *Tail, bytes: []const u8) !void {
        if (self.more.items.len == 0 and self.len + bytes.len <= self.buf.len) {
            mem.copy(self.buf[self.len..], bytes);
            self.len += bytes.len;
            return;
        }
        if (self.more.items.len == 0) self.more.append_slice(mem.c_allocator(), self.buf[0..self.len]);
        self.more.append_slice(mem.c_allocator(), bytes);
    }

    fn said(self: *const Tail) []const u8 {
        return if (self.more.items.len != 0) self.more.items else self.buf[0..self.len];
    }
};

// 写进新分配的字符串（调用方 mem.free）：const name = fmt.alloc_print(a, $"{base}_{i}.png");
// 分配失败停下（mem.out_of_memory），要接住用 try_alloc_print
pub fn alloc_print(a: mem.Allocator, s: Interp) []u8 {
    return try_alloc_print(a, s) catch mem.out_of_memory();
}

pub fn try_alloc_print(a: mem.Allocator, s: Interp) ![]u8 {
    var list: RawList(u8) = .{};
    var w = io.ListWriter{ .list = &list, .a };
    #write(&w, s) catch {
        list.deinit(a);
        return error.out_of_memory;
    };
    return list.to_owned_slice(a);
}
