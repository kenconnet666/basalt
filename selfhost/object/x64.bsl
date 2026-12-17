// x64 的帧布局。先保存隐藏返回地址和参数，再接正文；COFF 和 ELF 直接使用实际指令偏移。
// 调用者负责正文中的指令选择、跳转和局部变量分配。临时缓冲随一次写出的 arena 释放。
import std.core.mem;
import std.diag.{CoroHeader};
import std.core.collections.{ArenaList};
import std.diag.sym.frame.{Block, Scopes};

import .schema;
import .abi;
pub const Error = schema.Error;
pub const Type = schema.Type;

pub const Inlinee = struct { file: u32 = 0, name: []const u8, line: u32, result: Type, params: []const Type };
pub const Call = struct { offset: u32, symbol: u32, stack: u32 = 0, top: u32 = 0 };
pub const Line = struct { offset: u32, line: u32 };
// [rbp - slot]。参数按签名顺序排在最前面，起点由保存指令决定。其余位置相对正文，右端不含。
pub const Local = struct {
    name: []const u8,
    ty: Type = .i32,
    slot: u32,
    param: bool = false,
    start: u32 = 0,
    end: ?u32 = null,
    scope: u32 = 0,

    pub fn storage(self: Local, types: []const schema.Layout) Error!schema.Size {
        const size = try self.ty.layout(types);
        if (self.slot < size.bytes or self.slot > max_stack or self.slot % size.alignment != 0) return error.invalid_object;
        return size;
    }

    pub fn load_rax(self: Local, out: *Bytes) Error!void {
        if (self.ty == .composite) return error.invalid_object;
        const size = try self.storage(&.{});
        try abi.load(out, 0, 5, -(self.slot as i32), size.bytes, self.ty.signed());
    }
};

// 两种 ABI 都按 4 KiB 页探测。写出阶段限制单帧 1 MiB，进程或线程的可用栈由宿主决定。
const page: u32 = 4096;
pub const max_stack: u32 = 1024 * 1024;
pub const Range = struct { begin: u32, end: u32 };
pub const Frame = struct {
    code: []const u8,
    stack: u32,
    alloc_end: u8,
    fp_end: u8, // 帧指针生效处，Linux 的探测循环在此之后
    prologue: u8,
    epilogue_at: u32,
    body_at: u32,
    ranges: []const Range,
    blocks: []const Block,
    params: u16,
    types: []const schema.Layout,

    pub fn size(self: *const Frame) u32 {
        return self.code.len as u32;
    }
};

// 恢复函数的真实参数是帧指针和模式。源程序的变量通过保存的帧指针间接访问，
// field.start 和 states 按正文中的位置计，states 的下标就是帧头里的状态号。
pub const Saved = struct { name: []const u8, ty: Type, offset: u32, start: u32, param: bool = false };
pub const Coroutine = struct {
    bytes: u32,
    fields: []const Saved,
    states: []const u32,

    fn validate(self: Coroutine, f: *const Function, types: []const schema.Layout) Error!void {
        if (f.locals.len < 2 or f.locals[0].scope != 0 or f.locals[1].scope != 0 or !f.locals[0].param or f.locals[0].ty != .u64 or !f.locals[1].param or f.locals[1].ty != .u32 or
            f.result == .composite or f.result_local != null) return error.invalid_object;
        if (f.locals.len > 2 and f.locals[2].scope == 0 and f.locals[2].param) return error.invalid_object;
        if (self.states.len == 0 or self.states[0] != 0 or self.bytes % 16 != 0 or self.bytes < #size_of(CoroHeader)) return error.invalid_object;
        var row: usize = 0;
        for off, i in self.states, [0..) {
            if (off >= f.body.len or (i != 0 and self.states[i - 1] >= off)) return error.invalid_object;
            while (row < f.lines.len and f.lines[row].offset < off) row += 1;
            if (row == f.lines.len or f.lines[row].offset != off) return error.invalid_object;
        }
        var end: u32 = (#size_of(CoroHeader) as u32) + 8; // 帧头之后先放 u64 的让出值
        for field in self.fields {
            const size = try field.ty.layout(types);
            if (!schema.valid_name(field.name) or field.offset < end or field.offset > self.bytes or field.offset % size.alignment != 0 or
                size.bytes > self.bytes - field.offset or field.start >= f.body.len or (field.param and field.start != 0)) return error.invalid_object;
            end = field.offset + size.bytes;
        }
    }
};

pub const Function = struct {
    name: []const u8,
    source: []const u8,
    other_sources: []const []const u8 = &.{}, // 文件 0 是 source，其他文件从 1 开始
    line: u32,
    result: Type = .i32,
    coroutine: ?Coroutine = null,
    result_local: ?u32 = null, // 聚合从指定的活动帧槽返回；标量按约定留在 rax
    types: []const schema.Definition = &.{},
    body: []const u8,
    imports: []const []const u8 = &.{},
    calls: []const Call = &.{},
    lines: []const Line,
    locals: []const Local = &.{},
    inlinees: []const Inlinee = &.{},
    blocks: []const Block = &.{}, // 块的边界相对正文，布局后统一移到函数坐标

    fn validate(self: *const Function, types: []const schema.Layout, extent: u32, occupied: []u16) Error!void {
        if (self.result == .composite) {
            _ = try self.result.layout(types);
            const idx = self.result_local orelse return error.invalid_object;
            if (idx >= self.locals.len or self.types[self.result.composite] == .array) return error.invalid_object;
            const src = self.locals[idx];
            if (src.ty != .composite or src.ty.composite != self.result.composite or src.scope != 0 or self.live_end(src, extent) != extent) return error.invalid_object;
        } else if (self.result_local != null) return error.invalid_object;
        if (!schema.valid_name(self.name) or !schema.valid_name(self.source) or extent == 0 or extent > 65535) return error.invalid_object;
        if (self.line == 0 or self.line > 0xffffff or self.lines.len == 0 or self.lines[0].offset != 0 or self.imports.len > 65535) return error.invalid_object;
        for row, i in self.lines, [0..) {
            if (row.line == 0 or row.line > 0xffffff or row.offset >= extent) return error.invalid_object;
            if (i != 0 and row.offset <= self.lines[i - 1].offset) return error.invalid_object;
        }
        // 按字节记录最后占用位置，避免把同一槽的不同宽度误判为互不相交。
        for *last in occupied { last.* = 0; }
        var local_seen = false;
        _ = Scopes.init(self.blocks, self.body.len) catch return error.invalid_object;
        for path in self.other_sources { if (!schema.valid_name(path)) return error.invalid_object; }
        for origin in self.inlinees {
            if (origin.file > self.other_sources.len) return error.invalid_object;
            if (!schema.valid_name(origin.name) or origin.line == 0 or origin.line > 0xffffff or origin.params.len > 16382) return error.invalid_object;
            _ = try origin.result.layout(types);
            for ty in origin.params { _ = try ty.layout(types); }
        }
        var row: usize = 0;
        for block in self.blocks {
            const site = block.site orelse continue;
            if (site.origin >= self.inlinees.len or site.call_line > 0xffffff) return error.invalid_object;
            while (row < self.lines.len and self.lines[row].offset < block.begin) row += 1;
            if (row == self.lines.len or self.lines[row].offset != block.begin) return error.invalid_object;
        }
        var scope: u32 = 0;
        var param_index: usize = 0;
        var params: []const Type = &.{};
        for v in self.locals {
            const size = try v.storage(types);
            if (v.param and v.ty == .composite and self.types[v.ty.composite] == .array) return error.invalid_object;
            if (v.scope < scope or v.scope > self.blocks.len) return error.invalid_object;
            if (scope != v.scope) {
                if (param_index != params.len) return error.invalid_object;
                // 中间可以有不含变量的词法块，但不能漏掉内联函数签名要求的形参。
                for skipped in self.blocks[scope .. v.scope - 1] {
                    if (skipped.site) |site| if (self.inlinees[site.origin].params.len != 0) return error.invalid_object;
                }
                scope = v.scope;
                local_seen = false;
                param_index = 0;
                params = if (self.blocks[scope - 1].site) |site| self.inlinees[site.origin].params else &.{};
            }
            const end = self.live_end(v, extent);
            if (scope != 0) {
                const block = self.blocks[scope - 1];
                if (v.start < block.begin or end > block.end) return error.invalid_object;
            }
            if (!schema.valid_name(v.name)) return error.invalid_object;
            if (v.start >= end or end > extent) return error.invalid_object;
            if (v.param) {
                if (local_seen or v.start != (if (scope == 0) 0 else self.blocks[scope - 1].begin as u32)) return error.invalid_object;
                if (scope != 0) {
                    if (param_index >= params.len) return error.invalid_object;
                    const ty = params[param_index];
                    if (#tag_name(ty) != #tag_name(v.ty) or (ty == .composite and ty.composite != v.ty.composite)) return error.invalid_object;
                    param_index += 1;
                }
            } else local_seen = true;
            for *last in occupied[v.slot - size.bytes .. v.slot] {
                if (last.* > v.start) return error.invalid_object;
                last.* = end as u16;
            }
        }
        if (scope != self.blocks.len or param_index != params.len) return error.invalid_object;
        for name in self.imports { if (!schema.valid_name(name) or name == self.name) return error.invalid_object; }
        var end: u32 = 0;
        for call in self.calls {
            if (call.stack > max_stack or call.top > max_stack) return error.invalid_object;
            const at = call.offset;
            if (at < end or at >= self.body.len or self.body.len - at < 5 or call.symbol >= self.imports.len) return error.invalid_object;
            if (self.body[at] != 0xe8 or mem.read(u32, self.body.ptr + (at as usize) + 1, .little) != 0) return error.invalid_object;
            end = at + 5;
        }
    }

    fn live_end(self: *const Function, v: Local, extent: u32) u32 {
        if (v.end) |end| return end;
        if (v.scope != 0) return self.blocks[v.scope - 1].end as u32;
        return extent;
    }

    pub fn layout(self: *const Function, arena: *mem.Arena, windows: bool) Error!Frame {
        const types = try schema.resolve(arena, self.types);
        if (self.body.len > 65535) return error.invalid_object;
        // CodeView 每个变量、块和两处过程记录各有一对节重定位，COFF 普通节计数是 16 位。
        var records = self.locals.len + self.blocks.len;
        if (self.coroutine) |co| {
            try co.validate(self, types);
            records += co.fields.len + co.states.len;
        }
        if (windows and records > 32765) return error.invalid_object;
        var out = Bytes.init(arena);
        var top: u32 = 1;
        for v in self.locals { top = #max(top, v.slot); }
        var space: u32 = if (windows) 32 else 0;
        for call in self.calls {
            top = #max(top, call.top);
            space = #max(space, call.stack);
        }
        if (top > max_stack or space > max_stack) return error.invalid_object;
        const size = try self.result.layout(types);
        var cursor = abi.Cursor.init(windows, size.bytes);
        var hidden: ?u32 = null;
        if (cursor.hidden != null) {
            top = (mem.align_forward(top, 8) as u32) + 8;
            hidden = top;
        }
        const n = mem.align_forward(top + space, 16) as u32;
        if (n > max_stack) return error.invalid_object;
        // 返回槽和类型先核实，再生成返回值搬运。变量在这段指令中仍可见。
        var result_code = Bytes.init(arena);
        if (self.result_local) |idx| {
            if (idx >= self.locals.len or size.bytes > max_stack) return error.invalid_object;
            try abi.send_result(&result_code, self.locals[idx].slot, size.bytes, hidden);
        }
        const extent = (self.body.len as u32) + result_code.pos();
        try self.validate(types, extent, try mem.alloc(arena.allocator(), u16, top));
        try out.byte(0x55); // push rbp
        const early_fp = !windows and n >= page;
        if (early_fp) (try out.add(&.{ 0x48, 0x89, 0xe5 })); // mov rbp, rsp
        var fp_end = out.pos() as u8;
        if (n >= page) (try probe_stack(&out, n, windows)) else try adjust_stack(&out, n, false);
        const alloc_end = out.pos() as u8;
        if (!early_fp) {
            if (n <= 127) {
                try out.add(&.{ 0x48, 0x8d, 0x6c, 0x24, n as u8 });
            } else {
                try out.add(&.{ 0x48, 0x8d, 0xac, 0x24 });
                try out.dword(n);
            }
            fp_end = out.pos() as u8;
        }
        const prologue = out.pos() as u8;
        if (cursor.hidden) |reg| (try abi.save_hidden(&out, reg, hidden.!));
        const ranges = try mem.alloc(arena.allocator(), Range, self.locals.len);
        var params: u16 = 0;
        for v, i in self.locals, [0..) {
            if (!v.param or v.scope != 0) break;
            const loc = cursor.next((try v.ty.layout(types)).bytes);
            try abi.receive(&out, loc, v.slot);
            ranges[i].begin = out.pos();
            params += 1;
        }
        const body_at = out.pos();
        if (body_at + extent > 65535) return error.invalid_object;
        for v, i in self.locals, [0..) {
            if (!v.param or v.scope != 0) ranges[i].begin = body_at + v.start;
            ranges[i].end = body_at + self.live_end(v, extent);
        }
        const blocks = try mem.dupe(arena.allocator(), Block, self.blocks);
        for *block in blocks {
            block.begin += body_at;
            block.end += body_at;
        }
        try out.add(self.body);
        try out.add(result_code.data());
        const epilogue_at = out.pos();
        try adjust_stack(&out, n, true);
        try out.add(&.{ 0x5d, 0xc3 }); // pop rbp；ret
        if (out.pos() > 65535) return error.invalid_object;
        return .{ .code = out.data(), .stack = n, .alloc_end, .fp_end, .prologue, .epilogue_at, .body_at, .ranges, .blocks, .params, .types };
    }
};

// Windows 先用易失寄存器 r11 向下读，每页都触发一次必要的栈增长，最后一次性改变 rsp。
// Linux 在循环前固定 rbp，逐页移动 rsp 并访问新栈顶。两边的参数寄存器都保持原值。
fn probe_stack(out: *Bytes, n: u32, windows: bool) Error!void {
    const rest = n % page;
    if (windows) (try out.add(&.{ 0x49, 0x89, 0xe3 })); // mov r11, rsp
    try out.add(&.{ 0x48, 0x8d, 0x84, 0x24 }); // lea rax, [rsp - 完整页数 * 4096]
    try out.dword(#bit_cast(u32, -((n - rest) as i32)));
    const loop = out.pos();
    if (windows) {
        try out.add(&.{ 0x49, 0x81, 0xeb }); // sub r11, 4096
        try out.dword(page);
        try out.add(&.{ 0x41, 0x85, 0x03 }); // test [r11], eax
        try out.add(&.{ 0x49, 0x39, 0xc3 }); // cmp r11, rax
    } else {
        try adjust_stack(out, page, false);
        try out.add(&.{ 0x85, 0x04, 0x24 }); // test [rsp], eax
        try out.add(&.{ 0x48, 0x39, 0xc4 }); // cmp rsp, rax
    }
    try out.jne_back(loop);
    if (windows) {
        if (rest != 0) {
            try out.add(&.{ 0x41, 0x85, 0x83 }); // test [r11 - rest], eax
            try out.dword(#bit_cast(u32, -(rest as i32)));
        }
        try adjust_stack(out, n, false);
    } else if (rest != 0) {
        try adjust_stack(out, rest, false);
        try out.add(&.{ 0x85, 0x04, 0x24 });
    }
}

fn adjust_stack(out: *Bytes, n: u32, release: bool) Error!void {
    try out.add(&.{ 0x48, if (n <= 127) 0x83 else 0x81, if (release) 0xc4 else 0xec });
    if (n <= 127) (try out.byte(n as u8)) else try out.dword(n);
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
        for _ in [0..n) { (try self.byte(0)); }
    }

    pub fn pad(self: *Bytes, alignment: u32) Error!void {
        while (self.pos() % alignment != 0) (try self.byte(0));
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

    pub fn jne_back(self: *Bytes, target: u32) Error!void {
        const here = self.pos();
        if (target > here or here - target > 126) return error.invalid_object;
        try self.add(&.{ 0x75, (254 - (here - target)) as u8 });
    }

    pub fn set32(self: *Bytes, at: u32, v: u32) void {
        mem.write(u32, self.data()[at .. at + 4].ptr, v, .little);
    }
};
