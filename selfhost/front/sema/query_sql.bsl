//*
查询写法在 SQL 数据源上（docs/query.md 第 8 节，用户 2026-12-20 定的方案 A）：数据源类型带 `Entity`、`Tree`、`param` 和 `run_query`
时，from … where … orderby … select 不展开成循环，而是把 where / orderby / select 的表达式翻成一棵平铺的节点树（Tree 的字面量，常量），
范围变量以外的子表达式（参数）按普通表达式检查，交给 `源.run_query(树, &参数们, |u| => 选的值)`。
翻不了的写法（调自己的函数、switch、闭包……）直接是编译错误。树的约定在 basalt-query 的 query/translate.bsl。

    from u in users where u.age >= min_age and u.name.starts_with("a") orderby u.name select u.name
    ⇒ users.run_query(.{ .nodes = … }, &.{ users.param(min_age) }, |u| => u.name)
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .hir;
import .code_index;

// 数据源是不是 SQL 的：类型上有 Entity 和 run_query；树是匿名字面量，按 run_query 的参数类型（Tree）转换
pub fn is_sql_source(b: *Body, t: *Type) bool {
    const nd = t.named() ?? return false;
    return type_member(b.x.c.w, t, "Entity") != null and (method_of(b.x.c.w, t, "run_query") != null or nd.generic_fns.contains("run_query")); // run_query 带 $R，是泛型方法
}

const ExtraVar = struct { name: []const u8, idx: usize, src: ?*ast.Node = null }; // src：lambda 里它的替身的源（源.rel("posts")，两层的再 .rel("comments")）
// any / count 的 lambda 参数（LSP：声明在哪、是哪个实体）
const LambdaVar = struct { name: []const u8, span: ast.Span, ty: ?*Type };
// 实体的 relations 里的一项：声明（实体所在模块里的位置）、目标实体、写法（has_many(Post)）
const Relation = struct { decl: Span, target: ?*Type, shown: []const u8, required: bool = false }; // required：一定有目标（INNER JOIN，点出来的列不可空）

// 第一个关系上固定的条件的范围变量号（再往后一个一个加）：编译期的校验不查这些号的字段（条件函数在声明时查过了）
const filter_var_base: usize = 32;

const Cx = struct {
    b: *Body,
    span: ast.Span,
    src: *ast.Node, // 数据源表达式
    entity: ?*Type = null, // 数据源的 Entity：字段名对着它查
    methods: ?*Type = null, // 数据源的 Methods：标准库的字符串方法在各方言里怎么写（同名的函数带着 @SqlFn）
    schema: ?*Type = null, // 数据源的 Schema（query.Schema(实体, 关系图)）：关系按它找；没有时读实体上的 relations
    filters: RawList(ast.InitItem) = .{}, // 用到的关系上固定的条件（Tree.rel_filters）：实体名、关系名、范围变量号、条件的节点
    filter_keys: RawList([]const u8) = .{}, // 记过的（实体名.关系名）
    remaps: RawList([2]usize) = .{}, // 序列化关系的条件时：范围变量号 [0] 写成 [1]（条件的变量用 32 起的号）
    filter_next: usize = filter_var_base, // 下一个关系条件的变量号
    join_entities: RawList(?*Type) = .{}, // join 进来的各个源的 Entity（和 vars 里第 1 个起一一对应）：o.user_id 的字段名也对着它查、登记给 LSP
    join_srcs: RawList(*ast.Node) = .{}, // 同 join_entities：第 k 个连接的源表达式（lambda 里替身的源）
    group_vars: usize = 1,
    inline_depth: u32 = 0, // 内联用户函数套了几层 // group 之前有几个范围变量（聚合的 lambda 收这么多个参数）
    group_name: ?[]const u8 = null, // group … into g 以后：g 的名字（g.key、g.count() 等翻成 group_key / agg 节点）
    group_fields: RawList([]const u8) = .{}, // 多列的键（group p by .{ .a = …, .b = … }）：各列的名字（g.key.a 按它找第几列）
    group_decl: ast.Span = .{}, // into g 里 g 写在哪（g 的用处登记给 LSP 时指过去）
    extra: RawList(ExtraVar) = .{}, // 嵌套投影的内层范围变量（下标 4 起、每项一个；不是 lambda 的参数）
    vars: RawList([]const u8) = .{}, // 范围变量（from 的那个，加上 any / count 的 lambda 参数）
    lambda_vars: RawList(LambdaVar) = .{}, // 正在翻的 any / count 的 lambda 参数（LSP 用）
    nodes: RawList(*ast.Node) = .{},
    windows: RawList(ast.InitItem) = .{}, // win.row_number(…) 这些窗口函数（Tree.windows）
    scalars: RawList(ast.InitItem) = .{}, // (from p in u.posts … select 值).first() / .at(i) 这些标量子查询（Tree.scalars）
    subs: RawList(*ast.Node) = .{}, // x in 子查询：子查询的表达式（run_query 多给一个参数 &.{ q.as_sub(), … }，in_sub 节点按下标指过来）
    params: RawList(*ast.Node) = .{},
    failed: bool = false,
    in_nested: bool = false, // 正在序列化嵌套投影的 where / orderby / select：外层的范围变量不在那条子查询里
    nested_self: []const u8 = "", // 那条嵌套投影自己的范围变量
    nested_outer: usize = 0, // vars 里这个下标以前的是外层的（后面的是条件里 any 的 lambda 参数）
    clauses: []const ast.QueryClause = &.{}, // 范围变量的声明处（from p / join o 里的名字）：用处登记给 LSP 时指过去

    fn al(self: *Cx) mem.Allocator {
        return self.b.al();
    }

    // 合成出来的节点（字段、枚举字面量、字面量的字段名）的位置：查询开头的零长度位置。用整条查询的位置的话，LSP 的索引会把它们
    // 登记在查询开头（from 的位置被标成字段），盖掉真正的 from 关键字、select 后面的名字被标成枚举成员
    fn synth(self: *Cx) ast.Span {
        return .{ .begin = self.span.begin, .end = self.span.begin };
    }

    fn mk(self: *Cx, d: ast.Data) *ast.Node {
        const n = mem.create(self.al(), ast.Node);
        n.* = .{ .span = self.synth(), .data = d };
        return n;
    }

    fn ident(self: *Cx, name: []const u8) *ast.Node {
        return self.mk(.{ .ident = name });
    }

    fn field(self: *Cx, base: *ast.Node, name: []const u8) *ast.Node {
        return self.mk(.{ .field = .{ .base = base, .name = name, .name_span = self.synth() } });
    }

    fn enum_of(self: *Cx, name: []const u8) *ast.Node {
        return self.mk(.{ .enum_lit = name });
    }

    fn str(self: *Cx, s: []const u8) *ast.Node {
        return self.mk(.{ .string_lit = s });
    }

    fn int(self: *Cx, v: usize) *ast.Node {
        return self.mk(.{ .int_lit = fmt.alloc_print(self.al(), $"{v}") });
    }

    fn call(self: *Cx, callee: *ast.Node, args: []*ast.Node) *ast.Node {
        return self.mk(.{ .call = .{ .callee = callee, .args } });
    }

    fn addr(self: *Cx, x: *ast.Node) *ast.Node {
        return self.mk(.{ .unary = .{ .op = .amp, .operand = x } });
    }

    fn item(self: *Cx, name: []const u8, value: *ast.Node) ast.InitItem {
        return .{ .name, .name_span = self.synth(), .value };
    }

    fn anon(self: *Cx, items: []const ast.InitItem) *ast.Node {
        return self.mk(.{ .anon_init = mem.dupe(self.al(), ast.InitItem, items) });
    }

    // 一个节点：.{ .kind = .xxx, … }，返回它在数组里的序号
    fn push_node(self: *Cx, kind: []const u8, extra: []const ast.InitItem) u32 {
        var items = RawList(ast.InitItem){};
        items.push(self.al(), self.item("kind", self.enum_of(kind)));
        for e in extra {
            items.push(self.al(), e);
        }
        self.nodes.push(self.al(), self.anon(items.to_owned_slice(self.al())));
        return (self.nodes.items.len - 1) as u32;
    }

    fn bad(self: *Cx, at: ast.Span, what: []const u8) void {
        if (!self.failed) rep(self.b, "S002", at, $"this can't be translated to SQL: {what}");
        self.failed = true;
    }

    fn fail(self: *Cx, at: ast.Span, what: fmt.Interp) void {
        if (!self.failed) rep(self.b, "S012", at, what);
        self.failed = true;
    }

    // 范围变量的用处（where / orderby / select 里的 p）：SQL 路径里它不是真的局部变量，直接按位置登记“用处 → from p 里的 p”，
    // LSP 才有它的着色、悬停、跳转和引用（内存路径里它是真的局部变量，自己登记）
    fn note_var_use(self: *Cx, n: *ast.Node, name: []const u8) void {
        if (self.b.x.c.w.opts.index == null) return;
        if (self.lambda_var(name)) |lv| {
            const shown = if (lv.ty) |t| fmt.alloc_print(self.al(), $"{name}: {tname(self.b, t)}") else name;
            index_local_at(self.b, n.span, lv.span, shown);
            return;
        }
        const decl = self.decl_span(name) ?? return;
        const ty = if ((self.var_index(name) ?? 1) == 0) self.entity else null;
        const text = if (ty) |t| fmt.alloc_print(self.al(), $"{name}: {tname(self.b, t)}") else name;
        index_local_at(self.b, n.span, decl, text);
    }

    // g.key / g.count() / g.sum(…)：g 登记成指向 `into g` 的变量，成员名登记成内置的（组的键 / 组上的聚合：悬停有说明、不跳转）
    fn note_group_use(self: *Cx, base: *ast.Node, member: []const u8, member_span: ast.Span) void {
        if (self.b.x.c.w.opts.index == null) return;
        if (self.group_decl.end > self.group_decl.begin) index_local_at(self.b, base.span, self.group_decl, "g: the groups of the query");
        const is_key = member == "key";
        index_builtin(self.b.x.c, self.b.at(member_span), if (is_key) "g.key: the group's key" else fmt.alloc_print(self.al(), $"g.{member}(…): {member} over the group"), if (is_key) .field else .method, self.b.at(member_span));
    }

    fn lambda_var(self: *Cx, name: []const u8) ?LambdaVar {
        var i = self.lambda_vars.items.len;
        while (i > 0) {
            i -= 1;
            if (self.lambda_vars.items[i].name == name) return self.lambda_vars.items[i];
        }
        return null;
    }

    // 实体类型 t 叫 name 的关系：数据源带着 Schema 时是 Schema.graph.<实体名>.<name>（query.many(Post, …) 落成的 Relation 常量），
    // 不然是实体上 relations 里的那一项（pub const relations = comptime .{ .posts = has_many(Post, …) }）；不是关系给 null
    fn relation_of(self: *Cx, t: *Type, name: []const u8) ?Relation {
        if (self.schema) |g| {
            if (self.schema_relation(g, t, name)) |r| return r;
        }
        const s = type_member(self.b.x.c.w, t, "relations") ?? return null;
        const d = s.decl ?? return null;
        if (d.data != .var_decl) return null;
        var v = d.data.var_decl.value ?? return null;
        if (v.data == .comptime_expr) v = v.data.comptime_expr;
        if (v.data != .anon_init) return null;
        const unit = s.span.unit;
        for it in v.data.anon_init {
            if (it.name != name) continue;
            var target: ?*Type = null;
            if (it.value.data == .call and it.value.data.call.args.len != 0) { // has_many(Post, …) 的 Post：在实体所在的模块里解析
                const m = &self.b.x.c.w.mods[unit];
                const mark = m.w.mark();
                const rt = resolve_type(.{ .c = m }, it.value.data.call.args[0]);
                m.w.rewind(mark);
                if (rt.data == .struct_) target = rt;
            }
            const vs = it.value.span;
            const shown = self.b.x.c.span_text(.{ .unit = unit, .begin = vs.begin, .end = vs.end });
            return .{ .decl = .{ .unit = unit, .begin = it.name_span.begin, .end = it.name_span.end }, .target, .shown = if (shown.len > 60) shown[0..60] else shown };
        }
        return null;
    }

    // Schema 的关系图里 t 的 name：图是编译期的常量（放着类型），取出来就是折好的 struct_init，按字段名一层层找
    fn schema_relation(self: *Cx, g: *Type, t: *Type, name: []const u8) ?Relation {
        const owner_name = (t.named() ?? return null).display;
        const graph = type_member_value(self.b, g, "graph", self.span, .{}, null);
        const owner = const_field(graph, owner_name) ?? return null;
        const r = const_field(owner, name) ?? return null;
        const te = const_field(r, "target") ?? return null;
        const target: ?*Type = if (te.data == .type_value and te.data.type_value.data == .struct_) te.data.type_value else null;
        const tn = if (target) |x| tname(self.b, x) else "?";
        const entry = schema_item(self.al(), g, owner_name, name);
        if (entry) |en| self.note_filter(owner_name, name, en, t, target);
        const decl: Span = if (entry) |en| .{ .unit = en.unit, .begin = en.item.name_span.begin, .end = en.item.name_span.end } else r.span;
        const req = if (const_field(r, "required")) |q| q.data == .bool_ and q.data.bool_ else false;
        return .{ .decl = decl, .target, .shown = fmt.alloc_print(self.al(), $"{owner_name}.{name} → {tn}"), .required = req };
    }

    // 关系上固定的条件（query.many(Post, .{ .to = .user_id, .where = big_post })：条件是一个体只有一句 return 的函数）：
    // 第一次用到这个关系时把函数内联、参数换成一个专用的范围变量，序列化成节点，记进 Tree.rel_filters（运行时连这个关系时并进 ON / 子查询的条件）
    fn note_filter(self: *Cx, owner: []const u8, name: []const u8, en: SchemaItem, owner_t: *Type, target_t: ?*Type) void {
        const call = en.item.value;
        if (call.data != .call or call.data.call.args.len < 2) return;
        const callee = call.data.call.callee;
        const cname = if (callee.data == .field) callee.data.field.name else if (callee.data == .ident) callee.data.ident else "";
        const on = cname == "many_on" or cname == "one_on"; // 任意条件的关系：第二个实参就是条件函数（我, 它）
        var fname: []const u8 = "";
        var fspan: ast.Span = .{};
        if (on) {
            if (call.data.call.args[1].data == .ident) {
                fname = call.data.call.args[1].data.ident;
                fspan = call.data.call.args[1].span;
            }
        } else if (call.data.call.args[1].data == .anon_init) {
            for it in call.data.call.args[1].data.anon_init {
                if (it.name == "where" and it.value.data == .ident) {
                    fname = it.value.data.ident;
                    fspan = it.value.span;
                }
            }
        }
        if (fname.len == 0) return;
        const key = fmt.alloc_print(self.al(), $"{owner}.{name}");
        for k in self.filter_keys.items {
            if (k == key) return;
        }
        self.filter_keys.push(self.al(), key);
        const m = &self.b.x.c.w.mods[en.unit];
        const s = lookup(m, fname, m.at(fspan)) ?? {
            self.bad(fspan, "the relation's 'where' names a function that isn't there");
            return;
        };
        const d = s.decl ?? return;
        if (s.kind != .fn_ or d.data != .fn_decl or d.data.fn_decl.params.len != (if (on) 2 else 1)) {
            self.bad(fspan, if (on) "many_on / one_on take a function of both rows: fn under(d: Dept, c: Dept) bool { return c.path.starts_with(d.path); }" else "a relation's 'where' is a function of the target row: fn big(p: Post) bool { return p.amount > 100; }");
            return;
        }
        const f = d.data.fn_decl;
        var ret: ?*ast.Node = null;
        if (f.body) |body| {
            if (body.data == .block and body.data.block.stmts.len == 1 and body.data.block.stmts[0].data == .return_expr) ret = body.data.block.stmts[0].data.return_expr;
        }
        const r = ret ?? {
            self.bad(fspan, "a relation's 'where' function is one 'return' of a condition (it's turned into SQL)");
            return;
        };
        // 参数换成专用的范围变量（目标行；many_on / one_on 还有主人那一行），序列化时号写成 32 起的
        const tvar_name = fmt.alloc_print(self.al(), $"__rel_t{self.filter_next}");
        const oname = fmt.alloc_print(self.al(), $"__rel_o{self.filter_next}");
        const targ = self.mk(.{ .ident = tvar_name });
        const args = if (on) mem.dupe(self.al(), *ast.Node, &.{ self.mk(.{ .ident = oname }), targ }) else mem.dupe(self.al(), *ast.Node, &.{targ});
        const cond = self.subst(r, f.params, args) ?? {
            self.bad(fspan, "a relation's condition function may only use its parameters and literals");
            return;
        };
        const vi = self.filter_next;
        const ovi: usize = if (on) vi + 1 else 0;
        self.filter_next += if (on) 2 else 1;
        const mark = self.vars.items.len;
        const rmark = self.remaps.items.len;
        self.vars.push(self.al(), tvar_name);
        self.remaps.push(self.al(), .{ mark, vi });
        if (on) {
            self.vars.push(self.al(), oname);
            self.remaps.push(self.al(), .{ mark + 1, ovi });
        }
        // 两个变量带上类型（p.path.len 这种要看类型才翻得出来）
        const lmark = self.lambda_vars.items.len;
        self.lambda_vars.push(self.al(), .{ .name = tvar_name, .span = .{}, .ty = target_t });
        if (on) self.lambda_vars.push(self.al(), .{ .name = oname, .span = .{}, .ty = owner_t });
        const node = self.ser(cond);
        self.lambda_vars.items = self.lambda_vars.items[0..lmark];
        self.remaps.items = self.remaps.items[0..rmark];
        self.vars.items = self.vars.items[0..mark];
        self.filters.push(self.al(), self.item("", self.anon(&.{ self.item("owner", self.str(owner)), self.item("rel", self.str(name)), self.item("var_", self.int(vi)), self.item("owner_var", self.int(ovi)), self.item("cond", self.int(node)) })));
    }

    // LSP：关系名（u.posts 的 posts）登记成指到实体 relations 里那一项
    fn note_relation(self: *Cx, span: ast.Span, name: []const u8, r: Relation) void {
        if (self.b.x.c.w.opts.index == null or span.end <= span.begin) return;
        index_builtin(self.b.x.c, self.b.at(span), fmt.alloc_print(self.al(), $"relation {name} = {r.shown}"), .field, r.decl);
    }

    // 范围变量在 from / join 子句里写名字的位置（lambda 的参数、LSP 的跳转都指它）
    fn decl_span(self: *Cx, name: []const u8) ?ast.Span {
        for c in self.clauses {
            if (c.name == name and c.name_span.end > c.name_span.begin) return c.name_span;
        }
        return null;
    }

    fn var_index(self: *Cx, name: []const u8) ?usize {
        var j = self.extra.items.len;
        while (j > 0) {
            j -= 1;
            if (self.extra.items[j].name == name) return self.extra.items[j].idx;
        }
        var i = self.vars.items.len;
        while (i > 0) { // 内层的先找（同名时盖住外层）
            i -= 1;
            if (self.vars.items[i] == name) return i;
        }
        return null;
    }

    // 子树里有没有用到范围变量
    fn uses_var(self: *Cx, n: *ast.Node) bool {
        switch (n.data) {
            .ident => |name| return self.var_index(name) != null,
            .field => |f| return self.uses_var(f.base),
            .binary => |x| return self.uses_var(x.lhs) or self.uses_var(x.rhs),
            .unary => |x| return self.uses_var(x.operand),
            .call => |c| {
                if (self.uses_var(c.callee)) return true;
                if (self.is_win_call(c)) return true; // win.count(win.over()) 这种不带列的也翻成 SQL
                if (self.is_sql_fn(c.callee)) return true; // 参数里没有列也交给库里算：库里才有的函数，内存里的体只是占位，跑它会静默地错
                for a in c.args {
                    if (self.uses_var(a)) return true;
                }
                return false;
            },
            .as_expr => |x| return self.uses_var(x.value),
            .builtin_call => |x| { // #sqrt(m.x) 这些：参数用到范围变量就整个翻成 SQL
                for a in x.args {
                    if (self.uses_var(a)) return true;
                }
                return false;
            },
            .index => |x| return self.uses_var(x.base) or self.uses_var(x.index),
            .in_expr => |x| return self.uses_var(x.value) or self.uses_var(x.set),
            .slice => |x| return self.uses_var(x.base) or self.uses_var(x.lo) or (if (x.hi) |h| self.uses_var(h) else false),
            .istring => |parts| {
                for part in parts {
                    if (part.expr) |e| {
                        if (self.uses_var(e)) return true;
                    }
                }
                return false;
            },
            // if (c) a else b：三段都没用到范围变量就整个当参数（运行时算好）；带捕获的、没有 else 的翻不了
            .if_expr => |x| {
                const other = x.otherwise ?? return true;
                if (x.capture != null or x.else_capture != null) return true;
                return self.uses_var(x.cond) or self.uses_var(x.then) or self.uses_var(other);
            },
            .lambda, .switch_expr, .block, .query => return true, // 不翻：按用到范围变量处理，报“翻不了”
            else => return false,
        }
    }

    // 一条字段链（u.a.b）的类型，沿路对着结构体的字段查名字：写错了编译期报错。关系（实体里的 relations 常量）的目标这里不展开，往下不再查；不知道类型给 null
    fn chain_type(self: *Cx, n: *ast.Node) ?*Type {
        switch (n.data) {
            .ident => |name| {
                if (self.lambda_var(name)) |lv| return lv.ty; // any / count 的 lambda 参数：关系的目标实体
                const vi = self.var_index(name) ?? return null;
                if (vi == 0) return self.entity;
                if (vi <= self.join_entities.items.len) return self.join_entities.items[vi - 1]; // join 进来的变量：它的源的 Entity
                return null; // any / count 的 lambda 参数的类型要读关系，这里不查
            },
            .call => |c| { // d.add_days(n)：还是同一种日期，接着能取 .year 这些
                if (c.callee.data == .field and c.callee.data.field.name == "add_days") {
                    const bt = self.chain_type(c.callee.data.field.base) ?? return null;
                    if (is_date_type(bt)) return bt;
                }
                return null;
            },
            .field => |f| {
                const bt = self.chain_type(f.base) ?? return null;
                if (bt.data == .struct_) {
                    if (bt.data.struct_.field_index(f.name)) |i| {
                        member_use(self.b, f.name_span, bt, f.name, false); // 用户写的 p.age：字段名登记给 LSP（着色、跳转、悬停）
                        const ft = bt.data.struct_.fields.items[i].ty;
                        return if (ft.data == .optional) ft.data.optional else ft;
                    }
                }
                if (self.relation_of(bt, f.name)) |r| { // u.company.name：导航到关系的目标实体，往下接着查字段
                    self.note_relation(f.name_span, f.name, r);
                    return r.target;
                }
                if (self.schema == null and type_member(self.b.x.c.w, bt, "relations") != null) return null;
                self.fail(f.name_span, $"'{tname(self.b, bt)}' has no field '{f.name}'");
                return null;
            },
            else => return null,
        }
    }

    // 带 @SqlFn(.{ .sqlite = "…", .postgres = "…", .mysql = "…" })（basalt-query 的 model/attrs.bsl）的函数：不看体，按方言的模板翻（渲染时才知道方言）。
    // f(…)、模块.f(…)；x.replace(a, …) 这样的方法在数据源的 Methods 里找同名的函数（$1 是 x）
    fn sql_fn_call(self: *Cx, c: ast.Call) ?u32 {
        var recv: ?*ast.Node = null;
        var func: ?*hir.Function = null;
        const d = self.sql_fn_decl(c.callee, &recv, &func) ?? return null;
        const attr = sql_fn_attr(d) ?? return null;
        code_index.index_callee(self.b, c.callee);
        var args = RawList(*ast.Node){};
        defer args.deinit(self.al());
        if (recv) |r| args.push(self.al(), r);
        args.append_slice(self.al(), c.args);
        if (!self.sql_fn_args(c, d, func, args.items, recv != null)) return 0;
        var used: u32 = 0; // 模板用到第几个参数（从 1 数）的位图
        var sqls = RawList(ast.InitItem){};
        const items: []const ast.InitItem = if (attr.args.len == 1 and attr.args[0].data == .anon_init) attr.args[0].data.anon_init else &.{};
        for it in items {
            if (it.value.data != .string_lit) {
                self.bad(c.callee.span, "the SQL of an @SqlFn function must be a string literal");
                return 0;
            }
            const text = it.value.data.string_lit;
            for ch, i in text, [0..) {
                if (ch == '$' and i + 1 < text.len and text[i + 1] >= '1' and text[i + 1] <= '9') used |= (1 as u32) << ((text[i + 1] - '0') as u5);
            }
            sqls.push(self.al(), self.item(it.name, self.str(text)));
        }
        var ids = RawList(ast.InitItem){};
        for x, i in args.items, [0..) { // 模板没用到的参数（分配器）不翻
            ids.push(self.al(), self.item("", self.int(if (i < 9 and (used >> ((i + 1) as u5)) & 1 == 1) self.ser(x) + 1 else 0)));
        }
        return self.push_node("native", &.{ self.item("sql", self.anon(sqls.to_owned_slice(self.al()))), self.item("args", self.addr(self.anon(ids.to_owned_slice(self.al())))) });
    }

    fn is_sql_fn(self: *Cx, callee: *ast.Node) bool {
        var recv: ?*ast.Node = null;
        var func: ?*hir.Function = null;
        const d = self.sql_fn_decl(callee, &recv, &func) ?? return false;
        return sql_fn_attr(d) != null;
    }

    // where 里的 lambda 不当普通函数查：个数、类型在这里照声明查（不然到数据库才报）。不带范围变量的实参当普通表达式查一遍
    // （模板没用到的分配器也算用过了），字段比类型（可空的不管：NULL 在 SQL 里传下去；数之间不分宽度）
    fn sql_fn_args(self: *Cx, c: ast.Call, d: *ast.FnDecl, func: ?*hir.Function, args: []*ast.Node, method: bool) bool {
        const first: usize = if (method) 1 else 0;
        if (args.len != d.params.len) {
            const want = d.params.len -| first;
            const plural = if (want == 1) "" else "s";
            if (!self.failed) rep(self.b, "S010", c.callee.span, $"'{d.name}' takes {want} argument{plural}, got {c.args.len}");
            self.failed = true;
            return false;
        }
        const sig = if (func) |f| f.ty else null;
        const errors = self.b.x.c.w.errors;
        for x, i in args, [0..) {
            const want = if (sig) |t| t.data.function.params[i] else null;
            if (!self.uses_var(x)) {
                _ = expr(self.b, x, want);
                if (self.b.x.c.w.errors != errors) self.failed = true;
            } else if (want) |w| {
                const have = self.chain_type(x) ?? continue;
                const to = if (w.data == .optional) w.data.optional else w;
                if (have == to or (have.is_numeric() and to.is_numeric())) continue;
                if (!self.failed) rep(self.b, "S002", x.span, $"expected {tname(self.b, to)}, found {tname(self.b, have)}");
                self.failed = true;
            }
        }
        return !self.failed;
    }

    fn sql_fn_decl(self: *Cx, callee: *ast.Node, recv: *?*ast.Node, func: *?*hir.Function) ?*ast.FnDecl {
        const w = self.b.x.c.w;
        var s: ?*Symbol = null;
        switch (callee.data) {
            .ident => |name| if (self.var_index(name) == null) s = lookup(self.b.x.c, name, self.b.at(callee.span)),
            .field => |f| {
                if (self.uses_var(f.base)) {
                    const nd = (self.methods ?? return null).named() ?? return null;
                    recv.* = f.base;
                    if (method_of(w, self.methods.!, f.name)) |m| {
                        func.* = m;
                        return m.decl;
                    }
                    return nd.generic_fns.get(f.name);
                }
                const m = module_named(self.b.ctx(), f.base) ?? return null;
                s = module_member(self.b.ctx(), m, f.base, f.name, f.name_span, true);
            },
            else => {},
        }
        const sym = s ?? return null;
        const d = sym.decl ?? return null;
        if (d.data != .fn_decl) return null;
        if (!sym.generic) {
            resolve(&w.mods[sym.owner], sym);
            func.* = sym.func;
        }
        return d.data.fn_decl;
    }

    // 查询里调用户的函数：体是一句 return（前面可以有 comptime { … } 的检查）、参数个数对得上时，复制返回的表达式、参数换成实参。
    // 体里只认参数、字面量、字段、运算、方法调用（别的名字在调用处不一定找得到：不内联，照旧报“翻不了”）。
    // 复制出的节点用零长度的位置（函数体在别的文件：原位置拿到这里会登记错地方），换进去的实参是调用处的节点、位置照旧
    fn inline_call(self: *Cx, c: ast.Call) ?*ast.Node {
        const name = switch (c.callee.data) {
            .ident => |x| x,
            else => return null,
        };
        if (self.var_index(name) != null) return null;
        const s = lookup(self.b.x.c, name, self.b.at(c.callee.span)) ?? return null;
        if (s.kind != .fn_) return null;
        const d = s.decl ?? return null;
        if (d.data != .fn_decl) return null;
        const f = d.data.fn_decl;
        if (f.params.len != c.args.len) return null;
        const body = f.body ?? return null;
        if (body.data != .block) return null;
        var ret: ?*ast.Node = null;
        for st in body.data.block.stmts {
            switch (st.data) {
                .comptime_expr => {},
                .return_expr => |v| {
                    if (ret != null) return null;
                    ret = v ?? return null;
                },
                else => return null,
            }
        }
        const e = self.subst(ret ?? return null, f.params, c.args) ?? return null;
        code_index.index_callee(self.b, c.callee); // LSP：函数名着色、跳到函数
        return e;
    }

    fn subst(self: *Cx, n: *ast.Node, params: []const ast.Param, args: []*ast.Node) ?*ast.Node {
        switch (n.data) {
            .ident => |x| {
                for p, i in params, [0..) {
                    if (p.name == x) return args[i];
                }
                return null;
            },
            .int_lit, .float_lit, .string_lit, .bool_lit, .null_lit, .enum_lit, .char_lit => return self.mk(n.data),
            .field => |f| {
                const base = self.subst(f.base, params, args) ?? return null;
                return self.mk(.{ .field = .{ .base, .name = f.name, .name_span = self.synth(), .opt = f.opt } });
            },
            .binary => |x| {
                const l = self.subst(x.lhs, params, args) ?? return null;
                const r = self.subst(x.rhs, params, args) ?? return null;
                return self.mk(.{ .binary = .{ .op = x.op, .op_span = self.synth(), .lhs = l, .rhs = r } });
            },
            .unary => |x| {
                const o = self.subst(x.operand, params, args) ?? return null;
                return self.mk(.{ .unary = .{ .op = x.op, .operand = o } });
            },
            .call => |cc| {
                // x.starts_with("…")：方法；f(…)：别的用户函数，名字照抄（翻的时候再内联它，在调用处找不到的报“翻不了”）
                const callee = if (cc.callee.data == .ident) self.ident(cc.callee.data.ident) else (self.subst(cc.callee, params, args) ?? return null);
                const out = mem.alloc(self.al(), *ast.Node, cc.args.len);
                for x, i in cc.args, [0..) { out[i] = self.subst(x, params, args) ?? return null; }
                return self.mk(.{ .call = .{ .callee, .args = out } });
            },
            .if_expr => |x| { // if (c) a else b：CASE（带捕获的、没有 else 的不内联）
                if (x.capture != null or x.else_capture != null) return null;
                const other = x.otherwise ?? return null;
                var y = x;
                y.cond = self.subst(x.cond, params, args) ?? return null;
                y.then = self.subst(x.then, params, args) ?? return null;
                y.otherwise = self.subst(other, params, args) ?? return null;
                return self.mk(.{ .if_expr = y });
            },
            .builtin_call => |x| { // #sqrt(x) 这些
                var y = x;
                const out = mem.alloc(self.al(), *ast.Node, x.args.len);
                for a, i in x.args, [0..) { out[i] = self.subst(a, params, args) ?? return null; }
                y.args = out;
                return self.mk(.{ .builtin_call = y });
            },
            .as_expr => |x| return self.mk(.{ .as_expr = .{ .value = self.subst(x.value, params, args) ?? return null, .ty = x.ty } }), // 类型照抄
            .anon_init => |its| { // 视图的体 .{ .title = p.title, … }：每一项换掉参数
                const out = mem.alloc(self.al(), ast.InitItem, its.len);
                for x, i in its, [0..) {
                    if (x.spread) return null;
                    out[i] = .{ .name = x.name, .name_span = self.synth(), .value = self.subst(x.value, params, args) ?? return null };
                }
                return self.mk(.{ .anon_init = out });
            },
            else => return null,
        }
    }

    // 参数：范围变量以外的表达式，值运行时取（走源的 param 转成 Value）。可空的 x.! 传 x 本身（null 就是 SQL 的 NULL）：
    // 参数在跑查询之前一起取值，f.title == null or p.title.starts_with(f.title.!) 里 null 的那一截在计划时才折掉，先解开会 panic
    fn param(self: *Cx, n0: *ast.Node) u32 {
        var n = n0;
        if (n.data == .unwrap_error and check(self.b, n.data.unwrap_error, null).ty.data == .optional) n = n.data.unwrap_error;
        self.params.push(self.al(), self.call(self.field(self.src, "param"), mem.dupe(self.al(), *ast.Node, &.{n})));
        return self.push_node("param", &.{self.item("n", self.int(self.params.items.len - 1))});
    }

    // 标量子查询：一对多关系里排好序的第一行（first）/ 第 i 行（at(i)，i 是整数字面量、从 0 数）的一个值，没有就是 NULL——
    // (SELECT 值 FROM 目标 WHERE 外键 = 父键 [AND 条件] [ORDER BY …] LIMIT 1 OFFSET i)；内层的范围变量同 any 的 lambda 参数
    fn scalar_sub(self: *Cx, qn: *ast.Node, c: ast.Call) u32 {
        const nq = qn.data.query;
        const c0 = &nq.clauses[0];
        const src = c0.expr ?? {
            self.bad(qn.span, "(from p in u.posts … select value).first() reads a relation of a range variable");
            return 0;
        };
        if (c0.kind != .from or src.data != .field or !self.uses_var(src.data.field.base) or nq.into != .none or nq.group_key != null) {
            self.bad(qn.span, "(from p in u.posts … select value).first() reads a relation of a range variable");
            return 0;
        }
        const rel = src.data.field;
        var target: ?*Type = null;
        if (self.chain_type(rel.base)) |bt| {
            if (self.relation_of(bt, rel.name)) |r| {
                self.note_relation(rel.name_span, rel.name, r);
                target = r.target;
            }
        }
        var offset = self.mk(.{ .int_lit = "0" }); // 第几行（从 0 数）：整数字面量（主查询的计划在编译期定，OFFSET 要是常量）
        if (c.args.len == 1) {
            if (c.args[0].data == .int_lit) offset = c.args[0] else self.bad(c.args[0].span, "at(i) takes an integer literal");
        }
        const owner = self.ser(rel.base);
        const vi = self.vars.items.len;
        self.vars.push(self.al(), c0.name);
        self.lambda_vars.push(self.al(), .{ .name = c0.name, .span = c0.name_span, .ty = target });
        if (self.b.x.c.w.opts.index != null and c0.name_span.end > c0.name_span.begin) {
            index_local_at(self.b, c0.name_span, c0.name_span, if (target) |t| fmt.alloc_print(self.al(), $"{c0.name}: {tname(self.b, t)}") else c0.name);
        }
        var wheres = RawList(u32){};
        var orders = RawList(ast.InitItem){};
        for *cl, i in nq.clauses, [0..) {
            if (i == 0) continue;
            switch (cl.kind) {
                .where => wheres.push(self.al(), self.ser(cl.expr.!)),
                .orderby => {
                    for key in cl.keys {
                        orders.push(self.al(), self.item("", self.anon(&.{ self.item("node", self.int(self.ser(key.expr))), self.item("desc", self.mk(.{ .bool_lit = key.desc })) })));
                    }
                },
                else => self.bad(cl.span, "a scalar subquery supports where and orderby (and select)"),
            }
        }
        var value: u32 = 0;
        if (nq.select) |sel| {
            if (sel.data == .anon_init) self.bad(sel.span, "a scalar subquery selects one value") else value = self.ser(sel);
        } else {
            self.bad(qn.span, "a scalar subquery needs 'select'");
        }
        _ = self.lambda_vars.pop();
        self.vars.items = self.vars.items[0..vi];
        self.scalars.push(self.al(), self.item("", self.anon(&.{
            self.item("owner", self.int(owner)),
            self.item("rel", self.str(rel.name)),
            self.item("var_", self.int(vi)),
            self.item("value", self.int(value)),
            self.item("wheres", index_list(self, wheres.to_owned_slice(self.al()))),
            self.item("orders", self.addr(self.anon(orders.to_owned_slice(self.al())))),
            self.item("offset", offset),
        })));
        return self.push_node("scalar_sub", &.{self.item("n", self.int(self.scalars.items.len - 1))});
    }

    // 嵌套投影的子查询里：name 是不是外层的范围变量（select 的实体、外一层嵌套投影的变量）
    fn outer_name(self: *Cx, name: []const u8) bool {
        for v, i in self.vars.items, [0..) {
            if (v == name) return i < self.nested_outer;
        }
        for e in self.extra.items {
            if (e.name == name) return name != self.nested_self;
        }
        return false;
    }

    // x as i64（合成的算式当参数时要有类型：字面量的算式推不出来）
    fn as_i64(self: *Cx, x: *ast.Node) *ast.Node {
        return self.mk(.{ .as_expr = .{ .value = x, .ty = self.mk(.{ .ident = "i64" }) } });
    }

    fn as_f64(self: *Cx, x: *ast.Node) *ast.Node {
        return self.mk(.{ .as_expr = .{ .value = x, .ty = self.mk(.{ .ident = "f64" }) } });
    }

    // n 是不是 basalt-query 的 query.win 模块（import query.win; 绑的 win）
    fn is_win_module(self: *Cx, n: *ast.Node) bool {
        return self.is_module(n, "query.win");
    }

    // n 是不是单元前缀为 prefix 的模块（import 绑的名字）
    fn is_module(self: *Cx, n: *ast.Node, prefix: []const u8) bool {
        const name = switch (n.data) {
            .ident => |x| x,
            else => return false,
        };
        if (self.var_index(name) != null) return false;
        const s = lookup(self.b.x.c, name, self.b.at(n.span)) ?? return false;
        if (s.kind != .module or s.unit == no_unit) return false;
        return self.b.x.c.w.prog.units.items[s.unit].prefix == prefix;
    }

    fn is_win_call(self: *Cx, c: ast.Call) bool {
        return c.callee.data == .field and is_win_func(c.callee.data.field.name) and self.is_win_module(c.callee.data.field.base);
    }

    // win.row_number(win.over().partition_by(…).order_by(…)) 这些：Tree.windows 里记一项，表达式里放 window 节点
    fn win_call(self: *Cx, c: ast.Call) u32 {
        const f = c.callee.data.field;
        code_index.index_callee(self.b, c.callee);
        const takes_value = !(f.name == "row_number" or f.name == "rank" or f.name == "dense_rank" or f.name == "count");
        const nth = f.name == "nth_value"; // win.nth_value(p.title, 2, win.over()…)：第几行是整数字面量
        if (c.args.len != (if (nth) 3 else if (takes_value) 2 else 1) or (nth and c.args[1].data != .int_lit)) {
            self.bad(c.callee.span, if (nth) "nth_value takes a value, a row number (a literal, from 1) and a window: win.nth_value(p.title, 2, win.over()…)" else if (takes_value) "this window function takes a value and a window: win.sum(p.amount, win.over()…)" else "this window function takes a window: win.row_number(win.over()…)");
            return 0;
        }
        var parts = RawList(u32){};
        var orders = RawList(ast.InitItem){};
        var frame: ?*ast.Node = null; // .rows(…) / .range(…)：最后写的那个（从外往里走，先看到的就是）
        var o = c.args[c.args.len - 1];
        while (true) { // 从外往里走：最后写的在最外面
            const ok = o.data == .call and o.data.call.callee.data == .field;
            if (!ok) {
                self.bad(o.span, "a window is written win.over().partition_by(…).order_by(…)");
                return 0;
            }
            const of = o.data.call.callee.data.field;
            if (of.name == "over" and o.data.call.args.len == 0 and self.is_win_module(of.base)) break;
            if ((of.name == "rows" or of.name == "range") and o.data.call.args.len == 2) {
                const lo = self.frame_bound(o.data.call.args[0]) ?? return 0;
                const hi = self.frame_bound(o.data.call.args[1]) ?? return 0;
                if (frame == null) frame = self.anon(&.{ self.item("kind", self.enum_of(of.name)), self.item("from", lo), self.item("to", hi) });
                o = of.base;
                continue;
            }
            if (o.data.call.args.len != 1 or !(of.name == "partition_by" or of.name == "order_by" or of.name == "order_by_desc")) {
                self.bad(o.span, "a window takes partition_by(…), order_by(…) and order_by_desc(…)");
                return 0;
            }
            const key = self.ser(o.data.call.args[0]);
            if (of.name == "partition_by") {
                parts.push(self.al(), key);
            } else {
                orders.push(self.al(), self.item("", self.anon(&.{ self.item("node", self.int(key)), self.item("desc", self.mk(.{ .bool_lit = of.name == "order_by_desc" })) })));
            }
            o = of.base;
        }
        parts.items.reverse(); // 按写的先后
        orders.items.reverse();
        const value: u32 = if (takes_value) self.ser(c.args[0]) + 1 else 0;
        self.windows.push(self.al(), self.item("", self.anon(&.{
            self.item("func", self.enum_of(f.name)),
            self.item("value", self.int(value)),
            self.item("nth", if (nth) self.mk(.{ .int_lit = c.args[1].data.int_lit }) else self.int(0)),
            self.item("partition", index_list(self, parts.to_owned_slice(self.al()))),
            self.item("orders", self.addr(self.anon(orders.to_owned_slice(self.al())))),
            self.item("frame", frame ?? self.anon(&.{})),
        })));
        return self.push_node("window", &.{self.item("n", self.int(self.windows.items.len - 1))});
    }

    // 框的一个边界：.unbounded_preceding / .current_row / .unbounded_following，或者 .{ .preceding = 2 } / .{ .following = 2 }（n 是字面量）
    fn frame_bound(self: *Cx, n: *ast.Node) ?*ast.Node {
        switch (n.data) {
            .enum_lit => |name| {
                if (name == "unbounded_preceding" or name == "current_row" or name == "unbounded_following") return self.anon(&.{self.item("kind", self.enum_of(name))});
            },
            .anon_init => |its| {
                if (its.len == 1 and (its[0].name == "preceding" or its[0].name == "following") and its[0].value.data == .int_lit) {
                    return self.anon(&.{ self.item("kind", self.enum_of(its[0].name)), self.item("n", self.mk(.{ .int_lit = its[0].value.data.int_lit })) });
                }
            },
            else => {},
        }
        self.bad(n.span, "a window frame bound is .unbounded_preceding, .current_row, .unbounded_following, .{ .preceding = n } or .{ .following = n } (n a literal)");
        return null;
    }

    // 整数字面量的节点
    fn int_node(self: *Cx, v: usize) u32 {
        return self.push_node("int", &.{self.item("n", self.int(v))});
    }

    // 拼接：acc 后面接上 x（第一段就是 x 自己）
    fn concat_with(self: *Cx, acc: ?u32, x: u32) u32 {
        const a = acc ?? return x;
        return self.call_node("concat", a, x);
    }

    // 是不是一条查询的值（basalt-query 的 Query：有 as_sub）：一条查询，或者存着查询的变量
    fn is_subquery(self: *Cx, n: *ast.Node) bool {
        if (n.data == .query) return true;
        if (n.data != .ident and n.data != .field) return false;
        if (n.data == .ident and self.var_index(n.data.ident) != null) return false;
        if (self.uses_var(n)) return false;
        const t = check(self.b, n, null).ty;
        return !is_err(t) and method_of(self.b.x.c.w, t, "as_sub") != null;
    }

    // x in 子查询：子查询只选一个值（不是整行、不是几列）——写在这里的看 select，存在变量里的看结果行的类型
    fn one_column_query(self: *Cx, n: *ast.Node) bool {
        if (n.data == .query) {
            const q = n.data.query;
            const sel = q.select ?? return true;
            if (sel.data == .anon_init) return false;
            if (sel.data == .ident and q.clauses.len != 0 and sel.data.ident == q.clauses[0].name) return false;
            return true;
        }
        const t = check(self.b, n, null).ty;
        if (is_err(t)) return true;
        const m = type_member(self.b.x.c.w, t, "Row") ?? return true;
        const rt = m.ty ?? return true;
        return rt.data != .struct_;
    }

    // 两个节点号的二元运算
    fn bin_ids(self: *Cx, op: []const u8, a: u32, bb: u32) u32 {
        return self.push_node("bin", &.{ self.item("op", self.enum_of(op)), self.item("a", self.int(a)), self.item("b", self.int(bb)) });
    }

    // 白名单里的函数：一个参数时 b = a
    fn call_node(self: *Cx, func: []const u8, a: u32, bb: u32) u32 {
        return self.push_node("call", &.{ self.item("func", self.enum_of(func)), self.item("a", self.int(a)), self.item("b", self.int(bb)) });
    }

    // x 是 Date / DateTime 时给它的类型：字段链（e.at）、或者日期的加减接着加减（e.at.add_hours(2).add_minutes(30)：类型同它的基）
    fn date_type_of(self: *Cx, x: *ast.Node) ?*Type {
        if (self.chain_type(x)) |t| return if (is_date_type(t)) t else null;
        if (x.data != .call or x.data.call.callee.data != .field) return null;
        const f = x.data.call.callee.data.field;
        if (!f.name.starts_with("add_")) return null;
        return self.date_type_of(f.base);
    }

    // 日期的方法翻成节点：时分秒的加减都换成加秒（ts_add_seconds，n 乘好）、年换成 12 个月；Date 的差是 to_days 相减；不认识的给 null
    fn date_call(self: *Cx, f: ast.FieldExpr, c: ast.Call, ts: bool) ?u32 {
        const nm = f.name;
        if (c.args.len == 0) {
            if (nm == "to_days" and !ts) {
                const a = self.ser(f.base);
                return self.call_node("to_days", a, a);
            }
            if (nm == "day_of_year" or nm == "weekday") {
                const a = self.ser(f.base);
                return self.call_node(nm, a, a);
            }
            return null;
        }
        if (c.args.len != 1) return null;
        const arg = c.args[0];
        const per: []const u8 = if (nm == "add_seconds") "1" else if (nm == "add_minutes") "60" else if (nm == "add_hours") "3600" else if (nm == "add_days" and ts) "86400" else "";
        if (per.len != 0) {
            if (!ts) return null;
            const a = self.ser(f.base);
            const n = if (per.len == 1) self.ser(arg) else self.bin("mul", arg, self.mk(.{ .int_lit = per }));
            return self.call_node("ts_add_seconds", a, n);
        }
        if (nm == "add_days") {
            const a = self.ser(f.base);
            return self.call_node("add_days", a, self.ser(arg));
        }
        if (nm == "add_months" or nm == "add_years") {
            const a = self.ser(f.base);
            const n = if (nm == "add_years") self.bin("mul", arg, self.mk(.{ .int_lit = "12" })) else self.ser(arg);
            return self.call_node(if (ts) "ts_add_months" else "add_months", a, n);
        }
        if (nm == "seconds_until" and ts) {
            const a = self.ser(f.base);
            return self.call_node("ts_seconds_between", a, self.ser(arg));
        }
        if (nm == "days_until" and !ts) {
            const a = self.ser(f.base);
            const from = self.call_node("to_days", a, a);
            const o = self.ser(arg);
            const to = self.call_node("to_days", o, o);
            return self.push_node("bin", &.{ self.item("op", self.enum_of("sub")), self.item("a", self.int(to)), self.item("b", self.int(from)) });
        }
        return null;
    }

    fn bin(self: *Cx, op: []const u8, l: *ast.Node, r: *ast.Node) u32 {
        const a = self.ser(l);
        const bb = self.ser(r);
        return self.push_node("bin", &.{ self.item("op", self.enum_of(op)), self.item("a", self.int(a)), self.item("b", self.int(bb)) });
    }

    fn ser(self: *Cx, n: *ast.Node) u32 {
        if (!self.uses_var(n)) {
            switch (n.data) {
                .int_lit => |t| return self.push_node("int", &.{self.item("n", self.mk(.{ .int_lit = t }))}),
                .char_lit => |ch| return self.push_node("int", &.{self.item("n", self.int(ch as usize))}), // '*'：码点（同内存里的 u8）
                .string_lit => |t| return self.push_node("text", &.{self.item("s", self.str(t))}),
                .bool_lit => |v| return self.push_node("boolean", &.{self.item("n", self.int(if (v) 1 else 0))}),
                .null_lit => return self.push_node("null_", &.{}),
                .float_lit => |t| return self.push_node("float_lit", &.{self.item("f", self.mk(.{ .float_lit = t }))}), // 1.5：字面量直接写进 SQL（GROUP BY 和 SELECT 里的同一个式子文本一样）
                .enum_lit => |t| return self.push_node("text", &.{self.item("s", self.str(t))}), // .published：枚举列存成员名的文本（basalt-query 的 value_of），和名字比
                .unary => |x| { // -30：负的整数字面量（当参数的话类型推不出来）；-1.5 同上
                    if (x.op == .minus and x.operand.data == .int_lit) {
                        const lit = self.mk(.{ .int_lit = x.operand.data.int_lit });
                        return self.push_node("int", &.{self.item("n", self.mk(.{ .unary = .{ .op = .minus, .operand = lit } }))});
                    }
                    if (x.op == .minus and x.operand.data == .float_lit) {
                        const lit = self.mk(.{ .float_lit = x.operand.data.float_lit });
                        return self.push_node("float_lit", &.{self.item("f", self.mk(.{ .unary = .{ .op = .minus, .operand = lit } }))});
                    }
                    return self.param(n);
                },
                else => return self.param(n),
            }
        }
        switch (n.data) {
            .ident => |name| {
                self.note_var_use(n, name);
                if (self.in_nested and self.outer_name(name)) {
                    rep(self.b, "S002", n.span, $"a nested projection runs as its own query and can't read the outer row's '{name}': filter the outer query, or select the value next to the list");
                    self.failed = true;
                }
                var vn = self.var_index(name).!;
                for rm in self.remaps.items {
                    if (rm[0] == vn) vn = rm[1];
                }
                return self.push_node("var_", &.{self.item("n", self.int(vn))});
            },
            .istring => |parts| { // $"用户 {u.name}，{u.age} 岁"：文字和洞（转成文本）一段段拼起来
                var acc: ?u32 = null;
                for part in parts {
                    if (part.text.len != 0) {
                        const t = self.push_node("text", &.{self.item("s", self.str(part.text))});
                        acc = if (acc) |x| self.call_node("concat", x, t) else t;
                    }
                    if (part.expr) |e| {
                        if (part.spec.len != 0) {
                            self.bad(part.span, "a format spec ({x:…}) in a query's text template");
                            return 0;
                        }
                        const v = self.ser(e);
                        const t = self.call_node("cast_text", v, v);
                        acc = if (acc) |x| self.call_node("concat", x, t) else t;
                    }
                }
                return acc ?? self.push_node("text", &.{self.item("s", self.str(""))});
            },
            .as_expr => |x| { // u.age as f64：CAST(… AS 各家的类型名)；整数 / 浮点 / 文本（[]const u8）/ 十进制
                const kind = cast_kind(x.ty) ?? {
                    self.bad(n.span, "'as' in a query converts to an integer, a float, a decimal or []const u8");
                    return 0;
                };
                const v = self.ser(x.value);
                return self.call_node(kind, v, v);
            },
            .field => |f| {
                if (self.group_name) |g| {
                    // g.key.a：多列的键里的一列（n = 第几列 + 1）
                    if (f.base.data == .field and f.base.data.field.name == "key" and f.base.data.field.base.data == .ident and f.base.data.field.base.data.ident == g) {
                        for nm, i in self.group_fields.items, [0..) {
                            if (nm == f.name) return self.push_node("group_key", &.{self.item("n", self.int(i + 1))});
                        }
                        self.bad(n.span, "the group key has no such column");
                        return 0;
                    }
                    if (f.base.data == .ident and f.base.data.ident == g) {
                        self.note_group_use(f.base, f.name, f.name_span);
                        if (f.name == "key") {
                            if (self.group_fields.items.len != 0) {
                                self.bad(n.span, "a key of several columns is read a column at a time: g.key.name");
                                return 0;
                            }
                            return self.push_node("group_key", &.{});
                        }
                        self.bad(n.span, "after 'group … into g' take g.key or an aggregate: g.count(), g.sum(|x| => …), g.min(…), g.max(…), g.avg(…)");
                        return 0;
                    }
                }
                // d.year / month / day（DateTime 还有 hour / minute / second）：取日期的一部分
                if (is_date_part(f.name)) {
                    if (self.chain_type(f.base)) |bt| {
                        if (is_date_type(bt)) {
                            const a = self.ser(f.base);
                            return self.call_node(f.name, a, a);
                        }
                    }
                }
                // s.len：字节数（同内存里的 len）
                if (f.name == "len") {
                    if (self.chain_type(f.base)) |bt| {
                        if (is_string(bt)) {
                            const a = self.ser(f.base);
                            return self.call_node("octet_length", a, a);
                        }
                    }
                }
                // n：叶子的类型（1 文本、2 整数、3 浮点、4 布尔，别的 0）——JSON 列里取值时 PostgreSQL / MySQL 要按它转类型
                const leaf: usize = if (self.chain_type(n)) |t| (if (is_string(t)) 1 else switch (t.data) {
                    .int => 2,
                    .float => 3,
                    .bool_ => 4,
                    else => 0,
                }) else 0;
                const base = self.ser(f.base);
                return self.push_node("field", &.{ self.item("a", self.int(base)), self.item("s", self.str(f.name)), self.item("n", self.int(leaf)) });
            },
            .index => |x| { // p.settings.tags[0]：JSON 列里数组的第几个元素（下标是整数字面量，接在路径后面；没有这个元素是 NULL）
                if (x.index.data != .int_lit) {
                    self.bad(x.index.span, "an index into a JSON array in a query is an integer literal");
                    return 0;
                }
                const leaf: usize = if (self.chain_type(n)) |t| (if (is_string(t)) 1 else switch (t.data) {
                    .int => 2,
                    .float => 3,
                    .bool_ => 4,
                    else => 0,
                }) else 0;
                const base = self.ser(x.base);
                return self.push_node("field", &.{ self.item("a", self.int(base)), self.item("s", self.str(x.index.data.int_lit)), self.item("n", self.int(leaf)) });
            },
            .if_expr => |x| { // if (c) a else b：CASE WHEN c THEN a ELSE b END（uses_var 已经挡掉带捕获的、没有 else 的）
                if (x.otherwise) |other| {
                    if (x.capture == null and x.else_capture == null) {
                        const c = self.ser(x.cond);
                        const t = self.ser(x.then);
                        const e = self.ser(other);
                        return self.push_node("cond", &.{ self.item("a", self.int(c)), self.item("b", self.int(t)), self.item("n", self.int(e)) });
                    }
                }
            },
            .binary => |x| {
                const is_null_rhs = x.rhs.data == .null_lit;
                switch (x.op) {
                    .eq_eq => {
                        if (is_null_rhs) return self.push_node("is_null", &.{self.item("a", self.int(self.ser(x.lhs)))});
                        return self.bin("eq", x.lhs, x.rhs);
                    },
                    .bang_eq => {
                        if (is_null_rhs) return self.push_node("is_not_null", &.{self.item("a", self.int(self.ser(x.lhs)))});
                        return self.bin("ne", x.lhs, x.rhs);
                    },
                    .lt => return self.bin("lt", x.lhs, x.rhs),
                    .lt_eq => return self.bin("le", x.lhs, x.rhs),
                    .gt => return self.bin("gt", x.lhs, x.rhs),
                    .gt_eq => return self.bin("ge", x.lhs, x.rhs),
                    .kw_and => return self.bin("and_", x.lhs, x.rhs),
                    .kw_or => return self.bin("or_", x.lhs, x.rhs),
                    .plus => return self.bin("add", x.lhs, x.rhs),
                    .minus => return self.bin("sub", x.lhs, x.rhs),
                    .star => return self.bin("mul", x.lhs, x.rhs),
                    .slash => return self.bin("div", x.lhs, x.rhs),
                    .percent => return self.bin("mod", x.lhs, x.rhs),
                    .question2 => return self.call_node("coalesce", self.ser(x.lhs), self.ser(x.rhs)), // a ?? b：COALESCE(a, b)
                    else => {},
                }
            },
            .in_expr => |x| { // x in [lo..hi)：区间翻成比较；x in ids（运行时的切片）：IN (…)，切片当一个参数、渲染时展开
                const v = self.ser(x.value);
                var cond: u32 = 0;
                if (x.set.data == .range) {
                    const r = x.set.data.range;
                    var parts: ?u32 = null;
                    if (r.lo) |lo| parts = self.bin_ids(if (r.open_left) "gt" else "ge", v, self.ser(lo));
                    if (r.hi) |hi| {
                        const c2 = self.bin_ids(if (r.inclusive) "le" else "lt", v, self.ser(hi));
                        parts = if (parts) |p1| self.bin_ids("and_", p1, c2) else c2;
                    }
                    cond = parts ?? self.push_node("boolean", &.{self.item("n", self.int(1))});
                } else if (self.is_subquery(x.set)) { // x in 子查询（另一条 SQL 源上的查询；不能用外层的范围变量）
                    if (!self.one_column_query(x.set)) {
                        rep(self.b, "S002", x.set.span, $"the subquery after 'in' selects exactly one value (select p.id), not a row or several columns");
                        self.failed = true;
                        return 0;
                    }
                    self.subs.push(self.al(), x.set);
                    return self.push_node("in_sub", &.{ self.item("a", self.int(v)), self.item("n", self.int(self.subs.items.len - 1)), self.item("b", self.int(if (x.negated) 1 else 0)) });
                } else {
                    if (self.uses_var(x.set)) {
                        self.bad(x.set.span, "on a SQL source 'in' takes a range or a list of values from outside the query (x in ids)");
                        return 0;
                    }
                    return self.push_node("in_many", &.{ self.item("a", self.int(v)), self.item("b", self.int(self.ser(x.set))), self.item("n", self.int(if (x.negated) 1 else 0)) });
                }
                return if (x.negated) self.push_node("not", &.{self.item("a", self.int(cond))}) else cond;
            },
            .unary => |x| {
                if (x.op == .bang) return self.push_node("not", &.{self.item("a", self.int(self.ser(x.operand)))});
                if (x.op == .minus) return self.push_node("bin", &.{ self.item("op", self.enum_of("sub")), self.item("a", self.int(self.int_node(0))), self.item("b", self.int(self.ser(x.operand))) });
            },
            .slice => |x| { // s[i..j] / s[i..]：按字符的 substr(s, i + 1, j - i)（只有 ASCII 时和内存里按字节切的一样）
                if (self.chain_type(x.base)) |bt| {
                    if (is_string(bt)) {
                        // 起点、长度没用到列时在 basalt 里算好、当一个 i64 参数（SQL 里写 $1 + $2，PostgreSQL 认不出两个类型未知的参数相加）
                        const str_n = self.ser(x.base);
                        const one = self.mk(.{ .int_lit = "1" });
                        const start = if (self.uses_var(x.lo))
                            self.push_node("bin", &.{ self.item("op", self.enum_of("add")), self.item("a", self.int(self.ser(x.lo))), self.item("b", self.int(self.int_node(1))) })
                        else
                            self.ser(self.as_i64(self.mk(.{ .binary = .{ .op = .plus, .op_span = .{}, .lhs = x.lo, .rhs = one } })));
                        var len: u32 = 0; // 节点号 + 1，0 是到结尾
                        if (x.hi) |h| {
                            len = 1 + if (self.uses_var(h) or self.uses_var(x.lo))
                                self.push_node("bin", &.{ self.item("op", self.enum_of("sub")), self.item("a", self.int(self.ser(h))), self.item("b", self.int(self.ser(x.lo))) })
                            else
                                self.ser(self.as_i64(self.mk(.{ .binary = .{ .op = .minus, .op_span = .{}, .lhs = h, .rhs = x.lo } })));
                        }
                        return self.push_node("substr", &.{ self.item("a", self.int(str_n)), self.item("b", self.int(start)), self.item("n", self.int(len)) });
                    }
                }
            },
            .builtin_call => |bc| { // 数学的内建：#sqrt(x) / #floor / #pow(x, y) / #atan2(y, x) …（同名的 SQL 函数；内存里是 llvm 的同名内建）
                if (math_func(bc.name, bc.args.len)) |func| {
                    const x = self.ser(bc.args[0]);
                    return self.call_node(func, x, if (bc.args.len == 2) self.ser(bc.args[1]) else x);
                }
            },
            .call => |c| {
                if (scalar_query(c)) |qn| return self.scalar_sub(qn, c); // (from p in u.posts … select 值).first() / .at(i)
                if (self.is_win_call(c)) return self.win_call(c); // query.win 的窗口函数
                if (self.sql_fn_call(c)) |nn| return nn; // 带 @SqlFn 的函数、Methods 里有的字符串方法
                // query.nulls 的 same(a, b)：空值也能比的相等
                if (c.callee.data == .field and c.args.len == 2 and c.callee.data.field.name == "same" and self.is_module(c.callee.data.field.base, "query.nulls")) {
                    code_index.index_callee(self.b, c.callee);
                    return self.call_node("same", self.ser(c.args[0]), self.ser(c.args[1]));
                }
                // query.dates 的 trunc(d, .month) / trunc_date(d, .week)：日期截断（单位是字面量）
                if (c.callee.data == .field and c.args.len == 2 and (c.callee.data.field.name == "trunc" or c.callee.data.field.name == "trunc_date") and self.is_module(c.callee.data.field.base, "query.dates")) {
                    code_index.index_callee(self.b, c.callee);
                    const unit = switch (c.args[1].data) {
                        .enum_lit => |u| u,
                        else => {
                            self.bad(c.args[1].span, "the unit is a literal: .year, .quarter, .month, .week, .day (or .hour for a DateTime)");
                            return 0;
                        },
                    };
                    const date_only = c.callee.data.field.name == "trunc_date";
                    const a = self.ser(c.args[0]);
                    return self.call_node(fmt.alloc_print(self.al(), $"{if (date_only) "trunc_" else "ts_trunc_"}{unit}"), a, a);
                }
                // fmt.alloc_print(a, $"{p.name}#{p.id}")：拼接（SQLite / PG 的 ||，MySQL 的 CONCAT）；插值里不能带格式（{x:02} 这些）
                if (c.callee.data == .field and c.callee.data.field.name == "alloc_print" and c.callee.data.field.base.data == .ident and c.callee.data.field.base.data.ident == "fmt" and c.args.len == 2 and c.args[1].data == .istring) {
                    var acc: ?u32 = null;
                    for part in c.args[1].data.istring {
                        if (part.text.len != 0) acc = self.concat_with(acc, self.push_node("text", &.{self.item("s", self.str(part.text))}));
                        if (part.expr) |e| {
                            if (part.spec.len != 0) {
                                self.bad(part.span, "a query can't format with a spec here: write {x} without ':…'");
                                return 0;
                            }
                            acc = self.concat_with(acc, self.ser(e));
                        }
                    }
                    return acc ?? self.push_node("text", &.{self.item("s", self.str(""))});
                }
                // g.count() / g.sum(|x| => e) / min / max / avg：group … into g 以后的聚合（x 是分组前的范围变量，也就是第 0 个）
                if (self.group_name) |g| {
                    if (c.callee.data == .field and c.callee.data.field.base.data == .ident and c.callee.data.field.base.data.ident == g) {
                        const m = c.callee.data.field.name;
                        self.note_group_use(c.callee.data.field.base, m, c.callee.data.field.name_span);
                        if (m == "count" and c.args.len == 0) return self.push_node("agg", &.{self.item("func", self.enum_of("count"))});
                        // g.join_text(|x| => x.title, "|")：拼成一段文字（GROUP_CONCAT / string_agg），分隔符是字符串字面量
                        const joins = m == "join_text" and c.args.len == 2 and c.args[0].data == .lambda and c.args[1].data == .string_lit;
                        // g.count(|x| => 条件)：满足条件的有几行（COUNT(CASE WHEN 条件 THEN 1 END)，n = 1 标出有条件）；g.count_distinct(|x| => 值)
                        const counts_if = m == "count" and c.args.len == 1 and c.args[0].data == .lambda;
                        if (((m == "sum" or m == "min" or m == "max" or m == "avg" or m == "count_distinct") and c.args.len == 1 and c.args[0].data == .lambda) or joins or counts_if) {
                            const lam = c.args[0].data.lambda;
                            if (lam.params.len == self.group_vars and lam.body != null) {
                                const mark = self.extra.items.len;
                                for p, pi in lam.params, [0..) {
                                    self.extra.push(self.al(), .{ .name = p.pattern.name, .idx = pi });
                                }
                                const body = self.ser(lam.body.!);
                                self.extra.items = self.extra.items[0..mark];
                                if (joins) return self.push_node("agg", &.{ self.item("func", self.enum_of(m)), self.item("a", self.int(body)), self.item("s2", self.str(c.args[1].data.string_lit)) });
                                if (counts_if) return self.push_node("agg", &.{ self.item("func", self.enum_of(m)), self.item("a", self.int(body)), self.item("n", self.int(1)) });
                                return self.push_node("agg", &.{ self.item("func", self.enum_of(m)), self.item("a", self.int(body)) });
                            }
                        }
                        self.bad(n.span, "after 'group … into g' the aggregates are g.count(), g.count(|x| => condition), g.sum(|x| => …), g.min(…), g.max(…), g.avg(…), g.count_distinct(…)");
                        return 0;
                    }
                }
                // u.posts.any() / u.posts.any(|p| => 条件) / u.posts.count()：一对多关系的相关子查询；lambda 的参数是内层的范围变量
                if (c.callee.data == .field and (c.args.len <= 1 or is_rel_agg(c))) {
                    const f = c.callee.data.field;
                    const rel_agg = is_rel_agg(c); // u.posts.sum(|p| => p.amount) / min / max / avg：关系上的聚合（标量子查询）
                    const is_all = f.name == "all" and c.args.len == 1; // u.posts.all(|p| => 条件)：NOT EXISTS (… AND NOT 条件)（没有相关的行也算满足）
                    // u.posts.group_join().count()：同 u.posts.count()，标上 g = 1（同一个关系上的几个聚合共用一个分组的 LEFT JOIN，对照 easy-query 的 groupJoin）
                    const gj = group_join_of(f.base);
                    const fbase = gj ?? f.base;
                    if ((f.name == "any" or f.name == "count" or is_all or rel_agg) and fbase.data == .field and self.uses_var(fbase)) {
                        const rel = fbase.data.field;
                        // LSP：关系名、any / count、lambda 参数和它的类型（关系的目标实体）
                        var target: ?*Type = null;
                        if (self.chain_type(rel.base)) |bt| {
                            if (self.relation_of(bt, rel.name)) |r| {
                                self.note_relation(rel.name_span, rel.name, r);
                                target = r.target;
                            } else if (bt.data == .struct_) { // 不是关系、是结构体的字段：JSON 列里的数组（o.body.items.any(|i| => …)），lambda 的参数是数组的元素
                                if (bt.data.struct_.field_index(rel.name)) |fi| {
                                    member_use(self.b, rel.name_span, bt, rel.name, false); // 字段名登记给 LSP（跳转、悬停、着色）
                                    var ft = bt.data.struct_.fields.items[fi].ty;
                                    if (ft.data == .optional) ft = ft.data.optional;
                                    if (ft.data == .slice and ft.data.slice.elem.data == .struct_) target = ft.data.slice.elem;
                                }
                            }
                        }
                        if (self.b.x.c.w.opts.index != null and f.name_span.end > f.name_span.begin) {
                            index_builtin(self.b.x.c, self.b.at(f.name_span), if (f.name == "any") "any(|x| => condition): there is a related row that matches (EXISTS)" else "count(): how many related rows (a subquery)", .method, self.b.at(f.name_span));
                        }
                        const owner = self.ser(rel.base);
                        const vi = self.vars.items.len;
                        var cond: u32 = 0; // 条件的节点号 + 1，0 是没有条件
                        if (c.args.len == 1 or rel_agg) { // join_text 的第二个参数是分隔符
                            const lam = switch (c.args[0].data) {
                                .lambda => |l| l,
                                else => {
                                    self.bad(c.args[0].span, "the argument of any / count is a lambda: |p| => condition");
                                    return 0;
                                },
                            };
                            if (lam.params.len != 1 or lam.body == null) {
                                self.bad(c.args[0].span, "the lambda of any / count takes one parameter");
                                return 0;
                            }
                            self.vars.push(self.al(), lam.params[0].pattern.name);
                            const cap = lam.params[0].pattern;
                            const lv = LambdaVar{ .name = cap.name, .span = cap.span, .ty = target };
                            self.lambda_vars.push(self.al(), lv);
                            if (self.b.x.c.w.opts.index != null and cap.span.end > cap.span.begin) {
                                index_local_at(self.b, cap.span, cap.span, if (target) |t| fmt.alloc_print(self.al(), $"{cap.name}: {tname(self.b, t)}") else cap.name);
                            }
                            cond = self.ser(lam.body.!) + 1;
                            if (is_all) cond = self.push_node("not", &.{self.item("a", self.int(cond - 1))}) + 1;
                            _ = self.lambda_vars.pop();
                        } else {
                            self.vars.push(self.al(), "");
                        }
                        self.vars.items = self.vars.items[0..vi];
                        if (rel_agg) { // b：值的节点号 + 1；join_text 的分隔符在 s2
                            const sep = if (f.name == "join_text") c.args[1].data.string_lit else "";
                            if (gj != null) return self.push_node("rel_agg", &.{ self.item("func", self.enum_of(f.name)), self.item("n", self.int(vi)), self.item("a", self.int(owner)), self.item("s", self.str(rel.name)), self.item("b", self.int(cond)), self.item("s2", self.str(sep)), self.item("g", self.int(1)) });
                            return self.push_node("rel_agg", &.{ self.item("func", self.enum_of(f.name)), self.item("n", self.int(vi)), self.item("a", self.int(owner)), self.item("s", self.str(rel.name)), self.item("b", self.int(cond)), self.item("s2", self.str(sep)) });
                        }
                        const kind = if (f.name == "count") "count" else "exists";
                        const sub = if (gj != null) self.push_node(kind, &.{ self.item("n", self.int(vi)), self.item("a", self.int(owner)), self.item("s", self.str(rel.name)), self.item("b", self.int(cond)), self.item("g", self.int(1)) }) // 只在写了 group_join() 时带 g（自己定义 Node 的数据源可以没有这个字段）
                            else self.push_node(kind, &.{ self.item("n", self.int(vi)), self.item("a", self.int(owner)), self.item("s", self.str(rel.name)), self.item("b", self.int(cond)) });
                        return if (is_all) self.push_node("not", &.{self.item("a", self.int(sub))}) else sub;
                    }
                }
                // 白名单里的方法（内存里是 std 的 str / num 的方法，同一句两边一样）：s.trim() / trim_start / trim_end、x.abs()、
                // s.to_lower_ascii(a) / to_upper_ascii(a)（分配器在 SQL 里不用）、x.min(y) / x.max(y)（两个值里小的 / 大的）
                if (c.callee.data == .field and self.uses_var(c.callee.data.field.base)) {
                    const f = c.callee.data.field;
                    const one: ?[]const u8 = if (c.args.len == 0) (if (f.name == "trim") "trim" else if (f.name == "trim_start") "ltrim" else if (f.name == "trim_end") "rtrim" else if (f.name == "abs") "abs" else null)
                        else if (c.args.len == 1) (if (f.name == "to_lower_ascii") "lower" else if (f.name == "to_upper_ascii") "upper" else null)
                        else null;
                    if (one) |func| {
                        const a = self.ser(f.base);
                        return self.call_node(func, a, a);
                    }
                    // std.core.time 的 Date / DateTime 的方法：加减（add_days / add_hours / add_months …）、差（days_until / seconds_until）、星期、第几天
                    if (self.date_type_of(f.base)) |bt| {
                        if (self.date_call(f, c, bt.named().!.name == "std.core.time.DateTime")) |nn| return nn;
                    }
                    if (c.args.len == 1 and (f.name == "min" or f.name == "max")) {
                        return self.call_node(if (f.name == "min") "least" else "greatest", self.ser(f.base), self.ser(c.args[0]));
                    }
                }
                // x.contains("字面") / starts_with / ends_with：LIKE；字面的在编译期拼好模式，别的（外面的变量：f.title.!）是参数，
                // 渲染时按它的值转义再加 %（n = 1，b 是参数的节点）
                if (c.callee.data == .field and c.args.len == 1) {
                    const f = c.callee.data.field;
                    if (f.name == "contains" or f.name == "starts_with" or f.name == "ends_with") {
                        const a = self.ser(f.base);
                        if (c.args[0].data == .string_lit) return self.push_node(f.name, &.{ self.item("a", self.int(a)), self.item("s", self.str(c.args[0].data.string_lit)) });
                        const arg = self.ser(c.args[0]);
                        return self.push_node(f.name, &.{ self.item("a", self.int(a)), self.item("b", self.int(arg)), self.item("n", self.int(1)) });
                    }
                }
                // 用户的函数（fn of_tenant(row: $R, id: i64) bool { return row.tenant_id == id; }）：体只是一句 return 的，参数换成实参
                // （复制一份表达式）再翻——设计文档 5.3 的可复用条件，@Scope 也靠它
                if (self.inline_depth < 16) { // 体里又调用户的函数：接着内联（递归的函数到 16 层为止，报“翻不了”）
                    if (self.inline_call(c)) |e| {
                        self.inline_depth += 1;
                        defer self.inline_depth -= 1;
                        return self.ser(e);
                    }
                }
            },
            else => {},
        }
        if (!self.failed) rep(self.b, "S002", n.span, $"this can't be translated to SQL: {n_text(self.b, n.span)}");
        self.failed = true;
        return 0;
    }
};

// std.core.time 的 Date / DateTime：查询里取它们的字段、调 add_days / to_days 翻成日期函数
fn sql_fn_attr(d: *const ast.FnDecl) ?ast.Attr {
    for x in d.attrs {
        if (x.name == "SqlFn" or x.name.ends_with(".SqlFn")) return x;
    }
    return null;
}

fn is_date_type(t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.name == "std.core.time.Date" or nd.name == "std.core.time.DateTime";
}

fn is_date_part(name: []const u8) bool {
    return name == "year" or name == "month" or name == "day" or name == "hour" or name == "minute" or name == "second";
}

// select 里以 left join 的变量 v 为根的字段访问：v.x 当 v?.x 走（v 在 lambda 里是 ?实体；查询里取可空变量的字段遇到 null 整个是 null）
fn mark_opt(n: *ast.Node, v: []const u8) void {
    switch (n.data) {
        .field => |f| {
            if (f.base.data == .ident and f.base.data.ident == v) {
                n.data.field.opt = true;
            } else {
                mark_opt(f.base, v);
            }
        },
        .binary => |x| {
            mark_opt(x.lhs, v);
            mark_opt(x.rhs, v);
        },
        .unary => |x| mark_opt(x.operand, v),
        .as_expr => |x| mark_opt(x.value, v),
        .call => |c| {
            mark_opt(c.callee, v);
            for a in c.args {
                mark_opt(a, v);
            }
        },
        .anon_init => |items| {
            for it in items {
                mark_opt(it.value, v);
            }
        },
        else => {},
    }
}

// select 里的一项是子查询（.posts = from p in u.posts [where …] [orderby …] select …）：序列化进 Tree.nested（terms），
// 返回它在 lambda 里的替身 `源.rel("posts").nest(|p| => 子查询的 select)`（类型是 Nested(子行的类型)）；不合规矩报错、给 null
// select 里的一项是不是嵌套投影：from … select …，或者 (from … select …).take(n)（每个父行最多 n 条）
// 范围变量 name 的源（lambda 里替身的源）：from 的、join 的、嵌套投影的变量；别的（any 的 lambda 参数）给 null
fn src_of(cx: *Cx, name: []const u8) ?*ast.Node {
    for e in cx.extra.items {
        if (e.name == name) return e.src;
    }
    for v, i in cx.vars.items, [0..) {
        if (v != name) continue;
        if (i == 0) return cx.src;
        if (i - 1 < cx.join_srcs.items.len) return cx.join_srcs.items[i - 1];
        return null;
    }
    return null;
}

// 查询里 x as T 的 T：整数 → cast_int、浮点 → cast_float、十进制 → cast_decimal、[]const u8 → cast_text；别的给 null
fn cast_kind(t: *ast.Node) ?[]const u8 {
    switch (t.data) {
        .ident => |nm| {
            if (nm == "f64" or nm == "f32") return "cast_float";
            if (nm == "d64" or nm == "d128" or nm == "d256" or nm == "d512") return "cast_decimal";
            const ints = [_][]const u8{ "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "isize", "usize" };
            if (ints[0..].contains(nm)) return "cast_int";
            return null;
        },
        .slice_type => |sl| {
            if (sl.elem.data == .ident and sl.elem.data.ident == "u8") return "cast_text";
            return null;
        },
        else => return null,
    }
}

// (from p in u.posts … select 值).first() / .at(i)：标量子查询（取关系里第一行 / 第 i 行的一个值）
fn scalar_query(c: ast.Call) ?*ast.Node {
    if (c.callee.data != .field) return null;
    const f = c.callee.data.field;
    if (f.base.data != .query) return null;
    if ((f.name == "first" and c.args.len == 0) or (f.name == "at" and c.args.len == 1)) return f.base;
    return null;
}

// 标量子查询在 lambda 里的替身：源.rel("posts").nav_of(|p| => 值)（?值：没有行时是 null）；认 select 的实体、嵌套投影的变量的关系
fn scalar_stand_in(cx: *Cx, qn: *ast.Node) ?*ast.Node {
    const nq = qn.data.query;
    const c0 = nq.clauses[0];
    const src = c0.expr ?? return null;
    if (src.data != .field or src.data.field.base.data != .ident) return null;
    const bn = src.data.field.base.data.ident;
    const os = src_of(cx, bn) ?? {
        rep(cx.b, "S002", qn.span, $"a scalar subquery in select reads a relation of the selected entity: (from p in {cx.vars.items[0]}.posts … select …).first()");
        cx.failed = true;
        return null;
    };
    const sel = nq.select ?? return null;
    const rel_call = cx.call(cx.field(os, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(src.data.field.name)}));
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = c0.name, .span = c0.name_span, .quiet = true };
    const lam = cx.mk(.{ .lambda = .{ .params = mem.dupe(cx.al(), ast.LambdaParam, &.{.{ .pattern = cap }}), .body = select_stand_in(cx, sel) } });
    return cx.call(cx.field(rel_call, "nav_of"), mem.dupe(cx.al(), *ast.Node, &.{lam}));
}

// select 里的一项是不是整个实体：范围变量 / 嵌套投影的变量本身，或者最后一步是关系的链（u.company）；给实体的类型。
// JSON 列（p.settings：最后一步是结构体的字段，不是关系）不算——照旧是一列
fn entity_of(cx: *Cx, v: *ast.Node) ?*Type {
    if (cx.group_name != null) return null; // 分组以后 select 的是 g.key、聚合，不会是整个实体
    switch (v.data) {
        .ident => |nm| {
            _ = src_of(cx, nm) ?? return null;
            const t = cx.chain_type(v) ?? return null;
            return if (t.data == .struct_ and t.data.struct_.shape == .declared) t else null;
        },
        .field => |f| {
            var root = f.base; // 链的头是范围变量 / 嵌套投影的变量才看（g.key.u 这种分组以后的不算）
            while (root.data == .field) root = root.data.field.base;
            if (root.data != .ident or src_of(cx, root.data.ident) == null) return null;
            const bt = cx.chain_type(f.base) ?? return null;
            const r = cx.relation_of(bt, f.name) ?? return null;
            const t = r.target ?? return null;
            return if (t.data == .struct_) t else null;
        },
        else => return null,
    }
}

// 查询里能用的数学内建 → ORM 的函数名（Func 的成员）；#trunc(T, x) 两个参数的是整数截断，不认
fn math_func(name: []const u8, n: usize) ?[]const u8 {
    if (n == 2) return if (name == "pow") "power" else if (name == "atan2") "atan2" else null;
    if (n != 1) return null;
    if (name == "log") return "ln";
    if (name == "trunc") return "trunc_num";
    const ones = [_][]const u8{ "sqrt", "floor", "ceil", "round", "exp", "log2", "log10", "sin", "cos", "tan", "asin", "acos", "atan" };
    for o in ones {
        if (o == name) return o;
    }
    return null;
}

// callee 是有 $T 参数的用户函数
fn generic_fn(cx: *Cx, callee: *ast.Node) bool {
    const s = lookup(cx.b.x.c, callee.data.ident, cx.b.at(callee.span)) ?? return false;
    if (s.kind != .fn_) return false;
    const d = s.decl ?? return false;
    if (d.data != .fn_decl) return false;
    for p in d.data.fn_decl.params {
        if (p.ty) |t| {
            if (t.data == .infer_type) return true;
        }
    }
    return false;
}

// x.group_join()（没有参数）：给 x；不是给 null
fn group_join_of(n: *ast.Node) ?*ast.Node {
    if (n.data != .call or n.data.call.args.len != 0 or n.data.call.callee.data != .field) return null;
    const f = n.data.call.callee.data.field;
    return if (f.name == "group_join") f.base else null;
}

// u.posts.sum(|p| => …) / min / max / avg / count_distinct：关系上的聚合（参数是 lambda；x.min(y) 那种两个值的不是）
fn is_rel_agg(c: ast.Call) bool {
    if (c.callee.data != .field or c.args.len == 0 or c.args[0].data != .lambda) return false;
    const nm = c.callee.data.field.name;
    if (nm == "join_text") return c.args.len == 2 and c.args[1].data == .string_lit; // u.posts.join_text(|p| => p.title, "、")
    if (c.args.len != 1) return false;
    return nm == "sum" or nm == "min" or nm == "max" or nm == "avg" or nm == "count_distinct";
}

// select 的体（lambda 里，只为推结果的类型）：关系上的 count() / any(…) / sum(…)…… 在内存里没有对应的东西，换成同类型的替身——
// count 是 i64、any 是 bool，聚合是 源.rel("posts").max_of(|p| => p.title)（?R；avg 是 ?f64）；聚合只认 select 的那个实体的关系
fn select_stand_in(cx: *Cx, v: *ast.Node) *ast.Node {
    switch (v.data) {
        .anon_init => |its| {
            const out = mem.alloc(cx.al(), ast.InitItem, its.len);
            for x, i in its, [0..) {
                out[i] = x;
                if (nested_query(x.value) == null) out[i].value = select_stand_in(cx, x.value);
            }
            var nv = v.*;
            nv.data = .{ .anon_init = out };
            const p = mem.create(cx.al(), ast.Node);
            p.* = nv;
            return p;
        },
        .field => return nav_stand_in(cx, v) ?? v,
        .istring => return cx.str(""), // 文字模板：SQL 里拼出来的是文本（内存里的 $"…" 是插值、不是 []const u8）
        .binary => |x| { // u.company.name ?? "-"：两边各自换
            const l = select_stand_in(cx, x.lhs);
            const r = select_stand_in(cx, x.rhs);
            if (l == x.lhs and r == x.rhs) return v;
            var nx = x;
            nx.lhs = l;
            nx.rhs = r;
            const p = mem.create(cx.al(), ast.Node);
            p.* = v.*;
            p.data = .{ .binary = nx };
            return p;
        },
        .call => |c| {
            if (scalar_query(c)) |qn| return scalar_stand_in(cx, qn) ?? v;
            // 参数是 $U 的用户函数（计算属性：体里用到关系）：先内联再换（按实体实例化时实体上没有关系的字段）
            if (c.callee.data == .ident and generic_fn(cx, c.callee) and cx.inline_depth < 16) {
                if (cx.inline_call(c)) |body| {
                    cx.inline_depth += 1;
                    defer cx.inline_depth -= 1;
                    return select_stand_in(cx, body);
                }
            }
            if (c.callee.data != .field) return v;
            const f = c.callee.data.field;
            const fb = group_join_of(f.base) ?? f.base; // u.posts.group_join().count()：换法同 u.posts.count()
            if (fb.data != .field) return v;
            const rel = fb.data.field;
            const bt = cx.chain_type(rel.base) ?? return v;
            if (cx.relation_of(bt, rel.name) == null) { // 不是关系：JSON 列里的数组（o.body.items.count() / any(…)）也换
                const at = cx.chain_type(fb) ?? return v;
                const arr = if (at.data == .optional) at.data.optional else at;
                if (arr.data != .slice) return v;
                if (f.name == "count" and c.args.len == 0) return cx.as_i64(cx.mk(.{ .int_lit = "0" }));
                if (f.name == "any" and c.args.len <= 1) return cx.mk(.{ .bool_lit = false });
                return v;
            }
            if ((f.name == "count" and c.args.len <= 1) or f.name == "count_distinct") return cx.as_i64(cx.mk(.{ .int_lit = "0" }));
            if ((f.name == "any" and c.args.len <= 1) or f.name == "all") return cx.mk(.{ .bool_lit = false });
            if (!is_rel_agg(c)) return v;
            const os = (if (rel.base.data == .ident) src_of(cx, rel.base.data.ident) else null) ?? {
                rep(cx.b, "S002", v.span, $"an aggregate over a relation in select works on a range variable's relations ({cx.vars.items[0]}.{rel.name}.{f.name}(…))");
                cx.failed = true;
                return v;
            };
            const rel_call = cx.call(cx.field(os, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(rel.name)}));
            return cx.call(cx.field(rel_call, fmt.alloc_print(cx.al(), $"{f.name}_of")), mem.dupe(cx.al(), *ast.Node, &.{c.args[0]}));
        },
        else => return v,
    }
}

// 经过关系的字段链（u.company.name、u.company.owner.name、整个 u.company）：多对一的导航，SQL 里是 LEFT JOIN 出来的列；
// lambda 里换成 源.rel("company").rel("owner").nav_of(|t| => t.name)（?R：没有关联的行时是 null）。认 select 的那个实体、嵌套投影的变量起头的链
fn nav_stand_in(cx: *Cx, v: *ast.Node) ?*ast.Node {
    var segs = RawList([]const u8){};
    defer segs.deinit(cx.al());
    var at = v;
    while (at.data == .field) {
        segs.push(cx.al(), at.data.field.name);
        at = at.data.field.base;
    }
    if (at.data != .ident) return null;
    var src = src_of(cx, at.data.ident) ?? return null; // 范围变量（from、join 的）、嵌套投影的变量：从它的源接着 .rel
    var lo: usize = 0; // 收的是从外往里：倒过来成 company、name 的次序
    var hi = segs.items.len;
    while (lo + 1 < hi) {
        hi -= 1;
        const tmp = segs.items[lo];
        segs.items[lo] = segs.items[hi];
        segs.items[hi] = tmp;
        lo += 1;
    }
    var t = cx.chain_type(at) ?? return null;
    var i: usize = 0;
    var all_required = true; // 一路都是 required 的关系：点出来的不可空（nav_req_of）
    while (i < segs.items.len) {
        const r = cx.relation_of(t, segs.items[i]) ?? break;
        if (!r.required) all_required = false;
        t = r.target ?? return null;
        src = cx.call(cx.field(src, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(segs.items[i])}));
        i += 1;
    }
    if (i == 0) return null;
    const nm = "nav_row__";
    var body = cx.mk(.{ .ident = nm });
    for sg in segs.items[i..] {
        body = cx.field(body, sg);
    }
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = nm, .span = v.span, .quiet = true };
    const lam = cx.mk(.{ .lambda = .{ .params = mem.dupe(cx.al(), ast.LambdaParam, &.{.{ .pattern = cap }}), .body = body } });
    return cx.call(cx.field(src, if (all_required) "nav_req_of" else "nav_of"), mem.dupe(cx.al(), *ast.Node, &.{lam}));
}

// 实体的字段带着叫 Embed 的属性（basalt-query 的值对象）、类型是结构体（或它的可空）：给那个结构体
fn embedded_struct(sf: StructField) ?*Type {
    var embed = false;
    for u in sf.udas {
        if (u.ty.data == .struct_ and u.ty.data.struct_.named.display == "Embed") embed = true;
    }
    if (!embed) return null;
    const t = if (sf.ty.data == .optional) sf.ty.data.optional else sf.ty;
    return if (t.data == .struct_) t else null;
}

// select 的一项：套着的对象（.stats = .{ .posts = u.posts.count(), … }）按叶子拆成一列一列（次序同字段，解码时按 #is_anon 拼回），别的是一列
fn flat_select(cx: *Cx, v: *ast.Node, ids: *RawList(u32)) void {
    if (entity_of(cx, v)) |et| { // 整个实体（.user = u、.company = u.company、嵌套投影的 select p）：展开成它的每一列（解码时按字段接着读回实体）
        for sf in et.data.struct_.fields.items {
            const item = cx.field(v, sf.name);
            if (embedded_struct(sf)) |vt| { // 值对象（basalt-query 的 @Embed）：它的每个字段一列（u.home.city …）
                for leaf in vt.data.struct_.fields.items {
                    ids.push(cx.al(), cx.ser(cx.field(item, leaf.name)));
                }
                continue;
            }
            ids.push(cx.al(), cx.ser(item));
        }
        return;
    }
    if (v.data == .call and cx.inline_depth < 16) { // 视图：post_card(p) 的体是 .{ … }——内联、展开成各列（basalt-query 按 @View 的字段读回）
        if (cx.inline_call(v.data.call)) |body| {
            if (body.data == .anon_init) {
                cx.inline_depth += 1;
                defer cx.inline_depth -= 1;
                flat_select(cx, body, ids);
                return;
            }
        }
    }
    if (v.data != .anon_init) {
        ids.push(cx.al(), cx.ser(v));
        return;
    }
    for x in v.data.anon_init {
        if (nested_query(x.value) != null) {
            rep(cx.b, "S002", x.value.span, $"a nested projection goes at the top level of select, not inside another object");
            cx.failed = true;
            continue;
        }
        flat_select(cx, x.value, ids);
    }
}

fn nested_query(v: *ast.Node) ?*ast.Node {
    if (v.data == .query) return v;
    if (v.data == .call and v.data.call.args.len == 1 and v.data.call.callee.data == .field) {
        const f = v.data.call.callee.data.field;
        if (f.name == "take" and f.base.data == .query) return f.base;
    }
    return null;
}

fn nested_item(cx: *Cx, it: ast.InitItem, terms: *RawList(ast.InitItem), count: *usize) ?*ast.Node {
    const b = cx.b;
    const qn = nested_query(it.value).!;
    const nq = qn.data.query;
    const c0 = &nq.clauses[0];
    const src = c0.expr ?? return null;
    const root_name = cx.vars.items[0];
    // 关系的基：select 的那个实体，或者外一层嵌套投影的范围变量（两层：.comments = from c in p.comments select …）
    var owner_src: ?*ast.Node = null;
    if (c0.kind == .from and src.data == .field and src.data.field.base.data == .ident) {
        const bn = src.data.field.base.data.ident;
        if (bn == root_name) owner_src = cx.src;
        for e in cx.extra.items {
            if (e.name == bn) owner_src = e.src;
        }
    }
    if (owner_src == null) {
        rep(b, "S002", qn.span, $"a nested projection reads a relation of the selected entity (or of the outer nested projection's row): from p in {root_name}.posts select …");
        cx.failed = true;
        return null;
    }
    if (nq.into != .none or nq.group_key != null) {
        rep(b, "S002", qn.span, $"a nested projection can't end with collect / group");
        cx.failed = true;
        return null;
    }
    const rel = src.data.field.name;
    if (count.* >= 4) { // 范围变量号 4..7 留给嵌套投影（ORM 的 check_tree 按 8 个算）
        rep(b, "S002", qn.span, $"a query has at most 4 nested projections");
        cx.failed = true;
        return null;
    }
    const vi = 4 + count.*;
    count.* += 1;
    const my_src = cx.call(cx.field(owner_src, "rel"), mem.dupe(cx.al(), *ast.Node, &.{cx.str(rel)}));
    cx.extra.push(cx.al(), .{ .name = c0.name, .idx = vi, .src = my_src });
    // LSP：关系名指到实体的 relations 那一项，内层的范围变量（p）有声明、类型是关系的目标实体（p.title 的字段也能查）
    var target: ?*Type = null;
    if (cx.chain_type(src.data.field.base)) |bt| {
        if (cx.relation_of(bt, rel)) |r| {
            cx.note_relation(src.data.field.name_span, rel, r);
            target = r.target;
        }
    }
    cx.lambda_vars.push(cx.al(), .{ .name = c0.name, .span = c0.name_span, .ty = target });
    defer _ = cx.lambda_vars.pop();
    if (b.x.c.w.opts.index != null and c0.name_span.end > c0.name_span.begin) {
        index_local_at(b, c0.name_span, c0.name_span, if (target) |t| fmt.alloc_print(cx.al(), $"{c0.name}: {tname(b, t)}") else c0.name);
    }
    const owner = cx.ser(src.data.field.base);
    const was_in = cx.in_nested; // 两层时外一层的要恢复
    const was_self = cx.nested_self;
    const was_outer = cx.nested_outer;
    cx.in_nested = true;
    cx.nested_self = c0.name;
    cx.nested_outer = cx.vars.items.len;
    defer {
        cx.in_nested = was_in;
        cx.nested_self = was_self;
        cx.nested_outer = was_outer;
    }
    var wheres = RawList(u32){};
    var orders = RawList(ast.InitItem){};
    for *c, i in nq.clauses, [0..) {
        if (i == 0) continue;
        switch (c.kind) {
            .where => wheres.push(cx.al(), cx.ser(c.expr.!)),
            .orderby => {
                for key in c.keys {
                    orders.push(cx.al(), cx.item("", cx.anon(&.{ cx.item("node", cx.int(cx.ser(key.expr))), cx.item("desc", cx.mk(.{ .bool_lit = key.desc })) })));
                }
            },
            else => {
                rep(b, "S002", c.span, $"a nested projection supports where and orderby (and select)");
                cx.failed = true;
            },
        }
    }
    const nsel = nq.select ?? {
        rep(b, "S002", nq.select_span, $"a nested projection needs 'select'");
        cx.failed = true;
        return null;
    };
    var ids = RawList(u32){};
    var body = nsel; // lambda 里的体：再一层的嵌套投影、关系上的聚合换成替身
    switch (nsel.data) {
        .anon_init => |its| {
            var new_items = RawList(ast.InitItem){};
            for x in its {
                var changed = x;
                if (nested_query(x.value) != null) { // 两层：子行里再有一对多的列表
                    changed.value = nested_item(cx, x, terms, count) ?? continue;
                } else {
                    flat_select(cx, x.value, &ids);
                    changed.value = select_stand_in(cx, x.value);
                }
                new_items.push(cx.al(), changed);
            }
            const nb = mem.create(cx.al(), ast.Node);
            nb.* = nsel.*;
            nb.data = .{ .anon_init = new_items.to_owned_slice(cx.al()) };
            body = nb;
        },
        else => {
            flat_select(cx, nsel, &ids); // select p：整个实体展开成列
            body = select_stand_in(cx, nsel);
        },
    }
    cx.extra.items = cx.extra.items[0 .. cx.extra.items.len - 1];
    terms.push(cx.al(), cx.item("", cx.anon(&.{
        cx.item("field", cx.str(it.name)),
        cx.item("owner", cx.int(owner)),
        cx.item("rel", cx.str(rel)),
        cx.item("var_", cx.int(vi)),
        cx.item("select", index_list(cx, ids.to_owned_slice(cx.al()))),
        cx.item("wheres", index_list(cx, wheres.to_owned_slice(cx.al()))),
        cx.item("orders", cx.addr(cx.anon(orders.to_owned_slice(cx.al())))),
        cx.item("limit", cx.int(if (qn != it.value) cx.ser(as_limit(cx, it.value.data.call.args[0])) + 1 else 0)),
    })));
    // 替身：源.rel("posts").nest(|p| => nsel)
    const cap = mem.create(cx.al(), ast.Capture);
    cap.* = .{ .name = c0.name, .span = c0.name_span, .quiet = true };
    const lam = cx.mk(.{ .lambda = .{ .params = mem.dupe(cx.al(), ast.LambdaParam, &.{.{ .pattern = cap }}), .body = body } });
    return cx.call(cx.field(my_src, "nest"), mem.dupe(cx.al(), *ast.Node, &.{lam}));
}

fn is_win_func(name: []const u8) bool {
    const names = [_][]const u8{ "row_number", "rank", "dense_rank", "count", "sum", "avg", "min", "max", "lag", "lead", "first_value", "last_value", "nth_value" };
    for x in names {
        if (x == name) return true;
    }
    return false;
}

// take(n) 的 n：字面量直接用，别的当 i64 参数（字面量的算式推不出类型）
fn as_limit(cx: *Cx, n: *ast.Node) *ast.Node {
    if (n.data == .int_lit) return n;
    return cx.as_i64(n);
}

// Tree.nodes 的元素们
fn node_items(cx: *Cx) []const ast.InitItem {
    var items = RawList(ast.InitItem){};
    for nd in cx.nodes.items {
        items.push(cx.al(), cx.item("", nd));
    }
    return items.to_owned_slice(cx.al());
}

// 构造 Tree 字面量里的 [n]u32 序号数组：&.{ 1, 2 }
fn index_list(cx: *Cx, ids: []const u32) *ast.Node {
    var items = RawList(ast.InitItem){};
    for i in ids {
        items.push(cx.al(), cx.item("", cx.int(i)));
    }
    return cx.addr(cx.anon(items.to_owned_slice(cx.al())));
}

pub fn query_sql(b: *Body, n: *ast.Node, q: *const ast.Query) *hir.Expr {
    const first = &q.clauses[0];
    var names = RawList([]const u8){};
    names.push(b.al(), first.name);
    var cx = Cx{ .b, .span = n.span, .src = first.expr.!, .vars = names, .clauses = q.clauses };
    const root_t = check(b, first.expr.!, null).ty;
    if (type_member(b.x.c.w, root_t, "Entity")) |m| cx.entity = m.ty;
    if (type_member(b.x.c.w, root_t, "Methods")) |m| cx.methods = m.ty;
    if (type_member(b.x.c.w, root_t, "Schema")) |m| cx.schema = m.ty; // query.NoSchema 没有 graph：照旧读实体上的 relations
    // collect count / sum / min / max / avg / first：Query 上的同名方法（聚合只剩一行一列、first 是 LIMIT 1）；别的收集器（list、map、set、last、any、all）和 group 在 SQL 源上还没有
    const agg: ?[]const u8 = switch (q.into) {
        .none => null,
        .count => "count",
        .sum => "sum",
        .min => "min",
        .max => "max",
        .avg => "avg",
        .first => "first",
        else => {
            rep(b, "S002", q.into_span, $"this collector isn't supported on a SQL source: use count, sum, min, max, avg or first (a query without 'collect' is run with the adapter, e.g. 'sqlite.fetch(…)')");
            return error_expr(b, n.span);
        },
    };
    if (q.group_key != null) {
        rep(b, "S002", q.into_span, $"end a grouped query on a SQL source with 'group … into g' and a 'select' (the older 'group … collect map(a)' form isn't supported)");
        return error_expr(b, n.span);
    }
    var wheres = RawList(u32){};
    var orders = RawList(ast.InitItem){};
    var joins = RawList(ast.InitItem){}; // Tree.joins 的元素
    var nullable = RawList(bool){}; // 每个范围变量在 lambda 里是不是 ?实体（left join 的右边、right join 前面的）：select 里它们的字段访问当 ?. 走
    nullable.push(cx.al(), false);
    var join_srcs = RawList(*ast.Node){}; // 连接的数据源表达式（run_join 的参数）
    var havings = RawList(u32){}; // group 以后的 where
    var group_key: ?*ast.Node = null; // group … by 键：键的表达式（分组前的范围变量上）
    var group_node: u32 = 0; // 键的节点号 + 1
    var group_keys = RawList(u32){}; // 多列的键：各列的节点号
    var group_mode: ?[]const u8 = null; // rollup / cube
    var group_names = RawList([]const u8){}; // 分组前的范围变量名
    for *c, i in q.clauses, [0..) {
        if (i == 0) continue;
        switch (c.kind) {
            .where => {
                if (cx.group_name != null) havings.push(cx.al(), cx.ser(c.expr.!)) else wheres.push(cx.al(), cx.ser(c.expr.!));
            },
            .group => { // group 值 by 键 into g：GROUP BY 键；以后的 where 是 HAVING、orderby / select 里用 g.key 和 g.count() / g.sum(|x| => …) 这些
                const gv = c.expr.!;
                const gv_ok = gv.data == .ident and cx.var_index(gv.data.ident) != null;
                if (gv_ok) cx.note_var_use(gv, gv.data.ident); // group o by …：o 的用处登记给 LSP
                if (cx.group_name != null or !gv_ok) {
                    rep(b, "S002", c.span, $"'group {n_text(b, gv.span)} by …': a query on a SQL source groups one of its range variables, once (group {cx.vars.items[0]} by … into g)");
                    cx.failed = true;
                    continue;
                }
                if (orders.items.len != 0) {
                    rep(b, "S002", c.span, $"'orderby' before 'group' means nothing in SQL: put it after 'group … into g' (order by g.key or an aggregate)");
                    cx.failed = true;
                    continue;
                }
                group_key = c.key_l.!;
                // grouping.rollup(.{ … }) / cube(.{ … })：小计、总计（GROUP BY ROLLUP / CUBE）；键是 .{ … } 时一列一列分组
                var kx = c.key_l.!;
                if (kx.data == .call and kx.data.call.args.len == 1 and kx.data.call.callee.data == .field and cx.is_module(kx.data.call.callee.data.field.base, "query.grouping")) {
                    const how = kx.data.call.callee.data.field.name;
                    if (how != "rollup" and how != "cube") {
                        rep(b, "S002", kx.span, $"query.grouping has rollup(.{{ … }}) and cube(.{{ … }})");
                        cx.failed = true;
                        continue;
                    }
                    group_mode = how;
                    code_index.index_callee(b, kx.data.call.callee);
                    kx = kx.data.call.args[0];
                    if (kx.data != .anon_init) {
                        rep(b, "S002", kx.span, $"rollup / cube take the key columns as .{{ .a = …, .b = … }}");
                        cx.failed = true;
                        continue;
                    }
                }
                if (kx.data == .anon_init) {
                    for it in kx.data.anon_init {
                        group_keys.push(cx.al(), cx.ser(it.value));
                        cx.group_fields.push(cx.al(), it.name);
                    }
                    group_node = group_keys.items[0] + 1;
                } else {
                    group_node = cx.ser(kx) + 1;
                }
                cx.group_name = c.name;
                cx.group_decl = c.name_span;
                cx.group_vars = cx.vars.items.len;
                for nm in cx.vars.items {
                    group_names.push(cx.al(), nm); // 键的 lambda 的参数：分组前的范围变量
                }
                cx.vars.items = cx.vars.items[0..1];
                cx.vars.items[0] = c.name; // 从这里起范围变量叫 g（也是 select 的 lambda 的参数名）
            },
            .from => { // 第二个 from：cross join（每一对；条件写在 where 里）——当 ON 恒真的内连接（拦截器的条件照常进 ON）
                const src = c.expr.!;
                const ok = is_source_expr(src) and is_sql_source(b, check(b, src, null).ty);
                if (!ok) {
                    rep(b, "S002", src.span, $"a second 'from' on a SQL source takes another SQL source (a name or a field)");
                    cx.failed = true;
                    continue;
                }
                cx.vars.push(cx.al(), c.name);
                cx.join_entities.push(cx.al(), if (type_member(b.x.c.w, check(b, src, null).ty, "Entity")) |m| m.ty else null);
                nullable.push(cx.al(), false);
                const vi = cx.vars.items.len - 1;
                const on = cx.push_node("boolean", &.{cx.item("n", cx.int(1))});
                joins.push(cx.al(), cx.item("", cx.anon(&.{ cx.item("var_", cx.int(vi)), cx.item("kind", cx.enum_of("inner")), cx.item("on", cx.int(on)) })));
                join_srcs.push(cx.al(), src);
                cx.join_srcs.push(cx.al(), src);
            },
            .join, .left_join, .right_join => { // join / left join / right join o in 另一个 SQL 源 on kl equals kr
                const src = c.expr.!;
                const ok = is_source_expr(src) and is_sql_source(b, check(b, src, null).ty);
                if (!ok) {
                    rep(b, "S002", src.span, $"a join on a SQL source takes another SQL source (a name or a field: 'join o in db.orders on …')");
                    cx.failed = true;
                    continue;
                }
                if (c.kind == .right_join) { // right join：前面的变量都可能没配上
                    for *nb in nullable.items {
                        nb.* = true;
                    }
                }
                cx.vars.push(cx.al(), c.name);
                cx.join_entities.push(cx.al(), if (type_member(b.x.c.w, check(b, src, null).ty, "Entity")) |m| m.ty else null);
                nullable.push(cx.al(), c.kind == .left_join);
                const vi = cx.vars.items.len - 1;
                const on = cx.bin("eq", c.key_l.!, c.key_r.!);
                joins.push(cx.al(), cx.item("", cx.anon(&.{ cx.item("var_", cx.int(vi)), cx.item("kind", cx.enum_of(if (c.kind == .left_join) "left" else if (c.kind == .right_join) "right" else "inner")), cx.item("on", cx.int(on)) })));
                join_srcs.push(cx.al(), src);
                cx.join_srcs.push(cx.al(), src);
            },
            .orderby => {
                for k in c.keys {
                    const id = cx.ser(k.expr);
                    orders.push(cx.al(), cx.item("", cx.anon(&.{ cx.item("node", cx.int(id)), cx.item("desc", cx.mk(.{ .bool_lit = k.desc })) })));
                }
            },
            else => {
                rep(b, "S002", c.span, $"this clause isn't supported on a SQL source yet (from, where, orderby, select)");
                cx.failed = true;
            },
        }
    }
    const sel = q.select ?? {
        rep(b, "S002", q.select_span, $"a query on a SQL source needs 'select'");
        return error_expr(b, n.span);
    };
    var select_ids = RawList(u32){};
    var nested = RawList(ast.InitItem){}; // Tree.nested 的元素
    var nested_count: usize = 0;
    var body = sel; // lambda 的体：select 的表达式；有嵌套投影时是换了替身的那份
    switch (sel.data) {
        .ident => |nm| {
            if (nm != first.name) select_ids.push(cx.al(), cx.ser(sel)); // select u：全部的列（空），别的变量不支持
        },
        .anon_init => |its| {
            var new_items = RawList(ast.InitItem){}; // lambda 里的 select 体（嵌套投影换成占位的替身）
            for it in its {
                if (nested_query(it.value) != null) {
                    const stand_in = nested_item(&cx, it, &nested, &nested_count) ?? continue;
                    var changed = it;
                    changed.value = stand_in;
                    new_items.push(cx.al(), changed);
                } else {
                    flat_select(&cx, it.value, &select_ids);
                    var changed = it;
                    changed.value = select_stand_in(&cx, it.value);
                    new_items.push(cx.al(), changed);
                }
            }
            const nb = mem.create(cx.al(), ast.Node); // 换了替身的那份（嵌套投影、关系上的聚合），位置同原来的
            nb.* = sel.*;
            nb.data = .{ .anon_init = new_items.to_owned_slice(cx.al()) };
            body = nb;
        },
        else => {
            flat_select(&cx, sel, &select_ids); // 一个值；视图（post_card(p)）、整个实体展开成各列
            body = select_stand_in(&cx, sel);
        },
    }
    if (cx.failed) return error_expr(b, n.span);

    // Tree 字面量
    var tree_items = RawList(ast.InitItem){};
    tree_items.push(cx.al(), cx.item("nodes", cx.addr(cx.anon(node_items(&cx)))));
    tree_items.push(cx.al(), cx.item("joins", cx.addr(cx.anon(joins.to_owned_slice(cx.al())))));
    if (nested_count != 0) tree_items.push(cx.al(), cx.item("nested", cx.addr(cx.anon(nested.to_owned_slice(cx.al())))));
    if (cx.scalars.items.len != 0) tree_items.push(cx.al(), cx.item("scalars", cx.addr(cx.anon(cx.scalars.to_owned_slice(cx.al())))));
    if (cx.filters.items.len != 0) tree_items.push(cx.al(), cx.item("rel_filters", cx.addr(cx.anon(cx.filters.to_owned_slice(cx.al())))));
    if (cx.windows.items.len != 0) tree_items.push(cx.al(), cx.item("windows", cx.addr(cx.anon(cx.windows.to_owned_slice(cx.al())))));
    if (group_node != 0) {
        tree_items.push(cx.al(), cx.item("group", cx.int(group_node)));
        if (group_keys.items.len != 0) tree_items.push(cx.al(), cx.item("group_keys", index_list(&cx, group_keys.to_owned_slice(cx.al()))));
        if (group_mode) |m| tree_items.push(cx.al(), cx.item("group_mode", cx.enum_of(m)));
        tree_items.push(cx.al(), cx.item("having", index_list(&cx, havings.to_owned_slice(cx.al()))));
    }
    tree_items.push(cx.al(), cx.item("wheres", index_list(&cx, wheres.to_owned_slice(cx.al()))));
    tree_items.push(cx.al(), cx.item("orders", cx.addr(cx.anon(orders.to_owned_slice(cx.al())))));
    tree_items.push(cx.al(), cx.item("select", index_list(&cx, select_ids.to_owned_slice(cx.al()))));
    const tree = cx.anon(tree_items.to_owned_slice(cx.al()));
    var params = RawList(ast.InitItem){};
    for p in cx.params.items {
        params.push(cx.al(), cx.item("", p));
    }
    // |u| => 选的值：结果类型从它来（select u 就是实体自己）
    var lparams = RawList(ast.LambdaParam){};
    for nm, i in cx.vars.items, [0..) {
        const cap = mem.create(cx.al(), ast.Capture);
        cap.* = .{ .name = nm, .span = cx.decl_span(nm) ?? (if (i == 0) first.name_span else n.span), .quiet = true }; // 范围变量：只用在 on / group 里也算用了
        lparams.push(cx.al(), .{ .pattern = cap });
    }
    const lam = cx.mk(.{ .lambda = .{ .params = lparams.to_owned_slice(cx.al()), .body = body } });
    const srcs = join_srcs.to_owned_slice(cx.al());
    const nulls = nullable.to_owned_slice(cx.al()); // 每个范围变量可不可空
    for nm, i in cx.vars.items, [0..) {
        if (nulls[i]) mark_opt(body, nm);
    }
    if (srcs.len > 2) {
        rep(b, "S002", n.span, $"a query on a SQL source joins at most two other sources so far");
        return error_expr(b, n.span);
    }
    var call_args = RawList(*ast.Node){};
    call_args.push(cx.al(), tree);
    call_args.push(cx.al(), cx.addr(cx.anon(params.to_owned_slice(cx.al()))));
    const wrapped = mem.alloc(cx.al(), *ast.Node, srcs.len); // 可空的连接源用 .left() 包一下（lambda 里是 ?实体）
    for js, k in srcs, [0..) {
        wrapped[k] = if (nulls[k + 1]) cx.call(cx.field(js, "left"), &.{}) else js;
    }
    var method: []const u8 = if (srcs.len == 0) "run_query" else if (srcs.len == 1) "run_join" else "run_join3";
    var main_src = if (nulls[0]) cx.call(cx.field(cx.src, "left"), &.{}) else cx.src; // 可空的数据源（right join 前面的）：lambda 里是 ?实体
    if (group_key) |gk| { // 分组：源.group_by(|o| => 键)（有 join：源.group_join(连接的源, |o, b| => 键)），select 的 lambda 的参数 g 是 GroupView（g.key、g.count() 的类型从它来）
        if (srcs.len > 1) {
            rep(b, "S002", n.span, $"'group' on a SQL source takes at most one 'join'");
            return error_expr(b, n.span);
        }
        const gnames = group_names.to_owned_slice(cx.al());
        var gparams = RawList(ast.LambdaParam){};
        for nm, i in gnames, [0..) {
            const gcap = mem.create(cx.al(), ast.Capture);
            gcap.* = .{ .name = nm, .span = cx.decl_span(nm) ?? (if (i == 0) first.name_span else n.span), .quiet = true };
            gparams.push(cx.al(), .{ .pattern = gcap });
        }
        const klam = cx.mk(.{ .lambda = .{ .params = gparams.to_owned_slice(cx.al()), .body = gk } });
        if (srcs.len == 0) {
            main_src = cx.call(cx.field(main_src, "grouped_by"), mem.dupe(cx.al(), *ast.Node, &.{klam}));
        } else {
            main_src = cx.call(cx.field(main_src, "group_join"), mem.dupe(cx.al(), *ast.Node, &.{ wrapped[0], klam }));
        }
        method = "run_query";
    } else {
        for w in wrapped {
            call_args.push(cx.al(), w);
        }
    }
    call_args.push(cx.al(), lam);
    if (cx.subs.items.len != 0) { // x in 子查询：子查询的计划当最后一个参数（as_sub：编译期的计划和它自己的参数）
        if (group_key != null) {
            rep(b, "S002", n.span, $"'in' a subquery isn't supported together with 'group' on a SQL source yet");
            return error_expr(b, n.span);
        }
        var subs = RawList(ast.InitItem){};
        for sq in cx.subs.items {
            subs.push(cx.al(), cx.item("", cx.call(cx.field(sq, "as_sub"), &.{})));
        }
        call_args.push(cx.al(), cx.addr(cx.anon(subs.to_owned_slice(cx.al()))));
    }
    var call_n = cx.call(cx.field(main_src, method), call_args.to_owned_slice(cx.al()));
    if (agg) |name| call_n = cx.call(cx.field(call_n, name), &.{});
    return check(b, call_n, null);
}

// 折好的常量结构体（struct_init）里叫 name 的字段的值；不是常量结构体、没有这个字段给 null
fn const_field(e: *hir.Expr, name: []const u8) ?*hir.Expr {
    if (e.data != .struct_init or e.ty.data != .struct_) return null;
    for f, i in e.ty.data.struct_.fields.items, [0..) {
        if (f.name == name and i < e.data.struct_init.len) return e.data.struct_init[i];
    }
    return null;
}

// Schema 的实参里 .{ .Owner = .{ .name = query.many(…) } } 那一项（App 起别名时记下的右边；没记下给 null）：LSP 跳到它、关系上的条件从它读
const SchemaItem = struct { item: ast.InitItem, unit: u32 };

fn schema_item(a: mem.Allocator, g: *Type, owner: []const u8, name: []const u8) ?SchemaItem {
    const nd = g.named() ?? return null;
    const init = nd.alias_init ?? return null;
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(a);
    ast.walk(a, init, &nodes);
    for n in nodes.items {
        if (n.data != .anon_init) continue;
        for it in n.data.anon_init {
            if (it.name != owner or it.value.data != .anon_init) continue;
            for r in it.value.data.anon_init {
                if (r.name == name) return .{ .item = r, .unit = nd.alias_unit };
            }
        }
    }
    return null;
}
