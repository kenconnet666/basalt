// 函数级 BIR。编号只在本函数内有效，类型借用检查器已经驻留的类型。
// 所有列表由调用方的函数级 arena 一次释放。图中没有 LLVM 对象，也不以打印结果传递语义。
import std.core.mem;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.types.{Type};
import ..sema.checker.{Span};

// 持久化结果的命名空间。更改 BIR 语义或降低规则时递增，诊断文本变动不需要修改。
pub const cache_version: u32 = 1;

pub const Id = usize;
// 直接调用保留检查器解析出的具体实例。间接调用的目标本身是 SSA 值，必须先于实参求值。
pub const Target = union(enum) { direct: *hir.Function, indirect: Id };
pub const Call = struct { target: Target, sig: *Type, args: []const Id };
pub const Add = enum { plain, wrap, sat, checked };
pub const Sum = struct { op: Add, lhs: Id, rhs: Id };
pub const Compare = struct { op: hir.CmpOp, lhs: Id, rhs: Id };
// 记录源变量的位置变化，供调试器使用。计算仍只读 SSA 值。
pub const Bind = struct { local: *hir.Local, value: Id, initial: bool, calls: bool = false };
pub const Op = union(enum) {
    param,
    int: i512,
    bool_: bool,
    layout: hir.SizeOf,
    add: Sum,
    invert: Id,
    fn_ref: *hir.Function,
    call: Call,
    cmp: Compare,
    bind: Bind,
};
pub const Value = struct { ty: *Type, span: Span, op: Op };
pub const Edge = struct { target: Id, args: []const Id = &.{} };
pub const Branch = struct { cond: Id, yes: Edge, no: Edge };
pub const Term = union(enum) { open, jump: Edge, branch: Branch, ret: Id };

pub const Block = struct {
    params: List(Id) = .{},
    body: List(Id) = .{},
    end: Term = .open,
    span: Span = .{},
};

pub const Function = struct {
    a: mem.Allocator,
    name: []const u8,
    args: []const *Type,
    ret: *Type,
    blocks: List(Block) = .{},
    values: List(Value) = .{},

    pub fn block(self: *Function) Id {
        const id = self.blocks.items.len;
        self.blocks.push(self.a, .{}).!;
        return id;
    }

    pub fn put(self: *Function, bb: Id, ty: *Type, span: Span, op: Op) Id {
        const id = self.values.items.len;
        self.values.push(self.a, .{ .ty, .span, .op }).!;
        const b = &self.blocks.items[bb];
        if (op == .param) b.params.push(self.a, id).! else b.body.push(self.a, id).!;
        return id;
    }

    pub fn finish(self: *Function, bb: Id, span: Span, end: Term) void {
        self.blocks.items[bb].span = span;
        self.blocks.items[bb].end = end;
    }
};

pub fn integer(t: *Type) bool {
    return t.data == .int and t.data.int.bits >= (if (t.data.int.is_signed) 2 else 1) and t.data.int.bits <= 64;
}

pub fn callback(t: *Type) ?*Type {
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .function) return t.data.pointer.elem;
    return null;
}

pub fn callable(sig: *Type) bool {
    if (sig.data != .function or !scalar(sig.data.function.ret)) return false;
    for (sig.data.function.params) |p| if (!scalar(p)) return false;
    return true;
}

pub fn scalar(t: *Type) bool {
    return integer(t) or t.data == .bool_ or callback(t) != null;
}

pub fn result(t: *Type) bool {
    return scalar(t) or (t.data == .optional and integer(t.data.optional));
}
