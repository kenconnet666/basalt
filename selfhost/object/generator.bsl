// 自研对象路径的无栈生成器。调用方提供帧和种子，恢复函数遵循 co.Gen 的
// (frame, mode) 协议。只接受直线的 u64 运算和 yield，不跳过未知的清理或控制流。
import std.core.mem;
import std.core.collections.{ArenaList, ArenaMap};
import std.core.text.{LineIndex};
import std.diag.{CoroHeader};
import ..sema.hir;
import ..sema.types;
import .x64;
import .abi;
import .lower.{Error};

const ptr_slot: u32 = 8;
const mode_slot: u32 = 12;
const promise: u32 = #size_of(CoroHeader) as u32;
const state: u32 = #offset_of(CoroHeader, "state") as u32;
const rax: u8 = 0;
const r10: u8 = 10;
const frame: u8 = 11;

fn word(ty: *types.Type) bool {
    return ty.distinct_name == null and ty.data == .int and !ty.data.int.is_signed and ty.data.int.bits == 64;
}

const Context = struct {
    code: x64.Bytes,
    fields: ArenaList(x64.Saved),
    offsets: ArenaMap(*hir.Local, u32),
    lines: ArenaList(x64.Line),
    states: ArenaList(u32),
    exits: ArenaList(u32),

    fn declare(self: *Context, local: *hir.Local) Error!u32 {
        if (!word(local.ty) or local.hidden or local.align != 0 or self.offsets.contains(local)) return error.unsupported;
        const offset = promise + 8 + (self.fields.len() as u32) * 8;
        self.fields.push(.{ .name = local.name, .ty = .u64, .param = local.is_param, .offset, .start = 0 }) catch |err| return err;
        self.offsets.put(local, offset) catch |err| return err;
        return offset;
    }

    fn address(self: *Context, x: *hir.Expr) Error!u32 {
        if (x.data != .local) return error.unsupported;
        return self.offsets.get(x.data.local) orelse return error.unsupported;
    }

    fn operand(self: *Context, x: *hir.Expr, reg: u8) Error!void {
        switch (x.data) {
            .local => abi.load(&self.code, reg, frame, (self.address(x) catch |err| return err) as i32, 8, false) catch |err| return err,
            .int => |v| {
                if (v < 0 or v > 0xffffffffffffffff) return error.unsupported;
                if (reg == rax) (self.code.add(&.{ 0x48, 0xb8 }) catch |err| return err) else self.code.add(&.{ 0x49, 0xba }) catch |err| return err;
                self.code.quad(v as u64) catch |err| return err;
            },
            else => return error.unsupported,
        }
    }

    fn binary(self: *Context, op: hir.BinOp, lhs: *hir.Expr, rhs: *hir.Expr) Error!void {
        self.operand(lhs, rax) catch |err| return err;
        self.operand(rhs, r10) catch |err| return err;
        switch (op) {
            .add_wrap => self.code.add(&.{ 0x4c, 0x01, 0xd0 }) catch |err| return err, // add rax, r10
            .sub_wrap => self.code.add(&.{ 0x4c, 0x29, 0xd0 }) catch |err| return err,
            .bxor => self.code.add(&.{ 0x4c, 0x31, 0xd0 }) catch |err| return err,
            else => return error.unsupported,
        }
    }

    fn value(self: *Context, x: *hir.Expr) Error!void {
        if (!word(x.ty) and x.data != .int) return error.unsupported;
        if (x.data == .binary) {
            const b = x.data.binary;
            self.binary(b.op, b.lhs, b.rhs) catch |err| return err;
        } else self.operand(x, rax) catch |err| return err;
    }

    fn save(self: *Context, offset: u32) Error!void {
        abi.store(&self.code, rax, frame, offset as i32, 8) catch |err| return err;
    }

    fn branch(self: *Context, opcode: []const u8) Error!u32 {
        self.code.add(opcode) catch |err| return err;
        const at = self.code.pos();
        self.code.dword(0) catch |err| return err;
        return at;
    }

    fn patch(self: *Context, at: u32) void {
        self.code.set32(at, self.code.pos() - at - 4);
    }
};

pub fn lower(arena: *mem.Arena, f: *hir.Function, source: []const u8, lines: *const LineIndex) Error!x64.Function {
    if (f.promise != null or f.has_errors or f.naked or f.variadic or f.is_extern or f.section.len != 0 or f.target_features.len != 0) return error.unsupported;
    if (!word(f.yields orelse return error.unsupported)) return error.unsupported;
    const body = (f.body orelse return error.unsupported).stmts.items;
    var yields: usize = 0;
    for stmt in body { if (stmt.data == .yield_) yields += 1; }
    if (yields == 0 or body.len > 65535 or f.params.len > 65535) return error.unsupported;
    var ctx = Context{
        .code = x64.Bytes.init(arena), .fields = arena.list(x64.Saved), .offsets = arena.map(*hir.Local, u32),
        .lines = arena.list(x64.Line), .states = arena.list(u32), .exits = arena.list(u32),
    };
    for param in f.params { _ = ctx.declare(param) catch |err| return err; }
    const name_line = lines.line_of(f.decl.name_span.begin);
    ctx.lines.push(.{ .offset = 0, .line = name_line }) catch |err| return err;
    ctx.states.push(0) catch |err| return err;
    const code = &ctx.code;
    abi.load(code, frame, 5, -(ptr_slot as i32), 8, false) catch |err| return err;
    abi.load(code, rax, 5, -(mode_slot as i32), 4, false) catch |err| return err;
    code.add(&.{ 0x85, 0xc0 }) catch |err| return err; // test eax, eax
    const destroy = ctx.branch(&.{ 0x0f, 0x85 }) catch |err| return err;
    abi.load(code, rax, frame, state as i32, 4, false) catch |err| return err;
    const jumps = mem.alloc(arena.allocator(), u32, yields + 1) catch |err| return err;
    for *target, i in jumps, [0..) {
        code.byte(0x3d) catch |err| return err; // cmp eax, state
        code.dword(i as u32) catch |err| return err;
        target.* = ctx.branch(&.{ 0x0f, 0x84 }) catch |err| return err;
    }
    code.add(&.{ 0x0f, 0x0b }) catch |err| return err; // 非法状态不能落入生成器正文
    ctx.patch(jumps[0]);
    for stmt, index in body, [0..) {
        if (stmt.span.unit != f.unit or code.pos() >= 65535) return error.unsupported;
        const offset = code.pos();
        ctx.lines.push(.{ .offset, .line = lines.line_of(stmt.span.begin) }) catch |err| return err;
        switch (stmt.data) {
            .var_ => |v| {
                ctx.value(v.init orelse return error.unsupported) catch |err| return err;
                ctx.save(ctx.declare(v.local) catch |err| return err) catch |err| return err;
                const fields = ctx.fields.items();
                fields[^1].start = code.pos();
            },
            .assign => |v| {
                ctx.value(v.rhs) catch |err| return err;
                ctx.save(ctx.address(v.lhs) catch |err| return err) catch |err| return err;
            },
            .compound_assign => |v| {
                ctx.binary(v.op, v.lhs, v.rhs) catch |err| return err;
                ctx.save(ctx.address(v.lhs) catch |err| return err) catch |err| return err;
            },
            .yield_ => |x| {
                const k = ctx.states.len();
                ctx.states.push(offset) catch |err| return err;
                ctx.value(x) catch |err| return err;
                ctx.save(promise) catch |err| return err;
                code.byte(0xb8) catch |err| return err;
                code.dword(k as u32) catch |err| return err;
                abi.store(code, rax, frame, state as i32, 4) catch |err| return err;
                ctx.exits.push(ctx.branch(&.{0xe9}) catch |err| return err) catch |err| return err;
                ctx.patch(jumps[k]);
            },
            .return_ => |ret| if (index + 1 != body.len or ret.value != null) return error.unsupported,
            else => return error.unsupported,
        }
    }
    // 正常结束仍允许销毁。提前销毁时由宿主收回存储，不能释放宿主的栈内存。
    const finished = ctx.branch(&.{0xe9}) catch |err| return err;
    ctx.patch(destroy);
    code.add(&.{ 0x31, 0xc0 }) catch |err| return err;
    ctx.save(#offset_of(CoroHeader, "destroy") as u32) catch |err| return err;
    ctx.patch(finished);
    code.add(&.{ 0x31, 0xc0 }) catch |err| return err;
    ctx.save(#offset_of(CoroHeader, "resume") as u32) catch |err| return err;
    for jump in ctx.exits.items() { ctx.patch(jump); }
    const locals = mem.alloc(arena.allocator(), x64.Local, 2) catch |err| return err;
    locals[0] = .{ .name = "frame", .ty = .u64, .param = true, .slot = ptr_slot };
    locals[1] = .{ .name = "mode", .ty = .u32, .param = true, .slot = mode_slot };
    const bytes = mem.align_forward(promise + 8 + 8 * ctx.fields.len(), 16);
    return .{ .name = f.symbol, .source, .line = name_line, .body = code.data(), .locals, .lines = ctx.lines.items(),
        .coroutine = .{ .bytes = bytes as u32, .fields = ctx.fields.items(), .states = ctx.states.items() } };
}
