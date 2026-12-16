// CodeView 的内联标注流（S_INLINESITE）。整数按前缀长度编码，和 DWARF 的 LEB128 不同。
// 参考 LLVM SymbolRecord.h 的 BinaryAnnotationIterator、MCCodeView.cpp 的行表生成。
// 一次行号变化最多两个操作码和两个四字节操作数。调用方决定把字节拼到哪个记录。
pub const Annotation = struct {
    bytes: [10]u8 = undefined,
    len: usize = 0,

    fn byte(self: *Annotation, value: u8) void {
        self.bytes[self.len] = value;
        self.len += 1;
    }

    // 前缀标识 1、2、4 个字节，按高字节在前写入。
    fn number(self: *Annotation, value: u32) void {
        if (value < 0x80) {
            self.byte(value as u8);
            return;
        }
        if (value < 0x4000) {
            self.byte(0x80 | (value >> 8) as u8);
        } else {
            self.byte(0xc0 | (value >> 24) as u8);
            self.byte(#trunc(u8, value >> 16));
            self.byte(#trunc(u8, value >> 8));
        }
        self.byte(#trunc(u8, value));
    }

    pub fn row(advance: u32, from: u32, to: u32) ?Annotation {
        if (advance >= 0x20000000 or from > 0xffffff or to > 0xffffff) return null;
        var out = Annotation{};
        const delta = if (to >= from) (to - from) * 2 else (from - to) * 2 + 1;
        if (advance < 16 and delta < 8) {
            out.byte(11); // ChangeCodeOffsetAndLineOffset
            out.byte(((delta << 4) | advance) as u8);
        } else {
            if (delta != 0) {
                out.byte(6); // ChangeLineOffset
                out.number(delta);
            }
            out.byte(3); // ChangeCodeOffset
            out.number(advance);
        }
        return out;
    }

    pub fn finish(length: u32) ?Annotation {
        if (length == 0 or length >= 0x20000000) return null;
        var out = Annotation{};
        out.byte(4); // ChangeCodeLength
        out.number(length);
        return out;
    }
};

const Reader = struct {
    data: []const u8,
    at: usize = 0,

    fn number(self: *Reader) ?u32 {
        if (self.at == self.data.len) return null;
        const head = self.data[self.at];
        self.at += 1;
        if (head < 0x80) return head;
        if (head >= 0xe0) return null;
        const count: usize = if (head < 0xc0) 1 else 3;
        if (count > self.data.len - self.at) return null;
        var v: u32 = head & (if (count == 1) 0x3f else 0x1f);
        for byte in self.data[self.at .. self.at + count] { v = (v << 8) | byte; }
        self.at += count;
        return v;
    }
};

fn signed_delta(v: u32) i64 {
    const n = (v >> 1) as i64;
    return if ((v & 1) == 0) n else -n;
}

pub const Position = struct { file: u32, line: u32 };

// 文件编号是校验和子节中的偏移。初始行来自 DEBUG_S_INLINEELINES。
// 正向查帧与反向设断点共用左闭右开的区间。单独改行号或文件号只影响下一段。
pub const Range = struct { low: u32, high: u32, pos: Position };

pub const Ranges = struct {
    reader: Reader,
    offset: u32 = 0,
    line: i64,
    file: u32,
    active: ?Position = null,
    pending: ?Range = null,

    pub fn init(data: []const u8, initial: Position) Ranges {
        return .{ .reader = .{ .data }, .line = initial.line, .file = initial.file };
    }

    pub fn next(self: *Ranges) ?Range {
        if (self.pending) |row| {
            self.pending = null;
            return row;
        }
        const r = &self.reader;
        while (r.at < r.data.len) {
            const op = r.number() orelse return null;
            if (op == 0) break;
            const v = r.number() orelse return null;
            var length: ?u32 = null;
            var advance: u32 = 0;
            switch (op) {
                1, 3 => advance = v, // CodeOffset / ChangeCodeOffset
                4 => advance = v, // ChangeCodeLength，关闭区间后允许有空洞
                5 => {
                    self.file = v;
                    continue;
                },
                6 => {
                    self.line += signed_delta(v);
                    continue;
                },
                7, 8, 9, 10, 13 => continue, // 行尾、区间种类和列号
                11 => {
                    advance = v & 15;
                    self.line += signed_delta(v >> 4);
                },
                12 => {
                    length = v;
                    advance = r.number() orelse return null;
                },
                else => return null, // 分离代码段等不能套用当前函数的基址
            }
            const low = self.offset;
            const previous = self.active;
            self.offset = #checked_add(low, advance) orelse return null;
            if (self.line < 0 or self.line > 0xffffffff) return null;
            const pos = Position{ .file = self.file, .line = self.line as u32 };
            self.active = if (op == 4 or length != null) null else pos;
            if (length) |n| {
                const high = #checked_add(self.offset, n) orelse return null;
                if (n != 0) self.pending = .{ .low = self.offset, .high, .pos };
            }
            if (previous != null and low != self.offset) return .{ .low, .high = self.offset, .pos = previous.? };
            if (self.pending) |row| {
                self.pending = null;
                return row;
            }
        }
        return null;
    }
};

pub fn position(data: []const u8, initial: Position, pc: u32) ?Position {
    var ranges = Ranges.init(data, initial);
    while (ranges.next()) |row| {
        if (pc >= row.low and pc < row.high) return row.pos;
    }
    return null;
}

test "CodeView：内联行号变化、文件切换、空洞和截断" {
    const start = Position{ .file = 8, .line = 12 };
    const rows = "\x0b\x2a\x05\x00\x06\x05\x03\x04\x04\x02\x0b\x03\x04\x04\x00";
    #expect(position(rows, start, 9) == null) catch |err| return err;
    const first = position(rows, start, 13).?;
    #expect(first.line == 13 and first.file == 8) catch |err| return err;
    const second = position(rows, start, 14).?;
    #expect(second.line == 11 and second.file == 0) catch |err| return err;
    #expect(position(rows, start, 16) == null) catch |err| return err;
    #expect(position(rows, start, 19).?.line == 11) catch |err| return err;
    #expect(position(rows, start, 23) == null) catch |err| return err;
    #expect(position("\x0c\x80\x80\xc0\x00\x80\x00", start, 32768).?.line == 12) catch |err| return err;
    #expect(position("\x0b\x2a\x04\xc0\x01", start, 10) == null) catch |err| return err;
    #expect(position("\x03\xe0", start, 0) == null) catch |err| return err;
}

test "CodeView：标注写出和读取跨越压缩边界，拒绝溢出" {
    const start = Position{ .file = 0, .line = 12000 };
    for offset in ([_]u32{ 0, 15, 16, 127, 128, 16383, 16384, 0x1fffffff }) {
        for line in ([_]u32{ 1, 11997, 12000, 12003, 12004, 0xffffff }) {
            const change = Annotation.row(offset, start.line, line).?;
            const last = Annotation.finish(16).?;
            var data: [15]u8 = undefined;
            for v, i in change.bytes[0..change.len], [0..) { data[i] = v; }
            for v, i in last.bytes[0..last.len], [0..) { data[change.len + i] = v; }
            const stream = data[0 .. change.len + last.len];
            #expect(position(stream, start, offset).?.line == line) catch |err| return err;
            #expect(position(stream, start, offset + 16) == null) catch |err| return err;
        }
    }
    #expect(Annotation.row(0x20000000, 1, 2) == null) catch |err| return err;
    #expect(Annotation.row(0, 1, 0x1000000) == null) catch |err| return err;
    #expect(Annotation.finish(0) == null and Annotation.finish(0x20000000) == null) catch |err| return err;
}
