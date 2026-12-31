//*
每条路都先调到自己的函数（S129）：一调就一直调下去，栈用完为止（Rust 的 unconditional_recursion、clang 的 -Winfinite-recursion）。
多半是包一层的方法把里面那句也写成了自己：fn css(c: *Cx, s: Style) Sx { return c.css(s); }，operator== 里又写 a == b。

照执行的先后走一遍：先碰到调自己的就是它；先离开了（return、try 往上交、break、不返回的调用）的不算；分支要每一支都是。
*//

import .hir;
import .body.{Body, warn};

// 一段代码走下来：先调到自己了、先离开了、走到末尾
const Goes = enum { calls, leaves, on };

const Walk = struct {
    me: *const hir.Function,
    found: ?*const hir.Expr = null, // 头一处调自己

    fn expr(self: *Walk, e: *hir.Expr) Goes {
        switch (e.data) {
            .logical => |x| { // 右边不一定算
                const first = self.expr(x.lhs);
                return if (first != .on) first else if (self.expr(x.rhs) == .leaves) .leaves else .on;
            },
            .if_expr => |x| {
                const first = self.expr(x.cond);
                return if (first != .on) first else both(self.expr(x.then), self.expr(x.otherwise));
            },
            .stmt_expr => |x| {
                const first = self.block(x.body);
                return if (first != .on) first else if (x.value) |v| self.expr(v) else .on;
            },
            .call => |x| {
                for a in x.args { const r = self.expr(a); if (r != .on) return r; }
                if (x.callee == self.me) {
                    if (self.found == null) self.found = e;
                    return .calls;
                }
                return if (e.ty.data == .noreturn) .leaves else .on;
            },
            else => {
                var out = Goes.on;
                hir.each_child(e, |c| => { if (out == .on) out = self.expr(c); });
                return if (out == .on and e.ty.data == .noreturn) .leaves else out;
            }
        }
    }

    fn block(self: *Walk, b: *hir.Block) Goes {
        for s in b.stmts.items { const r = self.stmt(s); if (r != .on) return r; }
        return .on;
    }

    fn stmt(self: *Walk, s: *hir.Stmt) Goes {
        switch (s.data) {
            .block => |x| return self.block(x),
            .if_ => |x| {
                const first = self.expr(x.cond);
                if (first != .on) return first;
                return both(self.stmt(x.then), if (x.otherwise) |o| self.stmt(o) else .on);
            },
            .switch_ => |x| {
                const first = self.expr(x.subject);
                if (first != .on) return first;
                if (x.labeled != null) return .leaves; // 跳来跳去的：不猜
                var all: ?Goes = null;
                for *c in x.cases { if (c.body) |arm| all = joined(all, self.stmt(arm)); }
                if (x.otherwise) |o| all = joined(all, self.stmt(o));
                return all ?? .on;
            },
            .while_ => |x| {
                if (x.once) return if (x.body) |arm| (if (self.stmt(arm) == .calls) .calls else .leaves) else .on;
                if (x.cond) |c| { const r = self.expr(c); if (r != .on) return r; } else return .leaves; // while (true)：不猜它停不停
                return if (x.body != null and self.stmt(x.body) != .on) .leaves else .on; // 一圈也不走的时候接着往下
            },
            .return_ => |x| {
                const first = if (x.value) |v| self.expr(v) else .on;
                return if (first == .calls) .calls else .leaves;
            },
            .break_, .continue_, .unreachable_ => return .leaves,
            .scope_exit, .err_trace => return .on,
            else => {
                var out = Goes.on;
                hir.each_part(s, |e| => { if (out == .on) out = self.expr(e); }, |x| => {
                    if (out == .on) out = self.stmt(x);
                });
                return out;
            }
        }
    }
};

// 两支：都调自己才是；有一支离开了就说不准
fn both(a: Goes, b: Goes) Goes {
    return if (a == b) a else if (a == .leaves or b == .leaves) .leaves else .on;
}

fn joined(a: ?Goes, b: Goes) Goes {
    return if (a) |x| both(x, b) else b;
}

pub fn endless_call(b: *Body, func: *hir.Function) void {
    const body = func.body ?? return;
    const name = func.decl.name;
    const text = b.x.c.span_text(b.at((func.decl.body ?? return).span));
    if (!name.starts_with("operator") and !text.contains(name)) return; // 体里连名字都没有：绝大多数函数到这里就完了
    var w = Walk{ .me = func };
    if (w.block(body) != .calls) return;
    const at = w.found.!.span;
    warn(
        b, "S129", .{ .begin = at.begin, .end = at.end },
        $"'{name}' always calls itself here, before anything else can end it: it goes on until the stack runs out"
    );
}
