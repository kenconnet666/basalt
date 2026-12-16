// 自研对象写出器的首个输入：一个 i32 → i32 函数。函数体只接收已经选好指令的字节，
// 入口、返回序列和两种平台的展开表共用下面的帧布局。所有临时缓冲随一次写出的 arena 释放。
import std.core.mem;
import std.core.collections.{ArenaList};

pub const Error = error{ out_of_memory, invalid_object };
pub const Call = struct { offset: u32, symbol: u32 }; // 正文中 E8 的偏移、外部符号下标
pub const Line = struct { offset: u32, line: u32 };
pub const Local = struct { name: []const u8, slot: u8, start: u32, param: bool = false }; // [rbp - slot]，start 是存入之后的正文偏移
pub const prologue: u32 = 10;
pub const epilogue: u32 = 6;

pub const Function = struct {
    name: []const u8,
    source: []const u8,
    body: []const u8,
    imports: []const []const u8 = &.{},
    calls: []const Call = &.{},
    lines: []const Line,
    locals: []const Local = &.{},

    pub fn size(self: *const Function) u32 {
        return prologue + (self.body.len as u32) + epilogue;
    }

    pub fn validate(self: *const Function) Error!void {
        // CodeView 的存活区间使用 16 位长度，行号占 24 位。
        if (!valid_name(self.name) or !valid_name(self.source) or self.body.len == 0 or self.body.len > 65535 - prologue - epilogue) return error.invalid_object;
        if (self.lines.len == 0 or self.lines[0].offset != 0 or self.imports.len > 65535) return error.invalid_object;
        for (self.lines, 0..) |row, i| {
            if (row.line == 0 or row.line > 0xffffff or row.offset >= self.body.len) return error.invalid_object;
            if (i != 0 and row.offset <= self.lines[i - 1].offset) return error.invalid_object;
        }
        var slots: u32 = 0;
        var param = false;
        for (self.locals) |v| {
            if (!valid_name(v.name) or v.slot == 0 or v.slot > 16 or v.slot % 4 != 0 or v.start >= self.body.len) return error.invalid_object;
            const bit = (1 as u32) << (v.slot as u5);
            if ((slots & bit) != 0 or (v.param and param)) return error.invalid_object;
            slots |= bit;
            param = param or v.param;
        }
        for (self.imports) |name| if (!valid_name(name) or name == self.name) return error.invalid_object;
        var end: u32 = 0;
        for (self.calls) |call| {
            const at = call.offset;
            if (at < end or at >= self.body.len or self.body.len - at < 5 or call.symbol >= self.imports.len) return error.invalid_object;
            if (self.body[at] != 0xe8 or mem.read(u32, self.body.ptr + (at as usize) + 1, .little) != 0) return error.invalid_object;
            end = at + 5;
        }
    }

    pub fn text(self: *const Function, arena: *mem.Arena, windows: bool) Error![]const u8 {
        try self.validate();
        var out = Bytes.init(arena);
        // push rbp；sub rsp, N；lea rbp, [rsp+N]。Windows 在局部槽下另留 32 字节调用区。
        const n = allocation(windows);
        try out.add(&.{ 0x55, 0x48, 0x83, 0xec, n, 0x48, 0x8d, 0x6c, 0x24, n });
        try out.add(self.body);
        try out.add(&.{ 0x48, 0x83, 0xc4, n, 0x5d, 0xc3 });
        return out.data();
    }
};

pub fn allocation(windows: bool) u8 {
    return if (windows) 48 else 16;
}

fn valid_name(s: []const u8) bool {
    return s.len != 0 and s.len <= 65488 and s.index_of_byte(0) == null;
}

// 统一写小端整数，不依赖宿主的结构体布局或非对齐指针。回填位置只保存下标。
pub const Bytes = struct {
    buf: ArenaList(u8),

    pub fn init(arena: *mem.Arena) Bytes {
        return .{ .buf = arena.list(u8) };
    }

    pub fn data(self: *const Bytes) []u8 {
        return self.buf.items();
    }

    pub fn pos(self: *const Bytes) u32 {
        return self.buf.len() as u32;
    }

    pub fn byte(self: *Bytes, v: u8) Error!void {
        if (self.buf.len() == 0xffffffff) return error.invalid_object;
        try self.buf.push(v);
    }

    pub fn add(self: *Bytes, s: []const u8) Error!void {
        if (s.len > 0xffffffff - self.buf.len()) return error.invalid_object;
        try self.buf.append_slice(s);
    }

    pub fn z(self: *Bytes, s: []const u8) Error!void {
        try self.add(s);
        try self.byte(0);
    }

    pub fn zeros(self: *Bytes, n: usize) Error!void {
        for (0..n) |_| try self.byte(0);
    }

    pub fn pad(self: *Bytes, alignment: u32) Error!void {
        while (self.pos() % alignment != 0) try self.byte(0);
    }

    pub fn word(self: *Bytes, v: u16) Error!void {
        var b: [2]u8 = undefined;
        mem.write(u16, &b, v, .little);
        try self.add(&b);
    }

    pub fn dword(self: *Bytes, v: u32) Error!void {
        var b: [4]u8 = undefined;
        mem.write(u32, &b, v, .little);
        try self.add(&b);
    }

    pub fn quad(self: *Bytes, v: u64) Error!void {
        var b: [8]u8 = undefined;
        mem.write(u64, &b, v, .little);
        try self.add(&b);
    }

    pub fn set32(self: *Bytes, at: u32, v: u32) void {
        mem.write(u32, self.data()[at .. at + 4].ptr, v, .little);
    }
};
