//*
输入输出的接口（docs/std.md 第 3.3 节；拆包以后只剩不碰系统的，std.md 第 0.3 节）：Writer / Reader 接口和错误，
带缓冲的在 buffered.bsl，读写内存的在 bytes.bsl；插值字符串 $"…" 交给 w.print 贴进来展开（syntax.md 第 15 节）。
标准输出 / 错误 / 输入、print、文件、网络、进程这些在 std.io（它转出这里的接口：用户代码只 import std.io）。
*//

import std.core.fmt;
import std.core.mem;

pub import .buffered.{Buffered, BufferedWriter, BufferedReader};
pub import .bytes.{BytesReader, BytesWriter, FixedWriter, ListWriter, Sink};

// write_failed / read_failed：底下的读写出错；end_of_stream：要读满时先读完了；too_large：比说好的多；no_space：写进固定的缓冲放不下；
// out_of_memory：写进要分配的地方（ListWriter）要不到内存

// 能往里写字节的东西：有这个方法的类型都算（按结构满足），&x as Writer 转成接口值
pub const Writer = interface {
    // 全写进去
    fn write(self: *Self, bytes: []const u8) !void;

    // 自己缓冲着的都推出去（一路推到底：包着别的 Writer 的也让里面的 flush）；没有缓冲的不用写。
    // 交互的协议（LSP、MCP）每条消息写完调它：标准输出接到管道时 C 的 stdio 整块缓冲，不推对面就一直等
    fn flush(self: *Self) !void {
        _ = self;
    }

    // w.print($"…")：插值字符串展开成一串写入（贴进调用处）
    pub fn print(self: *const Self, s: fmt.Interp) !void {
        return #write(self.*, s);
    }

    /// 只写一个字节：w.write_byte('\n')
    @also_called("put_char", "putc", "write_char", "write_u8")
    pub fn write_byte(self: *Self, c: u8) !void {
        const one = [1]u8{c};
        return self.write(&one);
    }

    /// 一个数、一个结构体按 order 写出去，字段一个挨一个（mem.wire_size）：文件格式、协议的头。try w.write_value(n as u16, .big)
    @also_called("write_int", "write_struct", "write_u16", "write_u32", "write_u64", "write_le", "write_be", "put_int")
    pub fn write_value(self: *Self, v: $T, comptime order: mem.Endian) !void {
        var buf: [mem.wire_size(T)]u8 = undefined;
        mem.write(T, &buf, v, order);
        return self.write(&buf);
    }
};

// 能从里面读字节的东西：有这个方法的类型都算，&x as Reader 转成接口值
pub const Reader = interface {
    // 读进 buf，返回读了几个；0 是读完了（buf 不空时）。读到的可能比 buf 少
    fn read(self: *Self, buf: []u8) !usize;

    // 读满 buf；没读满就完了是 error.end_of_stream
    pub fn read_exact(self: *Self, buf: []u8) !void {
        var got: usize = 0;
        while (got < buf.len) {
            const n = try self.read(buf[got..]);
            if (n == 0) return error.end_of_stream;
            got += n;
        }
    }

    /// 一直读到完，从 a 分配：const text = try io.stdin().read_all(a); defer mem.free(a, text);
    /// 多过 limit 个字节是 error.too_large（来的是多少自己管不着的，写上）
    @also_called("read_to_end", "read_to_string", "read_to_end_alloc", "readall", "slurp", "read_alloc")
    pub fn read_all(self: *Self, a: mem.Allocator, limit: usize = ~(0 as usize)) ![]u8 {
        var room = mem.alloc(a, u8, 4096);
        errdefer mem.free(a, room);
        var got: usize = 0;
        while (true) {
            if (got == room.len) room = mem.realloc(a, room, room.len * 2);
            const n = try self.read(room[got..]);
            if (n == 0) return mem.realloc(a, room, got);
            got += n;
            if (got > limit) return error.too_large;
        }
    }

    /// 读到完、都不要，返回读掉了多少（回应的正文不看也要读完，连接才能接着用）
    @also_called("discard", "discard_all", "drain", "discard_remaining", "consume", "skip_rest")
    pub fn skip_all(self: *Self) !u64 {
        var buf: [4096]u8 = undefined;
        var sum: u64 = 0;
        while (true) {
            const n = try self.read(&buf);
            if (n == 0) return sum;
            sum += n;
        }
    }

    /// Writer.write_value 的反面：const h = try r.read_value(Header, .little)。没读满是 error.end_of_stream
    @also_called("read_int", "read_struct", "read_u16", "read_u32", "read_u64", "read_le", "read_be", "get_int")
    pub fn read_value(self: *Self, T: type, comptime order: mem.Endian) !T {
        var buf: [mem.wire_size(T)]u8 = undefined;
        try self.read_exact(&buf);
        return mem.read(T, &buf, order);
    }
};

/// 从 r 读到完、一段段写进 w（不整个放进内存），返回一共几个字节：_ = try io.copy(resp.reader(), file.writer());
@also_called("pipe", "pump", "copy_all", "transfer", "stream_to")
pub fn copy(r: Reader, w: Writer) !u64 {
    var buf: [16384]u8 = undefined;
    var all: u64 = 0;
    while (true) {
        const n = try r.read(&buf);
        if (n == 0) return all;
        try w.write(buf[0..n]);
        all += n;
    }
}

test const Kind = enum(u16) { a = 1, b = 0x0203 };
test const Bits = packed struct(u16) { lo: u4, hi: u12 };
test const Head = struct {
    magic: [4]u8,
    kind: Kind,
    wide: u64,
    on: bool,
    bits: Bits,
    at: [2]f32,
    tail: struct { x: u8, y: i24 }
};

test "write_value / read_value：结构体的字段一个挨一个，按说的字节序；切片不够长的 try_int_at 是 null" {
    try #expect(mem.wire_size(Head) == 4 + 2 + 8 + 1 + 2 + 8 + 4);
    const h = Head{
        .magic = "ABCD".*,
        .kind = .b,
        .wide = 0x0102030405060708,
        .on = true,
        .bits = .{ .lo = 5, .hi = 0x123 },
        .at = .{ 1, -2.5 },
        .tail = .{ .x = 9, .y = -2 }
    };
    var buf: [64]u8 = undefined;
    var w = FixedWriter.init(&buf);
    try w.writer().write_value(h, .big);
    try #expect(w.written().starts_with("ABCD\x02\x03\x01\x02\x03\x04\x05\x06\x07\x08\x01\x12\x35\x3f\x80\0\0")
        and w.written().len == 29);
    const back = mem.read(Head, w.written(), .big);
    try #expect(back.kind == .b
        and back.wide == h.wide
        and back.on
        and back.bits.hi == 0x123
        and back.at[1] == -2.5
        and back.tail.y == -2);
    try w.writer().write_value(7 as u16, .little);
    var r = BytesReader.init(w.written()[29..]);
    try #expect((try r.reader().read_value(u16, .little)) == 7);
    const n = comptime mem.read(u32, "\x01\x02\x03\x04", .little);
    try #expect(n == 0x04030201 and mem.try_int_at(u32, "abc", 0, .little) == null);
}
