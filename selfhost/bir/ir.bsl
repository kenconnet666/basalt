// 函数级 BIR。编号只在本函数内有效，类型借用检查器已经驻留的类型。
// 所有列表由调用方的函数级 arena 一次释放。图中没有 LLVM 对象，也不以打印结果传递语义。
import std.core.mem;
import std.core.collections.{List};
import ..sema.hir;
import ..sema.types.{Type};
import ..sema.checker.{Span};

pub const Id = usize;
pub const Add = enum { plain, wrap, sat, checked };
pub const Sum = struct { op: Add, lhs: Id, rhs: Id };
pub const Compare = struct { op: hir.CmpOp, lhs: Id, rhs: Id };
// 记录源变量的位置变化，供调试器使用。计算仍只读 SSA 值。
pub const Bind = struct { local: *hir.Local, value: Id, initial: bool };
pub const Op = union(enum) {
    param,
    int: i512,
    bool_: bool,
    add: Sum,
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
    return t.data == .int and t.data.int.bits > 0 and t.data.int.bits <= 64;
}

pub fn scalar(t: *Type) bool {
    return integer(t) or t.data == .bool_;
}

pub fn result(t: *Type) bool {
    return scalar(t) or (t.data == .optional and integer(t.data.optional));
}
