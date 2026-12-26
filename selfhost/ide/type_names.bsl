//*
一个推出来的类型，在某个文件里该怎么写（重构要把它写进源码；报错、悬停里的名字是给人看的，不管能不能这么写）。

    type_here(an, a, unit, t)      // []const ast.Node、mem.Allocator、List(Pair(u8))、Fn(u32) !void

具名的类型照这个文件看得到的名字写：自己声明的、import 进来的（包括改过名的）、同文件夹别的文件的、auto import 的，再不行经 import 的模块
（ast.Node）。看不到的、匿名的、写在函数里的是 null——调用的人别拿它写进源码。
*//

import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import basalt.syntax.ast;
import basalt.front.checker.{Checker, Symbol, no_unit};
import basalt.front.types;
import basalt.front.types.{Named, Type};
import .analysis.{Analysis};

pub fn type_here(an: *const Analysis, a: mem.Allocator, unit: u32, t: *Type) ?[]const u8 {
    if (unit as usize >= an.w.mods.len) return null;
    const x = Names{ .mods = an.w.mods, .m = &an.w.mods[unit], .a };
    return x.write(t);
}

const Names = struct {
    mods: []Checker, m: *const Checker, a: mem.Allocator,

    fn write(self: *const Names, t: *Type) ?[]const u8 {
        const a = self.a;
        if (t.distinct_name) |d| return self.called(t, last_part(d.display));
        switch (t.data) {
            .pointer => |p| {
                const to = self.write(p.elem) ?? return null;
                const star = if (p.zero_end) "[*:0]" else if (p.many) "[*]" else "*";
                return fmt.alloc_print(
                    a, $"{star}{if (p.is_const) "const " else ""}{if (p.is_volatile) "volatile " else ""}{to}"
                );
            },
            .slice => |s| return fmt.alloc_print(
                a,
                $"{if (s.zero_end) "[:0]" else "[]"}{if (s.is_const) "const " else ""}{self.write(s.elem) ?? return null}"
            ),
            .array => |x| return fmt.alloc_print(a, $"[{x.len}]{self.write(x.elem) ?? return null}"),
            .optional => |e| return fmt.alloc_print(a, $"?{self.write(e) ?? return null}"),
            .error_union => |u| return fmt.alloc_print(a, $"!{self.write(u.payload) ?? return null}"),
            .closure => |sig| return self.write_fn("Fn", &sig.data.function),
            .function => |f| return self.write_fn("fn ", &f),
            .struct_, .enum_, .union_ => {
                const nd = t.named().!;
                if (nd.ctor) |c| return self.instance(self.called(t, c.name) ?? return null, nd, c.params);
                if (nd.maker) |f| return self.instance(self.called(t, f.name) ?? return null, nd, f.params);
                if (nd.outer) |o| {
                    const outer = self.write(o) ?? return null;
                    return fmt.alloc_print(a, $"{outer}.{last_part(nd.display)}");
                }
                return self.called(t, last_part(nd.display));
            },
            .interface_ => |i| return self.called(t, last_part(i.display)),
            .void_, .noreturn, .bool_, .int, .float, .decimal, .error_set => return types.type_name(a, t),
            .vector, .fixed => return types.type_name(a, t),
            else => return null, // 字面量的类型、编译期才有的、GPU 的资源
        }
    }

    fn write_fn(self: *const Names, word: []const u8, f: *const types.FnInfo) ?[]const u8 {
        var out = List(u8).init(self.a);
        out.append_slice(word);
        out.push('(');
        for p, i in f.params, [0..) {
            if (i != 0) out.append_slice(", ");
            out.append_slice(self.write(p) ?? return null);
        }
        out.append_slice(") ");
        out.append_slice(self.write(f.ret) ?? return null);
        return out.to_owned_slice();
    }

    // List(u8)：名字后面接上实参；有一个写不出来就是 null
    fn instance(self: *const Names, name: []const u8, nd: *const Named, params: []const ast.Param) ?[]const u8 {
        const env = nd.env ?? return null;
        var out = List(u8).init(self.a);
        out.append_slice(name);
        out.push('(');
        for p, i in params, [0..) {
            if (i != 0) out.append_slice(", ");
            const v = env.get(p.name) ?? return null;
            switch (v) {
                .ty => |t| out.append_slice(self.write(t) ?? return null),
                .int => |x| out.append_slice(
                    if (x.ty.data == .int) fmt.alloc_print(self.a, $"{x.v}") else return null
                ),
                .bool_ => |b| out.append_slice(if (b) "true" else "false"),
                else => return null,
            }
        }
        out.push(')');
        return out.to_owned_slice();
    }

    // 这个文件里指着 t（泛型的实例看构造它的那个声明）的名字；short 是它自己的名字
    fn called(self: *const Names, t: *Type, short: []const u8) ?[]const u8 {
        for *s in self.m.symbols.items { if (is_it(s, t)) return s.name; } // 自己声明的、import 进来的
        if (!self.m.syms.contains(short)) { // 自己有同名的别的东西时，下面这两样看不到
            for k in self.m.src().siblings.items { // 同文件夹别的文件 pub 的
                if (self.exported(k, short)) |s| { if (is_it(s, t)) return short; }
            }
            for k in self.m.src().index_chain.items {
                const m = &self.mods[k];
                const s = &m.symbols.items[m.auto_syms.get(short) ?? continue];
                if (is_it(s, t)) return short;
            }
        }
        for *s in self.m.symbols.items { // ast.Node
            if (s.kind != .module or s.unit == no_unit) continue;
            if (self.exported(s.unit, short)) |x| {
                if (is_it(x, t)) return fmt.alloc_print(self.a, $"{s.name}.{short}");
            }
        }
        return null;
    }

    fn exported(self: *const Names, unit: u32, name: []const u8) ?*const Symbol {
        if (unit as usize >= self.mods.len) return null;
        const m = &self.mods[unit];
        const s = &m.symbols.items[m.syms.get(name) ?? return null];
        return if (s.is_pub) s else null;
    }
};

// 名字指的是不是 t（只看解析过的：没解析过的肯定没人拿它造过 t）
fn is_it(s0: *const Symbol, t: *Type) bool {
    const s = if (s0.kind == .alias) s0.target ?? return false else s0;
    if (s.kind == .type) return s.state == .done and s.ty != null and s.ty == t;
    const nd = t.named() ?? return false;
    const d = s.decl ?? return false;
    switch (d.data) {
        .var_decl => |v| return s.kind == .ctor and nd.ctor != null and v == nd.ctor,
        .fn_decl => |f| return s.kind == .fn_ and nd.maker != null and f == nd.maker,
        else => return false,
    }
}

// geo.Outer.Inner(u8) → Inner
fn last_part(display: []const u8) []const u8 {
    const head = if (display.index_of_byte('(')) |i| display[0..i] else display;
    var from: usize = 0;
    for ch, i in head, [0..) { if (ch == '.') from = i + 1; }
    return head[from..];
}

// ---------------------------------------------------------------- 测试

import std.core.testing;
import .queries.{Fixture, inlay_hints};

test "类型在一个文件里怎么写：经 import 的模块、改过名的、同文件夹的、泛型和类型函数的实例、套着的、函数类型；看不到的、匿名的写不出来" {
    const geo =
        \\pub const Point = struct { x: i32 = 0, pub const Kind = enum { near, far }; };
        \\pub const Hidden = struct { n: u32 = 0 };
        \\pub fn Pair(T: type) type {
        \\    return struct { a: T, b: T };
        \\}
        \\pub fn point() Point { return .{}; }
        \\pub fn hidden() Hidden { return .{}; }
        \\pub fn kind() ?Point.Kind { return null; }
        \\pub fn pairs() []const Pair(Point) { return &.{}; }
    ;
    const beside = "pub const Near = struct { n: u8 = 0 };\npub fn near() *const Near { return &nearest; }\nconst nearest = Near{ .n = 1 };\n";
    const app =
        \\import std.core.mem;
        \\import std.core.collections.{List as Rows};
        \\import .lib.geo;
        \\import .lib.geo.{Point as Spot, hidden as deep};
        \\import .beside.{near};
        \\
        \\pub fn main() void {
        \\    const a = mem.c_allocator();
        \\    const spot = geo.point();
        \\    const kind = geo.kind();
        \\    const pairs = geo.pairs();
        \\    var rows = Rows(*const Spot).init(a);
        \\    defer rows.deinit();
        \\    const first = rows.items;
        \\    const close = near();
        \\    const f = |n: u32| => n + 1;
        \\    const both = .{ spot, 1 as u8 };
        \\    const unseen = deep();
        \\    _ = .{ kind, pairs, first, close, f(1), both, unseen };
        \\}
    ;
    const files = [_][2][]const u8{
        .{ "package.jsonc", "{ \"name\": \"app\" }" },
        .{ "lib/geo.bsl", geo },
        .{ "beside.bsl", beside },
        .{ "app.bsl", app }
    };
    var f = try Fixture.init(testing.allocator(), "type-names", files[0..], "app.bsl");
    defer f.deinit();
    const al = f.arena.allocator();
    const an = f.an;
    const u = f.unit("app.bsl");
    try #expect(an.loaded and an.w.errors == 0);
    var got = List(u8).init(al);
    defer got.deinit();
    for h in inlay_hints(an, al, u, 0, app.len as u32, .utf8) {
        if (h.kind != .type_) continue;
        got.append_slice(if (h.text_edits) |e| e[0].new_text else ": -");
        got.push('\n');
    }
    try #expect(got.items ==
        \\: mem.Allocator
        \\: Spot
        \\: ?Spot.Kind
        \\: []const geo.Pair(Spot)
        \\: Rows(*const Spot)
        \\: []*const Spot
        \\: *const Near
        \\: Fn(u32) u32
        \\: -
        \\: geo.Hidden
        \\
    );
}
