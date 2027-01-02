// 读写内存（docs/std.md 第 3.3 节）：BytesReader 从一段字节里读（整数、LEB128、一截、到某个字节为止，也当 Reader 用）；FixedWriter 写进调用方给的缓冲（放不下是 error.no_space）；
// ListWriter 写进 RawList(u8)（要分配，要不到是 error.out_of_memory）。fmt.buf_print / fmt.alloc_print 靠后两个。
// BytesWriter 按字节拼二进制（目标文件、调试信息）：小端整数、LEB128、补齐、回填。

import std.core.io.{Writer, Reader};
import std.core.mem;
import std.core.mem.leb128;
import std.core.collections.list.{RawList};
import std.core.testing;

/// 从一段字节里一样一样地读，和 BytesWriter 对称：r.int(u32, .big)、r.take(n)、r.uleb()、r.cstr()……
/// 不够读是 error.end_of_stream，那一样一个字节也不读走。take、rest、cstr 给的是原来那段里的一截，不拷
@also_called(
    "ByteReader", "SliceReader", "StringReader", "Cursor", "BufferReader", "ByteBuffer", "BinaryReader", "DataView",
    "fixed_reader", "FixedReader", "BytesIO", "StringIO", "MemoryStream", "ByteArrayInputStream", "fixedBufferStream"
)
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

    /// 还剩几个没读
    @also_called("remaining", "available", "bytes_left", "readable_bytes")
    pub fn left(self: *const BytesReader) usize {
        return self.bytes.len - self.pos;
    }

    /// 读完了
    @also_called("eof", "is_eof", "at_eof", "is_empty", "done", "is_at_end")
    pub fn at_end(self: *const BytesReader) bool {
        return self.pos == self.bytes.len;
    }

    /// 剩下的整段，都拿走（后面就到头了）；只问还有没有用 at_end()，还剩几个用 left()
    @also_called("remaining_slice", "take_rest", "read_rest")
    pub fn rest(self: *BytesReader) []const u8 {
        defer self.pos = self.bytes.len;
        return self.bytes[self.pos..];
    }

    /// 接下来的 n 个字节（指着原来那段，不拷）；不够是 error.end_of_stream，一个也不读走
    @also_called("read_bytes", "read_slice", "read_n", "get_bytes", "read_string", "read_span")
    pub fn take(self: *BytesReader, n: usize) ![]const u8 {
        if (n > self.left()) return error.end_of_stream;
        defer self.pos += n;
        return self.bytes[self.pos .. self.pos + n];
    }

    /// 往前走 n 个
    @also_called("advance", "discard", "skip_bytes")
    pub fn skip(self: *BytesReader, n: usize) !void {
        _ = try self.take(n);
    }

    /// 跳到第 n 个字节（从这段的开头数，往前往后都行）：文件头里写着哪一样在多远的格式（TIFF、ELF、压缩包）。
    /// 越过末尾是 error.end_of_stream，还在原来的地方
    @also_called("set_position", "seek_to", "jump_to", "set_pos")
    pub fn seek(self: *BytesReader, n: usize) !void {
        if (n > self.bytes.len) return error.end_of_stream;
        self.pos = n;
    }

    @also_called("read_byte", "read_u8", "get_u8", "take_byte")
    pub fn byte(self: *BytesReader) !u8 {
        return (try self.take(1))[0];
    }

    /// 看一眼下一个，不读走；读完了是 null
    @also_called("peek_byte")
    pub fn peek(self: *const BytesReader) ?u8 {
        return if (self.at_end()) null else self.bytes[self.pos];
    }

    /// 一个整数、浮点数：r.int(u32, .big)、r.int(u24, .little)、r.int(f32, .little)
    @also_called(
        "read_int", "take_int", "get_int", "read_u16", "read_u32", "read_u64", "read_i16", "read_i32", "read_i64",
        "read_f32",
        "read_f64", "get_u16", "get_u32", "get_u64", "read_uint16", "read_uint32", "read_uint64"
    )
    pub fn int(self: *BytesReader, T: type, order: mem.Endian) !T { // order 运行时才知道也行（TIFF、pcap 写在文件头里）
        return mem.read_ordered(T, try self.take(#bits(T) / 8), order);
    }

    /// 一个定长的值，按 order 的字节序：文件头整个读成一个结构体（字段一个挨一个，没有补齐，见 mem.wire_size），数组也行：
    /// const head = try r.value(Header, .little);
    @also_called("read_struct", "take_struct", "read_value", "read_type", "struct")
    pub fn value(self: *BytesReader, T: type, order: mem.Endian) !T {
        return mem.read_ordered(T, try self.take(comptime mem.wire_size(T)), order);
    }

    /// N 个字节，拷成一个数组：r.array(20)
    @also_called("read_array", "take_array", "read_bytes_fixed")
    pub fn array(self: *BytesReader, comptime N: usize) ![N]u8 {
        return (try self.take(N))[0..N].*;
    }

    /// 无符号的 LEB128（protobuf 的 varint、DWARF、WASM）
    @also_called("read_varint", "varint", "read_uleb128", "read_leb128", "uvarint", "read_uvarint")
    pub fn uleb(self: *BytesReader) !u64 {
        const start = self.pos;
        return leb128.decode_unsigned(self.bytes, &self.pos) ?? return self.bad_leb(start);
    }

    @also_called("read_sleb128", "read_ileb128")
    pub fn sleb(self: *BytesReader) !i64 {
        const start = self.pos;
        return leb128.decode_signed(self.bytes, &self.pos) ?? return self.bad_leb(start);
    }

    // 数没读成：停在原处；读到头了还没完的是不够，别的是太大
    fn bad_leb(self: *BytesReader, start: usize) anyerror {
        defer self.pos = start;
        return if (self.at_end()) error.end_of_stream else error.bad_number;
    }

    /// 到 end 为止的一段（不带它），读过它：r.until(' ')；后面没有它了是 error.end_of_stream
    @also_called("read_until", "take_until", "read_to")
    pub fn until(self: *BytesReader, end: u8) ![]const u8 {
        const n = self.bytes[self.pos..].index_of_byte(end) ?? return error.end_of_stream;
        defer self.pos += 1;
        return self.take(n);
    }

    /// 带 0 结尾的串
    @also_called("read_cstr", "read_cstring", "read_null_terminated")
    pub fn cstr(self: *BytesReader) ![]const u8 {
        return self.until(0);
    }

    /// 跳到 alignment 的倍数（从这段的开头数起）
    @also_called("align", "align_to")
    pub fn pad(self: *BytesReader, alignment: usize) !void {
        const over = self.pos % alignment;
        if (over != 0) try self.skip(alignment - over);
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
@also_called(
    "MemoryWriter", "ByteWriter", "SliceWriter", "BufferWriter", "StringWriter", "BinaryWriter", "ByteBuilder",
    "AllocatingWriter", "ByteArrayOutputStream", "Allocating"
)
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
    @releases
    pub fn to_owned_slice(self: *BytesWriter) []u8 {
        return self.list.to_owned_slice(self.a);
    }

    // 清空，留着内存再用
    pub fn clear(self: *BytesWriter) void {
        self.list.clear();
    }

    /// 写好了的（还归它管，再写就可能搬走）
    @also_called("written", "get_written", "bytes", "buffer", "slice", "as_slice", "view", "to_slice", "get_value")
    pub fn data(self: *const BytesWriter) []u8 {
        return self.list.items;
    }

    pub fn len(self: *const BytesWriter) usize {
        return self.list.items.len;
    }

    pub fn pos(self: *const BytesWriter) u32 {
        return self.list.items.len as u32;
    }

    @also_called("write_byte", "put_byte", "push", "u8", "write_u8", "push_byte")
    pub fn byte(self: *BytesWriter, v: u8) void {
        self.list.push(self.a, v);
    }

    @also_called("append", "append_slice", "write_bytes", "put_bytes", "extend", "push_slice", "put_slice")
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

    @also_called("write_int", "put_int", "write_u16", "write_u32", "write_u64", "put_u16", "put_u32", "put_u64")
    pub fn int(self: *BytesWriter, T: type, v: T, order: mem.Endian) void {
        if (order == .little) self.list.append_int(self.a, T, v, .little) else self.list.append_int(self.a, T, v, .big);
    }

    /// 整个写一个结构体、数组，按 order 的字节序（字段一个挨一个，没有补齐）：BytesReader.value 的反面
    @also_called("write_struct", "put_struct", "write_value", "write_type", "struct")
    pub fn value(self: *BytesWriter, T: type, v: T, order: mem.Endian) void {
        var room: [mem.wire_size(T)]u8 = undefined;
        mem.write_ordered(T, &room, v, order);
        self.add(&room);
    }

    /// 无符号的 LEB128（protobuf 的 varint、DWARF、WASM）
    @also_called("write_varint", "varint", "put_varint", "write_uleb128", "write_leb128", "uvarint", "put_uvarint")
    pub fn uleb(self: *BytesWriter, v: u64) void {
        var buf: leb128.Buffer = undefined;
        self.add(buf[0..leb128.encode_unsigned(&buf, v)]);
    }

    @also_called("write_sleb128", "write_ileb128")
    pub fn sleb(self: *BytesWriter, v: i64) void {
        var buf: leb128.Buffer = undefined;
        self.add(buf[0..leb128.encode_signed(&buf, v)]);
    }

    /// 回填：at 处的 T（小端）。长度、校验先写 0 占着，后面写完了再填
    @also_called("patch", "patch_int", "backfill", "overwrite", "put_at", "write_at", "set_int")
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

test "BytesReader.seek：往前往后跳，正好到末尾行，越过的是错误、还在原来的地方" {
    var r = BytesReader.init("abcdef");
    try r.seek(4);
    try #expect(try r.byte() == 'e');
    try r.seek(1);
    try #expect((try r.take(2)) == "bc");
    try #expect_error(error.end_of_stream, r.seek(7));
    try #expect(r.pos == 3);
    try r.seek(6);
    try #expect(r.at_end());
}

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

test "BytesReader：和 BytesWriter 写的对得上；不够的不读走" {
    var r = BytesReader.init("\x01\x02\x03\x04\x00\x00\x00\x00abc\x00\x80\x01\x7f\x01\x02\x03rest");
    try #expect(try r.byte() == 1 and r.peek() == 2);
    try #expect(try r.int(u16, .little) == 0x0302);
    try r.pad(8);
    try #expect(try r.cstr() == "abc");
    try #expect(try r.uleb() == 128 and try r.sleb() == -1);
    try #expect(try r.int(u24, .big) == 0x010203);
    try #expect_error(error.end_of_stream, r.take(5));
    try #expect_error(error.end_of_stream, r.until(' '));
    try #expect(r.left() == 4 and (try r.array(2)) == "re"[0..2].*);
    try #expect(r.rest() == "st" and r.at_end());
    try #expect_error(error.end_of_stream, r.byte());
    try #expect_error(error.end_of_stream, r.uleb());
}

test "value：整个文件头一次读成结构体、写出去；字段挨着、按给的字节序；不够的不读走" {
    const Header = struct { magic: [4]u8, version: u16, size: u32, scale: f32 }; // 在内存里有补齐，写出去没有
    const h = Header{ .magic = "WAVE".*, .version = 0x0102, .size = 7, .scale = 1.5 };
    var w = BytesWriter.init(testing.allocator());
    defer w.deinit();
    w.value(Header, h, .big);
    w.value([3]u16, .{ 1, 2, 3 }, .little);
    try #expect(w.len() == 14 + 6 and w.data()[0..8].eql("WAVE\x01\x02\x00\x00"));
    var r = BytesReader.init(w.data());
    const back = try r.value(Header, .big);
    try #expect(back.magic == h.magic and back.version == h.version and back.size == 7 and back.scale == 1.5);
    try #expect(try r.value([3]u16, .little) == [_]u16{ 1, 2, 3 });
    var short = BytesReader.init(w.data()[0..10]);
    try #expect_error(error.end_of_stream, short.value(Header, .big));
    try #expect(short.left() == 10);
}
