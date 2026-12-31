//*
f.ip += self.wide(f) 这样的（S124）：先读 f.ip，再调右边；右边的函数自己也改了 f.ip，那次改动被后面的写回盖掉——一声不吭地丢了。
求值从左到右是定好的（同 Java、C#；C 里干脆没说先后），所以不改意思，只在看得准时警告：右边调的函数（和它往下调的）
经同一个指针改了同一个字段。改哪些字段要看函数体，都查完了再对。
*//

import std.core.collections.{Set};
import std.core.fmt;
import .hir;
import .types;

// e 是从哪个局部变量来的（f、&f、f.*、f.inner）；exact 是它自己（或者它指着的那个），不是里面的一部分。经下标、调用来的说不准
const Root = struct { local: *const hir.Local, exact: bool };

fn root_of(e: *const hir.Expr) ?Root {
    return switch (e.data) {
        .local => |l| .{ .local = l, .exact = true },
        .deref, .addr_of => |x| root_of(x),
        .cast => |c| root_of(c.value),
        .field => |f| .{ .local = (root_of(f.base) ?? return null).local, .exact = false },
        else => null,
    };
}

// 结构体 e（或者 e 指着的）的类型
fn struct_of(e: *const hir.Expr) *types.Type {
    return if (e.ty.data is .pointer p) p.elem else e.ty;
}

const Search = struct {
    w: *World,
    of: *types.Type, // 哪个结构体的
    index: u32, // 第几个字段
    seen: Set(.{ *const hir.Function, usize }) = .{},
    who: ?*const hir.Function = null, // 找到了：改它的函数

    // 调用 c 里改不改：lhs 是左边那个字段的结构体。实参里给了它自己，或者装着它的那个（self 装着 self.f）
    fn through(self: *Search, c: *const hir.Call, on: Root) bool {
        for a, i in c.args, [0..) {
            const r = root_of(a) ?? continue;
            if (r.local != on.local or !reaches(a.ty) or !r.exact) continue;
            if (self.writes(c.callee, i, on.exact)) return true;
        }
        return false;
    }

    // 函数 f 经第 k 个参数改不改那个字段；exact 时参数就是那个结构体，不然是装着它的
    fn writes(self: *Search, f: *const hir.Function, k: usize, exact: bool) bool {
        if (k >= f.params.len or self.seen.len() > 200) return false;
        if (!self.seen.put(self.w.a, .{ f, k })) return false;
        const body = f.body ?? return false;
        for s in body.stmts.items { if (self.stmt(s, f, f.params[k], exact)) return true; }
        return false;
    }

    fn stmt(self: *Search, s: *const hir.Stmt, f: *const hir.Function, p: *const hir.Local, exact: bool) bool {
        const lhs: ?*hir.Expr = switch (s.data) {
            .assign => |x| x.lhs, .compound_assign => |x| x.lhs, else => null
        };
        if (lhs) |e| if (e.data is .field x and x.index == self.index and struct_of(x.base) == self.of) {
            if (root_of(x.base)) |r| if (r.local == p and (r.exact or !exact)) {
                self.who = f;
                return true;
            };
        };
        var found = false;
        hir.each_part(
            s, |e| => { if (!found) found = self.expr(e, f, p, exact); },
            |x| => { if (!found) found = self.stmt(x, f, p, exact); }
        );
        return found;
    }

    fn expr(self: *Search, e: *hir.Expr, f: *const hir.Function, p: *const hir.Local, exact: bool) bool {
        if (e.data is .call c) {
            for a, i in c.args, [0..) {
                const r = root_of(a) ?? continue;
                if (r.local != p or !reaches(a.ty) or (!r.exact and exact)) continue;
                if (self.writes(c.callee, i, exact or struct_of(a) == self.of)) return true;
            }
        }
        if (e.data is .stmt_expr x) for s in x.body.stmts.items { if (self.stmt(s, f, p, exact)) return true; }
        var found = false;
        hir.each_child(e, |c| => { if (!found) found = self.expr(c, f, p, exact); });
        return found;
    }
};

// 交过去的是能改的指针
fn reaches(t: *const types.Type) bool {
    return t.data is .pointer p and !p.is_const;
}

/// x.f += …：右边有调用、又把 x 交了过去的先记下
pub fn note_add(b: *Body, lhs: *hir.Expr, rhs: *hir.Expr) void {
    if (lhs.data != .field or b.x.c.external()) return;
    const root = root_of(lhs.data.field.base) ?? return;
    var calls = false;
    each_call(rhs, |c| => { for a in c.args { if (root_of(a)) |r| if (r.local == root.local) calls = true; } });
    if (calls) b.x.c.w.stale_adds.push(b.x.c.w.a, .{ .lhs, .rhs });
}

fn each_call(e: *hir.Expr, f: Fn(*const hir.Call) void) void {
    if (e.data is .call c) f(&c);
    hir.each_child(e, |x| => each_call(x, f));
}

/// 都查完了：真改了的报
pub fn check_lost_writes(w: *World) void {
    var told: Set(.{ u32, u32 }) = .{}; // 泛型的每个实例都记了一条
    defer told.deinit(w.a);
    for x in w.stale_adds.items {
        const at = x.lhs.span;
        const field = x.lhs.data.field;
        const of = struct_of(field.base);
        if (of.data != .struct_ or told.contains(.{ at.unit, at.begin })) continue;
        const root = root_of(field.base).!;
        var by: ?*const hir.Function = null;
        each_call(x.rhs, |c| => {
            if (by != null) return;
            var s = Search{ .w, .of, .index = field.index };
            defer s.seen.deinit(w.a);
            if (s.through(c, root)) by = s.who;
        });
        const f = by ?? continue;
        told.put(w.a, .{ at.unit, at.begin });
        const c = &w.mods[at.unit];
        const shown = c.span_text(at);
        c.warn(
            "S124", at,
            fmt.alloc_print(
                w.a,
                $"'{shown}' is read before the right side runs, and '{f.decl.name}' in it changes '{of.data.struct_.fields.items[field.index as usize].name}' too: that change is lost; put the call in a const first, then add it"
            )
        );
    }
}
