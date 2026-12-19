// 向量拆成分量（自己的后端用；同 LLVM 的类型合法化把向量拆成标量）：向量的运算——逐分量的算术、比较、转换、数值内建、
// #splat、#shuffle、#select、#bitmask、#reduce_*、矩阵的转置——改写成按分量的标量运算：分量用 array_item 取、算完用 array 拼回向量。
// 结果还用原来的编号（别处的引用不用改），新的值追加在后面、插在它前面。向量的值照旧是内存里的聚合（分量按元素的大小排，
// 同 LLVM 那边的内存布局），调用、块参数、读写内存都不用管；拆不了的（#load / #store、gather、矩阵乘……）留着，选指令时退回 LLVM。
// 只在有向量运算的函数上复制一份改（退回 LLVM 时还用原来的）
import std.core.mem;
import std.core.collections.{RawList};
import basalt.bir.ir;
import basalt.front.hir;
import basalt.front.types.{Type};

// 有向量运算时给出改好的副本，没有给 null。native 说后端直接算的（x64 的 vector.bsl）不拆
pub fn run(a: mem.Allocator, f0: *const ir.Function, native: Fn(ir.Id) bool) ?*const ir.Function {
    if (!has_vector_ops(f0, native)) return null;
    const f = mem.create(a, ir.Function);
    f.* = f0.*;
    f.values = f0.values.clone(a);
    f.blocks = f0.blocks.clone(a);
    const index_t = mem.create(a, Type);
    index_t.* = .{ .data = .{ .int = .{ .bits = 64, .is_signed = false, .is_size = true } } };
    var p = Pass{ .a, .f, .index_t };
    for *b in f.blocks.items {
        const old = b.body.items;
        p.body = .{};
        for k in [0..p.indices.len) { p.indices[k] = null; }
        for id in old {
            p.at = id;
            if (!native(id)) p.rewrite(id);
            p.body.push(a, id);
        }
        b.body = p.body;
    }
    return f;
}

fn is_vector(t: *Type) bool {
    return t.data == .vector;
}

fn has_vector_ops(f: *const ir.Function, native: Fn(ir.Id) bool) bool {
    for v, id in f.values.items, [0..) {
        if (native(id as ir.Id)) continue;
        switch (v.op) {
            .binary, .unary, .numeric, .resize, .enum_cast, .int_to_float, .float_to_int_sat, .float_resize, .bool_to_int, .array_vector => if (is_vector(v.ty)) return true,
            .cmp => |c| if (is_vector(f.values.items[c.lhs].ty)) return true,
            .intrinsic => |c| switch (c.op) {
                .splat, .shuffle, .select, .bitmask, .transpose, .reduce_add, .reduce_mul, .reduce_min, .reduce_max, .reduce_and, .reduce_or, .reduce_xor => return true,
                else => {},
            },
            else => {},
        }
    }
    return false;
}

const Pass = struct {
    a: mem.Allocator,
    f: *ir.Function,
    index_t: *Type,
    body: RawList(ir.Id) = .{},
    at: ir.Id = 0, // 正在改的那条（新的值抄它的位置、作用域、浮点模式）
    indices: [64]?ir.Id = undefined, // 这个块里建过的下标常量（前面建的在后面都能用；每个块开头清空）

    fn ty(self: *const Pass, id: ir.Id) *Type {
        return self.f.values.items[id].ty;
    }

    // 追加一个值，插在正在改的那条前面
    fn emit(self: *Pass, t: *Type, op: ir.Op) ir.Id {
        const like = self.f.values.items[self.at];
        const id = self.f.values.items.len;
        self.f.values.push(self.a, .{ .ty = t, .span = like.span, .op, .scope = like.scope, .fast = like.fast });
        self.body.push(self.a, id);
        return id;
    }

    fn index(self: *Pass, i: u32) ir.Id {
        if (i < self.indices.len) {
            if (self.indices[i]) |k| return k;
        }
        const k = self.emit(self.index_t, .{ .int = i });
        if (i < self.indices.len) self.indices[i] = k;
        return k;
    }

    // 向量 x 的第 i 个分量：拼出来的（改写过的、向量的字面量）直接拿，别的按下标取
    fn lane(self: *Pass, x: ir.Id, i: u32) ir.Id {
        const v = self.f.values.items[x];
        if (v.op == .array) return v.op.array[i];
        return self.emit(v.ty.data.vector.elem, .{ .array_item = .{ .base = x, .index = self.index(i), .checked = false } });
    }

    // 操作数是向量就取分量，标量（移位量、#rotl 的位数这些）原样
    fn lane_or(self: *Pass, x: ir.Id, i: u32) ir.Id {
        return if (is_vector(self.ty(x))) self.lane(x, i) else x;
    }

    fn set(self: *Pass, id: ir.Id, op: ir.Op) void {
        self.f.values.items[id].op = op;
    }

    fn rewrite(self: *Pass, id: ir.Id) void {
        const v = self.f.values.items[id];
        const out = v.ty;
        switch (v.op) {
            .array_vector => |x| if (is_vector(out) or is_vector(self.ty(x))) self.set(id, .{ .bit_cast = x }), // 内存里的样子一样
            .binary => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .binary = .{ .op = x.op, .lhs = s.lane(x.lhs, i), .rhs = s.lane_or(x.rhs, i), .checked = x.checked } })),
            .unary => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .unary = .{ .op = x.op, .operand = s.lane(x.operand, i) } })),
            .cmp => |x| if (is_vector(self.ty(x.lhs))) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .cmp = .{ .op = x.op, .lhs = s.lane(x.lhs, i), .rhs = s.lane(x.rhs, i) } })),
            .numeric => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .numeric = .{ .op = x.op, .args = s.lane_args(x.args, i) } })),
            .resize => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .resize = .{ .value = s.lane(x.value, i), .checked = x.checked } })),
            .enum_cast => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .enum_cast = .{ .value = s.lane(x.value, i), .checked = x.checked } })),
            .int_to_float => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .int_to_float = s.lane(x, i) })),
            .float_to_int_sat => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .float_to_int_sat = s.lane(x, i) })),
            .float_resize => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .float_resize = s.lane(x, i) })),
            .bool_to_int => |x| if (is_vector(out)) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .bool_to_int = s.lane(x, i) })),
            .intrinsic => |c| self.intrinsic(id, c),
            else => {},
        }
    }

    fn elem(self: *const Pass, id: ir.Id) *Type {
        return self.ty(id).data.vector.elem;
    }

    fn lane_args(self: *Pass, args: []const ir.Id, i: u32) []const ir.Id {
        const out = mem.alloc(self.a, ir.Id, args.len);
        for x, k in args, [0..) { out[k] = self.lane_or(x, i); }
        return out;
    }

    // 结果是向量：每个分量按 make 算，再拼起来
    fn lanes(self: *Pass, id: ir.Id, make: Fn(*Pass, u32) ir.Id) void {
        const n = self.ty(id).data.vector.len;
        const parts = mem.alloc(self.a, ir.Id, n);
        for i in [0..n) { parts[i] = make(self, i as u32); }
        self.set(id, .{ .array = parts });
    }

    fn intrinsic(self: *Pass, id: ir.Id, c: ir.Intrinsic) void {
        switch (c.op) {
            .splat => self.lanes(id, |_, _| => c.args[0]),
            .shuffle => { // 掩码里小于第一个的长度的取第一个，别的取第二个
                const first = self.ty(c.args[0]).data.vector.len;
                self.lanes(id, |s, i| => if (c.mask[i] < first) s.lane(c.args[0], c.mask[i]) else s.lane(c.args[1], c.mask[i] - first));
            },
            .transpose => { // R × C → C × R：结果的第 r * C + c 个取原来的第 c * R + r 个（列主序，同 intrinsics.vector_op）
                const mt = self.ty(c.args[0]).data.vector;
                const cols = mt.len / mt.rows;
                self.lanes(id, |s, i| => s.lane(c.args[0], (i % cols) * mt.rows + i / cols));
            },
            .select => if (is_vector(self.ty(c.args[0]))) self.lanes(id, |s, i| => s.emit(s.elem(id), .{ .intrinsic = .{ .op = .select, .args = s.lane_args(c.args, i), .consts = c.consts } })),
            .bitmask => { // 第 i 个分量是第 i 位：bool 转成结果的整数、左移 i 位、或起来
                const out = self.ty(id);
                const n = self.ty(c.args[0]).data.vector.len;
                var acc = self.emit(out, .{ .bool_to_int = self.lane(c.args[0], 0) });
                for i in [1..n) {
                    const bit = self.emit(out, .{ .bool_to_int = self.lane(c.args[0], i as u32) });
                    const shifted = self.emit(out, .{ .binary = .{ .op = .shl, .lhs = bit, .rhs = self.emit(out, .{ .int = i }) } });
                    acc = self.emit(out, .{ .binary = .{ .op = .bor, .lhs = acc, .rhs = shifted } });
                }
                self.set(id, .{ .ref = acc });
            },
            .reduce_add, .reduce_mul, .reduce_min, .reduce_max, .reduce_and, .reduce_or, .reduce_xor => self.reduce(id, c),
            else => {},
        }
    }

    // #reduce_*：整数的加、乘回绕；浮点的加、乘照 LLVM 展开可重排的归约（长度是 2 的幂时一半一半地加：第 j 个加上第 j + n/2 个，
    // 不然从左往右），结果才一样；min / max 同 #min（numeric）
    fn reduce(self: *Pass, id: ir.Id, c: ir.Intrinsic) void {
        const vt = self.ty(c.args[0]).data.vector;
        const et = vt.elem;
        const n = vt.len;
        const fl = et.data == .float;
        var xs = mem.alloc(self.a, ir.Id, n);
        for i in [0..n) { xs[i] = self.lane(c.args[0], i as u32); }
        var m = n;
        if (n & (n - 1) == 0) {
            while (m > 1) {
                m /= 2;
                for j in [0..m) { xs[j] = self.combine(c.op, et, fl, xs[j], xs[j + m]); }
            }
        } else {
            for j in [1..n) { xs[0] = self.combine(c.op, et, fl, xs[0], xs[j]); }
        }
        self.set(id, .{ .ref = xs[0] });
    }

    fn combine(self: *Pass, op: hir.Intr, et: *Type, fl: bool, x: ir.Id, y: ir.Id) ir.Id {
        const bin: ?hir.BinOp = switch (op) {
            .reduce_add => if (fl) .add else .add_wrap,
            .reduce_mul => if (fl) .mul else .mul_wrap,
            .reduce_and => .band,
            .reduce_or => .bor,
            .reduce_xor => .bxor,
            else => null,
        };
        if (bin) |b| return self.emit(et, .{ .binary = .{ .op = b, .lhs = x, .rhs = y } });
        const args = mem.alloc(self.a, ir.Id, 2);
        args[0] = x;
        args[1] = y;
        return self.emit(et, .{ .numeric = .{ .op = if (op == .reduce_min) .min else .max, .args = args } });
    }
};
