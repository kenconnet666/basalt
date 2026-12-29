// 读写内存（docs/std.md 第 3.3 节）：BytesReader 从一段字节里读；FixedWriter 写进调用方给的缓冲（放不下是 error.no_space）；
// ListWriter 写进 RawList(u8)（要分配，要不到是 error.out_of_memory）。fmt.buf_print / fmt.alloc_print 靠后两个。
// BytesWriter 按字节拼二进制（目标文件、调试信息）：小端整数、LEB128、补齐、回填。

import std.core.io.{Writer, Reader};
import std.core.mem;
import std.core.mem.leb128;
import std.core.collections.list.{RawList};
import std.core.testing;

pub const BytesReader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn init(bytes: []const u8) BytesReader {
        return .{ .bytes };
    }

    pub fn read(self: *BytesReader, buf: []u8) !usize {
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
        return .{ .buf };
    }

    // 放不下就一个字节都不写，是 error.no_space
    pub fn write(self: *FixedWriter, bytes: []const u8) !void {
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
    list: *RawList(u8),
    a: mem.Allocator,

    pub fn write(self: *ListWriter, bytes: []const u8) !void {
        try self.list.try_append_slice(self.a, bytes);
    }

    // 当 Writer 用
    pub fn writer(self: *ListWriter) Writer {
        return self as Writer;
    }
};

/// 写进来的都不要，只数有多少：量一样东西写出来多大、跑一遍不看结果用
///     var sink = io.Sink{}; try doc.to_html(sink.writer(), .{}); … sink.written
@also_called("discard", "Discard", "DevNull", "NullWriter", "CountingWriter")
pub const Sink = struct {
    written: u64 = 0,
    writes: u64 = 0, // 写了几次：底下是套接字时，几次就是几个包

    pub fn write(self: *Sink, bytes: []const u8) !void {
        self.written += bytes.len;
        self.writes += 1;
    }

    pub fn writer(self: *Sink) Writer {
        return self as Writer;
    }
};

// 按字节拼二进制（目标文件、调试信息、链接器的输出）：整数小端（int 另给端序），LEB128，补零到对齐，按下标回填。
// 写进 list（同 RawList.push：要不到内存时 panic）；用完 deinit，或者 to_owned_slice 把写好的交出去。位置是 u32（目标文件里的偏移都是 32 位的）
pub const BytesWriter = struct {
    list: RawList(u8) = .{},
    a: mem.Allocator,

    pub fn init(a: mem.Allocator) BytesWriter {
        return .{ .a };
    }

    pub fn deinit(self: *BytesWriter) void {
        self.list.deinit(self.a);
    }

    /// 写好的交给调用的人（他用同一个分配器放）；这里变空
    pub fn to_owned_slice(self: *BytesWriter) []u8 {
        return self.list.to_owned_slice(self.a);
    }

    // 清空，留着内存再用
    pub fn clear(self: *BytesWriter) void {
        self.list.clear();
    }

    pub fn data(self: *const BytesWriter) []u8 {
        return self.list.items;
    }

    pub fn len(self: *const BytesWriter) usize {
        return self.list.items.len;
    }

    pub fn pos(self: *const BytesWriter) u32 {
        return self.list.items.len as u32;
    }

    pub fn byte(self: *BytesWriter, v: u8) void {
        self.list.push(self.a, v);
    }

    pub fn add(self: *BytesWriter, bytes: []const u8) void {
        self.list.append_slice(self.a, bytes);
    }

    // 带 0 结尾的串
    pub fn cstr(self: *BytesWriter, s: []const u8) void {
        self.add(s);
        self.byte(0);
    }

    pub fn zeros(self: *BytesWriter, n: usize) void {
        for _ in [0..n) { self.list.push(self.a, 0); }
    }

    // 补零到 alignment 的倍数
    pub fn pad(self: *BytesWriter, alignment: u32) void {
        while (self.list.items.len % alignment != 0) self.list.push(self.a, 0);
    }

    pub fn word(self: *BytesWriter, v: u16) void {
        self.list.append_int(self.a, u16, v, .little);
    }

    pub fn dword(self: *BytesWriter, v: u32) void {
        self.list.append_int(self.a, u32, v, .little);
    }

    pub fn qword(self: *BytesWriter, v: u64) void {
        self.list.append_int(self.a, u64, v, .little);
    }

    // 小端写一个 T（宽度跟着类型：put(u32, x)）
    pub fn put(self: *BytesWriter, T: type, v: T) void {
        self.list.append_int(self.a, T, v, .little);
    }

    pub fn int(self: *BytesWriter, T: type, v: T, comptime order: mem.Endian) void {
        self.list.append_int(self.a, T, v, order);
    }

    pub fn uleb(self: *BytesWriter, v: u64) void {
        var buf: leb128.Buffer = undefined;
        self.add(buf[0..leb128.encode_unsigned(&buf, v)]);
    }

    pub fn sleb(self: *BytesWriter, v: i64) void {
        var buf: leb128.Buffer = undefined;
        self.add(buf[0..leb128.encode_signed(&buf, v)]);
    }

    // 回填：at 处的 T（小端）
    pub fn set(self: *BytesWriter, T: type, at: usize, v: T) void {
        mem.write(T, self.list.items.ptr + at, v, .little);
    }

    pub fn write(self: *BytesWriter, bytes: []const u8) !void {
        self.add(bytes);
    }

    // 当 Writer 用
    pub fn writer(self: *BytesWriter) Writer {
        return self as Writer;
    }
};

test "BytesWriter：整数、LEB128、补齐、回填" {
    var w = BytesWriter.init(testing.allocator());
    defer w.deinit();
    w.byte(1);
    w.word(0x0302);
    w.dword(0x07060504);
    w.pad(8);
    w.uleb(624485);
    w.sleb(-123456);
    w.set(u16, 1, 0xbbaa);
    const want = [_]u8{ 1, 0xaa, 0xbb, 4, 5, 6, 7, 0, 0xe5, 0x8e, 0x26, 0xc0, 0xbb, 0x78 };
    try #expect(w.data() == want[0..]);
}
