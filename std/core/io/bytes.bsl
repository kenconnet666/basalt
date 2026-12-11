// 读写内存（docs/std.md 第 3.3 节）：BytesReader 从一段字节里读；FixedWriter 写进调用方给的缓冲（放不下是 error.no_space）；
// ListWriter 写进 List(u8)（要分配，要不到是 error.out_of_memory）。fmt.buf_print / fmt.alloc_print 靠后两个。

import std.core.io.{Writer, Reader, Error};
import std.core.mem;
import std.core.collections.list.{List};

pub const BytesReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) BytesReader {
        return .{ .bytes = bytes };
    }

    pub fn read(self: *BytesReader, buf: []u8) Error!usize {
        const n = #min(buf.len, self.bytes.len - self.pos);
        mem.copy(buf[0..n], self.bytes[self.pos .. self.pos + n]);
        self.pos += n;
        return n;
    }

    // 当 Reader 用
    pub fn reader(self: *BytesReader) Reader {
        return self as Reader;
    }
};

pub const FixedWriter = struct {
    buf: []u8,
    len: usize = 0,

    pub fn init(buf: []u8) FixedWriter {
        return .{ .buf = buf };
    }

    // 放不下就一个字节都不写，是 error.no_space
    pub fn write(self: *FixedWriter, bytes: []const u8) Error!void {
        if (bytes.len > self.buf.len - self.len) return error.no_space;
        mem.copy(self.buf[self.len..], bytes);
        self.len += bytes.len;
    }

    // 写进去的那些
    pub fn written(self: *const FixedWriter) []u8 {
        return self.buf[0..self.len];
    }

    // 当 Writer 用
    pub fn writer(self: *FixedWriter) Writer {
        return self as Writer;
    }
};

pub const ListWriter = struct {
    list: *List(u8),
    a: mem.Allocator,

    pub fn write(self: *ListWriter, bytes: []const u8) Error!void {
        self.list.append_slice(self.a, bytes) catch return error.out_of_memory;
    }

    // 当 Writer 用
    pub fn writer(self: *ListWriter) Writer {
        return self as Writer;
    }
};
