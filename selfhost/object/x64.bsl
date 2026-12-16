// x64 整数函数的帧布局。先保存参数，再接正文；COFF 和 ELF 直接使用实际指令偏移。
// 调用者负责正文中的指令选择、跳转和局部变量分配。临时缓冲随一次写出的 arena 释放。
import std.core.mem;
import std.core.collections.{ArenaList};
import std.diag.sym.frame.{Block, Scopes};

pub const Error = error{ out_of_memory, invalid_object };
pub const Integer = enum {
    i8, u8, i16, u16, i32, u32, i64, u64,

    pub fn width(self: Integer) u8 {
        return switch (self) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .i32, .u32 => 4,
            .i64, .u64 => 8,
        };
    }

    pub fn signed(self: Integer) bool {
        return switch (self) {
            .i8, .i16, .i32, .i64 => true,
            else => false,
        };
    }
};

pub const Call = struct { offset: u32, symbol: u32 };
pub const Line = struct { offset: u32, line: u32 };
// [rbp - slot]。参数按签名顺序排在最前面，起点由保存指令决定。其余位置相对正文，右端不含。
pub const Local = struct {
    name: []const u8,
    ty: Integer = .i32,
    slot: u8,
    param: bool = false,
    start: u32 = 0,
    end: ?u32 = null,
    scope: u32 = 0,

    // 从帧槽读整数到 rax。窄值按类型扩展，写 eax 会自动清零高 32 位。
    pub fn load_rax(self: Local, out: *Bytes) Error!void {
        if (self.slot < self.ty.width() or self.slot > max_slot) return error.invalid_object;
        switch (self.ty) {
            .i8 => try out.add(&.{ 0x48, 0x0f, 0xbe }),
            .u8 => try out.add(&.{ 0x0f, 0xb6 }),
            .i16 => try out.add(&.{ 0x48, 0x0f, 0xbf }),
            .u16 => try out.add(&.{ 0x0f, 0xb7 }),
            .i32 => try out.add(&.{ 0x48, 0x63 }),
            .u32 => try out.byte(0x8b),
            .i64, .u64 => try out.add(&.{ 0x48, 0x8b }),
        }
        try out.add(&.{ 0x45, (0 as u8) -% self.slot });
    }
};

pub const prologue: u32 = 10;
pub const epilogue: u32 = 6;
// sub rsp, imm8 只接受正的有符号字节；留出 Win64 的 32 字节调用区，向下按 16 对齐。
const max_slot = 80;
pub const Range = struct { begin: u32, end: u32 };
pub const Frame = struct {
    code: []const u8,
    stack: u8,
    body_at: u32,
    ranges: []const Range,
    blocks: []const Block,
    params: u16,

    pub fn size(self: *const Frame) u32 {
        return self.code.len as u32;
    }
};

pub const Function = struct {
    name: []const u8,
    source: []const u8,
    line: u32,
    result: Integer = .i32,
    body: []const u8,
    imports: []const []const u8 = &.{},
    calls: []const Call = &.{},
    lines: []const Line,
    locals: []const Local = &.{},
    blocks: []const Block = &.{}, // 块的边界相对正文，布局后统一移到函数坐标

    pub fn validate(self: *const Function) Error!void {
        if (!valid_name(self.name) or !valid_name(self.source) or self.body.len == 0 or self.body.len > 65535 - prologue - epilogue) return error.invalid_object;
        if (self.line == 0 or self.line > 0xffffff or self.lines.len == 0 or self.lines[0].offset != 0 or self.imports.len > 65535) return error.invalid_object;
        for (self.lines, 0..) |row, i| {
            if (row.line == 0 or row.line > 0xffffff or row.offset >= self.body.len) return error.invalid_object;
            if (i != 0 and row.offset <= self.lines[i - 1].offset) return error.invalid_object;
        }
        // 按字节记录最后占用位置，避免把同一槽的不同宽度误判为互不相交。
        var occupied = #zero([max_slot]u32);
        var local_seen = false;
        _ = Scopes.init(self.blocks, self.body.len) catch return error.invalid_object;
        var scope: u32 = 0;
        for (self.locals) |v| {
            const width = v.ty.width();
            if (v.scope < scope or v.scope > self.blocks.len or (v.param and v.scope != 0)) return error.invalid_object;
            scope = v.scope;
            const end = self.live_end(v);
            if (scope != 0) {
                const block = self.blocks[scope - 1];
                if (v.start < block.begin or end > block.end) return error.invalid_object;
            }
            if (!valid_name(v.name) or v.slot < width or v.slot > max_slot or v.slot % width != 0) return error.invalid_object;
            if (v.start >= end or end > self.body.len or (v.param and (local_seen or v.start != 0))) return error.invalid_object;
            if (!v.param) local_seen = true;
            for (occupied[v.slot - width .. v.slot]) |*last| {
                if (last.* > v.start) return error.invalid_object;
                last.* = end;
            }
        }
        if (scope != self.blocks.len) return error.invalid_object;
        for (self.imports) |name| if (!valid_name(name) or name == self.name) return error.invalid_object;
        var end: u32 = 0;
        for (self.calls) |call| {
            const at = call.offset;
            if (at < end or at >= self.body.len or self.body.len - at < 5 or call.symbol >= self.imports.len) return error.invalid_object;
            if (self.body[at] != 0xe8 or mem.read(u32, self.body.ptr + (at as usize) + 1, .little) != 0) return error.invalid_object;
            end = at + 5;
        }
    }

    fn live_end(self: *const Function, v: Local) u32 {
        if (v.end) |end| return end;
        if (v.scope != 0) return self.blocks[v.scope - 1].end as u32;
        return self.body.len as u32;
    }

    pub fn layout(self: *const Function, arena: *mem.Arena, windows: bool) Error!Frame {
        try self.validate();
        // CodeView 每个变量、块和两处过程记录各有一对节重定位，COFF 普通节计数是 16 位。
        if (windows and self.locals.len + self.blocks.len > 32765) return error.invalid_object;
        var out = Bytes.init(arena);
        var top: u8 = 1;
        for (self.locals) |v| top = #max(top, v.slot);
        const n: u8 = ((top + 15) & 0xf0) + (if (windows) 32 else 0);
        try out.add(&.{ 0x55, 0x48, 0x83, 0xec, n, 0x48, 0x8d, 0x6c, 0x24, n });
        const ranges = try mem.alloc(arena.allocator(), Range, self.locals.len);
        var params: u16 = 0;
        for (self.locals, 0..) |v, i| {
            if (!v.param) break;
            try save_argument(&out, windows, i, v);
            ranges[i].begin = out.pos();
            params += 1;
        }
        const body_at = out.pos();
        if (body_at + self.body.len + epilogue > 65535) return error.invalid_object;
        for (self.locals, 0..) |v, i| {
            if (!v.param) ranges[i].begin = body_at + v.start;
            ranges[i].end = body_at + self.live_end(v);
        }
        const blocks = try mem.dupe(arena.allocator(), Block, self.blocks);
        for (blocks) |*block| {
            block.begin += body_at;
            block.end += body_at;
        }
        try out.add(self.body);
        try out.add(&.{ 0x48, 0x83, 0xc4, n, 0x5d, 0xc3 });
        return .{ .code = out.data(), .stack = n, .body_at, .ranges, .blocks, .params };
    }
};

fn save_argument(out: *Bytes, windows: bool, index: usize, v: Local) Error!void {
    const win = [_]u8{ 1, 2, 8, 9 }; // rcx、rdx、r8、r9
    const sysv = [_]u8{ 7, 6, 2, 1, 8, 9 }; // rdi、rsi、rdx、rcx、r8、r9
    const regs = if (windows) win[0..] else sysv[0..];
    var reg: u8 = 0;
    if (index < regs.len) {
        reg = regs[index];
    } else {
        // 返回地址和旧 rbp 共 16 字节。其后在 Win64 还要越过四个寄存器的保留槽。
        const disp = 16 + (if (windows) index else index - regs.len) * 8;
        if (disp <= 127) {
            try out.add(&.{ 0x48, 0x8b, 0x45, disp as u8 });
        } else {
            try out.add(&.{ 0x48, 0x8b, 0x85 });
            try out.dword(disp as u32);
        }
    }
    const width = v.ty.width();
    if (width == 2) try out.byte(0x66);
    // sil / dil 的低字节也要求 REX；缺失时取到的是高字节寄存器。
    if (width == 8 or reg >= 8 or (width == 1 and reg >= 4)) {
        const rex: u8 = 0x40 | (if (width == 8) 8 else 0) | (if (reg >= 8) 4 else 0);
        try out.byte(rex);
    }
    try out.add(&.{ if (width == 1) 0x88 else 0x89, 0x45 | ((reg & 7) << 3), (0 as u8) -% v.slot });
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
