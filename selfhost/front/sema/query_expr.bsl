// SQL 查询的表达式 → 节点树（query_sql.bsl 调；树的约定在 basalt-query 的 query/sql/translate.bsl）：范围变量的列、关系、聚合、子查询，
// 参数收进 Cx.params。带属性的库函数和窗口在 query_fns.bsl，select 的替身和嵌套投影在 query_select.bsl

import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .code_index.{probing, probe_type};
import .hir;
import .query_probe;
import .spelling;
import .phrasebook;

// 子查询的条件（节点号）和排序（OrderTerm 字面量）
const SubClauses = struct { wheres: []const u32 = &.{}, orders: []ast.InitItem = &.{} };

pub const ExtraVar = struct { name: []const u8, idx: usize, src: ?*ast.Node = null }; // src：lambda 里它的替身的源（源.rel("posts")，两层的再 .rel("comments")）
// g.key、g.count(…)、g.key.year（part 是 year）写在哪
const GroupUse = struct {
    base: ast.Span,
    member: []const u8,
    at: ast.Span,
    part: []const u8 = "",
    part_at: ast.Span = .{}
};

// any / count 的 lambda 参数（LSP：声明在哪、是哪个实体）
pub const LambdaVar = struct { name: []const u8, span: ast.Span, ty: ?*Type };
// 实体的 relations 里的一项：声明（实体所在模块里的位置）、目标实体、写法（has_many(Post)）
pub const Relation = struct {
    decl: Span,
    target: ?*Type,
    shown: []const u8,
    required: bool = false,
    many: bool = false
}; // required：一定有目标（INNER JOIN，点出来的列不可空）；many：对着几行（一对多、多对多）

// 子查询读的表：rel 不空时 node 是关系的基（实体）的节点号；空的是 Cx.frees 的下标
pub const SubOwner = struct { node: u32, rel: []const u8, target: ?*Type };

// 范围变量的号分三段、互不相撞（表连得再多也一样）：0 起是各张表（from、join 的），紧跟着是 any / count 的 lambda 参数；
// nested_var_base 起是嵌套投影的内层变量；filter_var_base 起是关系上固定的条件的变量（编译期的校验不查这一段的字段：
// 条件函数在声明时查过了）。ORM 那边只按“比不比 filter_var_base 小”分，别名自己另排，号多大都不影响出的 SQL
pub const nested_var_base: usize = 1 << 16;
pub const filter_var_base: usize = 1 << 17;

pub const Homed = struct { node: *ast.Node, sym: *Symbol };

pub const Cx = struct {
    b: *Body,
    span: ast.Span,
    src: *ast.Node, // 数据源表达式
    entity: ?*Type = null, // 数据源的 Entity：字段名对着它查
    methods: ?*Type = null, // 数据源的 Methods：标准库的字符串方法在各方言里怎么写（同名的函数带着 @SqlFn）
    schema: ?*Type = null, // 数据源的 Schema（query.Schema(实体, 关系图)）：关系按它找；没有时读实体上的 relations
    path_depth: u8 = 0, // note_path 走到第几层直达关系
    filters: RawList(ast.InitItem) = .{}, // 用到的关系上固定的条件（Tree.rel_filters）：实体名、关系名、范围变量号、条件的节点
    filter_keys: RawList([]const u8) = .{}, // 记过的（实体名.关系名）
    remaps: RawList([2]usize) = .{}, // 序列化关系的条件时：范围变量号 [0] 写成 [1]（条件的变量用 filter_var_base 起的号）
    filter_next: usize = filter_var_base, // 下一个关系条件的变量号
    join_entities: RawList(?*Type) = .{}, // join 进来的各个源的 Entity（和 vars 里第 1 个起一一对应）：o.user_id 的字段名也对着它查、登记给 LSP
    join_srcs: RawList(*ast.Node) = .{}, // 同 join_entities：第 k 个连接的源表达式（lambda 里替身的源）
    nullable: []const bool = &.{}, // 各个范围变量在 lambda 里是不是 ?实体（同 query_sql.bsl 的 Plan.nullable）
    group_vars: usize = 1,
    shown: []const *Type = &.{}, // 正在翻的这个子句里各个范围变量的类型（没配上的可能是空的是 ?实体）：LSP 用；分组以后是空的
    group_params: RawList(ast.RangeParam) = .{}, // 分组以后各个 lambda 的参数 g、g 和它的成员用在哪：查完才知道 g 的类型（note_groups）
    group_uses: RawList(GroupUse) = .{},
    group_rows: []const *Type = &.{}, // 分组前各个范围变量在 lambda 里的类型（可空的源是 ?实体）
    inline_depth: u32 = 0, // 内联用户函数套了几层 // group 之前有几个范围变量（聚合的 lambda 收这么多个参数）
    group_name: ?[]const u8 = null, // group_by 以后：g 的名字（g.key、g.count() 等翻成 group_key / agg 节点）
    group_fields: RawList([]const u8) = .{}, // 多列的键（group p by .{ .a = …, .b = … }）：各列的名字（g.key.a 按它找第几列）
    group_decl: ast.Span = .{}, // 分组的 lambda 参数 g 写在哪（g 的用处登记给 LSP 时指过去）
    extra: RawList(ExtraVar) = .{}, // 嵌套投影的内层范围变量（号从 nested_var_base 起、每项一个；不是 lambda 的参数）
    vars: RawList([]const u8) = .{}, // 范围变量（from 的那个，加上 any / count 的 lambda 参数）
    lambda_vars: RawList(LambdaVar) = .{}, // 正在翻的 any / count 的 lambda 参数（LSP 用）
    nodes: RawList(*ast.Node) = .{},
    ints: RawList(bool) = .{}, // 和 nodes 一一对应：这个节点的值是整数（两边都是整数的除法是整除，MySQL 要写成 DIV）
    group_ints: RawList(bool) = .{}, // 分组的键（多列的是各列）是不是整数
    group_dates: RawList(?*Type) = .{}, // 分组的键（多列的是各列）是日期的：哪种日期（g.key - start、g.key.year 要知道）
    windows: RawList(ast.InitItem) = .{}, // win.row_number(…) 这些窗口函数（Tree.windows）
    rows: RawList(ast.InitItem) = .{}, // 聚合前面排好、取了一段的（Tree.rows）
    scalars: RawList(ast.InitItem) = .{}, // u.posts.select(|p| => 值).first() / .at(i) 这些标量子查询（Tree.scalars）
    subs: RawList(*ast.Node) = .{}, // x in 子查询：子查询的表达式（run_query 多给一个参数 &.{ q.as_sub(), … }，in_sub 节点按下标指过来）
    frees: RawList(*ast.Node) = .{}, // 子查询直接读的源（posts.any(|p| => p.user_id == u.id)：不靠关系）：Tree.frees 里按先后，换的表名另交给 run_query
    params: RawList(*ast.Node) = .{},
    homes: RawList(Homed) = .{}, // 贴进来的函数体里调的函数：在它自己的模块里查好的（这里不一定找得到这个名字，找到的也可能是另一个）
    bound: RawList([]const u8) = .{}, // subst 正走在哪些 lambda 里面：它们自己的参数（贴进来的体里 u.posts.count(|p| => …) 的 p）原样留着
    views: u32 = 0, // 这条查询里展开过几次视图（视图里选自己会没完没了：超过了就报）
    param_uses: usize = 0, // subst 换进去过几个参数（贴进来的一次调用里没有参数的，留给这里的普通表达式查，名字得在这里也是同一个）
    failed: bool = false,
    in_nested: bool = false, // 正在序列化嵌套投影的 where / order_by / select：外层的范围变量不在那条子查询里
    nested_self: []const u8 = "", // 那条嵌套投影自己的范围变量
    nested_outer: usize = 0, // vars 里这个下标以前的是外层的（后面的是条件里 any 的 lambda 参数）
    clauses: []const ast.QueryClause = &.{}, // 范围变量的声明处（from p / join o 里的名字）：用处登记给 LSP 时指过去

    @arena
    pub fn al(self: *Cx) mem.Allocator {
        return self.b.al();
    }

    // 合成出来的节点（字段、枚举字面量、字面量的字段名）的位置：查询开头的零长度位置。用整条查询的位置的话，LSP 的索引会把它们
    // 登记在查询开头（from 的位置被标成字段），盖掉真正的 from 关键字、select 后面的名字被标成枚举成员
    pub fn synth(self: *Cx) ast.Span {
        return .{ .begin = self.span.begin, .end = self.span.begin };
    }

    pub fn mk(self: *Cx, d: ast.Data) *ast.Node {
        const n = mem.create(self.al(), ast.Node);
        n.* = .{ .span = self.synth(), .data = d };
        return n;
    }

    pub fn ident(self: *Cx, name: []const u8) *ast.Node {
        return self.mk(.{ .ident = name });
    }

    pub fn field(self: *Cx, base: *ast.Node, name: []const u8) *ast.Node {
        return self.mk(.{ .field = .{ .base = base, .name = name, .name_span = self.synth() } });
    }

    pub fn enum_of(self: *Cx, name: []const u8) *ast.Node {
        return self.mk(.{ .enum_lit = name });
    }

    pub fn str(self: *Cx, s: []const u8) *ast.Node {
        return self.mk(.{ .string_lit = s });
    }

    pub fn int(self: *Cx, v: usize) *ast.Node {
        return self.mk(.{ .int_lit = fmt.alloc_print(self.al(), $"{v}") });
    }

    pub fn call(self: *Cx, callee: *ast.Node, args: []*ast.Node) *ast.Node {
        return self.mk(.{ .call = .{ .callee = callee, .args } });
    }

    pub fn addr(self: *Cx, x: *ast.Node) *ast.Node {
        return self.mk(.{ .unary = .{ .op = .amp, .operand = x } });
    }

    pub fn item(self: *Cx, name: []const u8, value: *ast.Node) ast.InitItem {
        return .{ .name, .name_span = self.synth(), .value };
    }

    pub fn anon(self: *Cx, items: []const ast.InitItem) *ast.Node {
        return self.mk(.{ .anon_init = mem.dupe(self.al(), ast.InitItem, items) });
    }

    // 一个节点：.{ .kind = .xxx, … }，返回它在数组里的序号
    pub fn push_node(self: *Cx, kind: []const u8, extra: []const ast.InitItem) u32 {
        var items = RawList(ast.InitItem){};
        items.push(self.al(), self.item("kind", self.enum_of(kind)));
        for e in extra {
            items.push(self.al(), e);
        }
        self.nodes.push(self.al(), self.anon(items.to_owned_slice(self.al())));
        self.ints.push(self.al(), kind == "int" or kind == "count");
        return (self.nodes.items.len - 1) as u32;
    }

    // 节点 id 的值是不是整数记下来，还给 id
    pub fn int_if(self: *Cx, id: u32, yes: bool) u32 {
        if (id < self.ints.items.len) self.ints.items[id] = yes;
        return id;
    }

    pub fn is_int(self: *Cx, id: u32) bool {
        return id < self.ints.items.len and self.ints.items[id];
    }

    // n 翻成了节点 id：是不是整数。外面的变量（参数）看它自己的类型
    fn int_value(self: *Cx, n: *ast.Node, id: u32) bool {
        if (self.is_int(id)) return true;
        if (self.uses_var(n) or n.data == .enum_lit or n.data == .null_lit) return false;
        const t = check(self.b, n, null).ty;
        return t.data == .int or t.data == .untyped_int;
    }

    // b.copies.flat_map(|c| => c.loans).count()：链上有没有展开下一层的
    fn flattens(c: ast.Call) bool {
        const f = if (c.callee.data is .field x) x else return false;
        return f.name in .{ "flat_map", "select_many" } or (if (f.base.data is .call inner) flattens(inner) else false);
    }

    // 从一个出过错的外面的变量起头（tree.any(…)，tree 自己前面没编成）：不接着报
    fn broken(self: *Cx, n: *const ast.Node) bool {
        return switch (n.data) {
            .call => |c| self.broken(c.callee),
            .field => |f| self.broken(f.base),
            .ident => |name| if (self.b.find_local(name)) |l| is_err(l.ty) else false,
            else => false,
        };
    }

    // win.row_number()、dates.hour(t)：模块里没有这个函数、参数个数不对——和 SQL 没关系，照平常的调用报
    fn miscalled(self: *Cx, n: *ast.Node, c: ast.Call) bool {
        const b = self.b;
        const f = if (c.callee.data is .field x) x else return false;
        const mod = if (f.base.data is .ident x) x else return false;
        if (b.find_local(mod) != null) return false;
        const at = b.x.c.symbols.items.index_where(|s| => s.kind == .module and s.name == mod) ?? return false;
        const unit = b.x.c.symbols.items[at].unit;
        if (unit == no_unit) return false;
        const s = exports(&b.x.c.w.mods[unit], f.name) ?? {
            const errors = b.x.c.w.errors;
            _ = check(b, c.callee, null);
            return b.x.c.w.errors != errors;
        };
        if (s.kind != .fn_) return false;
        const d = s.decl.!.data.fn_decl;
        var least: usize = 0;
        for p in d.params { if (p.value == null) least += 1; }
        if (c.args.len >= least and c.args.len <= d.params.len) return false;
        rep(
            b, "S010", n.span,
            $"'{mod}.{f.name}' takes {how_many(b, d.params, 0)}, got {c.args.len}{param_names(b, d.params, s.owner, 0, c.args, n)}"
        );
        doc_note(b, d, s.owner);
        return true;
    }

    // 翻不成 SQL 的调用，接在报错后面的一句：库里有同一件事的函数，或者这个类型上根本没有这个方法、这里叫别的名字
    fn other_way(self: *Cx, c: ast.Call) []const u8 {
        const name = called_name(c);
        if (spelling.sql_function(self.b.x.c, name)) |way| return way;
        if (flattens(c))
            return "; for rows two steps away, start from their table and come back: 'db.from(Loan).where(|l| => l.copy.book_id == b.id)'";
        if (c.callee.data != .field) return "";
        if (name in .{ "to_list", "to_slice", "to_array", "collect", "all" } and c.args.len == 0) // u.posts.select(…).to_list()
            return fmt.alloc_print(
                self.al(), $"; leave out '.{name}()': the related rows come along as they are, in '.items'"
            );
        const t = self.chain_type(c.callee.data.field.base) ?? return "";
        const plain = if (t.data == .optional) t.data.optional else t;
        if (phrasebook.written_here(plain, name)) |how|
            return fmt.alloc_print(self.al(), $"; {tname(self.b, plain)} has no method '{name}': {how}");
        const like = spelling.of_member(self.b.x.c, plain, name, false);
        if (like.len == 0 or like == name) return ""; // 有这个方法，只是翻不成 SQL
        return fmt.alloc_print(self.al(), $"; {tname(self.b, plain)} has no method '{name}', did you mean '{like}'?");
    }

    pub fn bad(self: *Cx, at: ast.Span, what: []const u8) void {
        if (!self.failed) rep(self.b, "S002", at, $"this can't be translated to SQL: {what}");
        self.failed = true;
    }

    pub fn fail(self: *Cx, at: ast.Span, what: fmt.Interp) void {
        if (!self.failed) rep(self.b, "S012", at, what);
        self.failed = true;
    }

    // 范围变量的用处（where / order_by / select 里的 p）：SQL 路径里它不是真的局部变量，直接按位置登记“用处 → from p 里的 p”，
    // LSP 才有它的着色、悬停、跳转和引用（内存路径里它是真的局部变量，自己登记）
    pub fn note_var_use(self: *Cx, n: *ast.Node, name: []const u8) void {
        if (self.b.x.c.w.opts.index == null) return;
        if (self.lambda_var(name)) |lv| {
            index_local_at(self.b, n.span, lv.span, name, self.var_type(name));
            return;
        }
        const decl = self.decl_span(name) ?? return;
        index_local_at(self.b, n.span, decl, name, self.var_type(name));
    }

    // 链上各个 lambda 的参数：第一次写的是声明，后面同名的指着它；悬停都带着类型。clause：只登记这个子句里的
    // （类型跟着子句变：连表多出来的、连完可能是空的、分组以后是 g），不给是全部
    pub fn note_params(self: *Cx, q: *const ast.Query, clause: ?usize = null) void {
        if (self.b.x.c.w.opts.index == null) return;
        for x in q.params {
            if (clause != null and x.clause != clause) continue;
            if (clause != null and self.group_name != null) self.group_params.push(self.al(), x)
            else index_local_at(self.b, x.at, x.first, x.name, self.var_type(x.name));
        }
    }

    // 范围变量在这个子句里的类型（连进来的、嵌套的 lambda 的也是）；分组的 g 还不知道，是 null
    fn var_type(self: *Cx, name: []const u8) ?*Type {
        if (self.lambda_var(name)) |lv| return lv.ty;
        const i = self.var_index(name) ?? return null;
        if (self.group_name != null and name == self.group_name) return null;
        const rows = if (self.group_name != null) self.group_rows else self.shown;
        if (i < rows.len) return if (is_err(rows[i])) null else rows[i];
        if (i == 0) return self.entity;
        return if (i <= self.join_entities.items.len) self.join_entities.items[i - 1] else null;
    }

    // 分组的 g：整条查询查完才知道它是哪种（组的视图，t）。参数、用处、成员照它登记，和平常的代码一样；没查成的（t 是 null）只说是什么
    pub fn note_groups(self: *Cx, t: ?*Type) void {
        if (self.b.x.c.w.opts.index == null) return;
        const name = self.group_name ?? return;
        const shown = if (t != null) name else fmt.alloc_print(self.al(), $"{name}: the groups of the query");
        for x in self.group_params.items { index_local_at(self.b, x.at, x.first, shown, t); }
        for u in self.group_uses.items {
            if (self.group_decl.end > self.group_decl.begin) index_local_at(self.b, u.base, self.group_decl, shown, t);
            const key = if (t != null and u.member == "key") self.index_part(t, "key", u.at) else null;
            if (key == null and !(t != null and self.index_aggregate(t, u.member, u.at)))
                index_builtin(
                    self.b.x.c, self.b.at(u.at),
                    if (u.member == "key") "g.key: the group's key"
                        else fmt.alloc_print(self.al(), $"g.{u.member}(…): {u.member} over the group"),
                    if (u.member == "key") .field else .method, self.b.at(u.at)
                );
            if (u.part.len != 0 and (key == null or self.index_part(key, u.part, u.part_at) == null))
                self.note_part(u.part_at, "a column of the group's key");
        }
    }

    // t 的字段 name 用在 at：登记，给它的类型
    fn index_part(self: *Cx, t: *Type, name: []const u8, at: ast.Span) ?*Type {
        if (t.data != .struct_) return null;
        const i = t.data.struct_.field_index(name) ?? return null;
        index_member(self.b.x.c, self.b.at(at), t, name, false, .{});
        return t.data.struct_.fields.items[i].ty;
    }

    // 组上的聚合 g.count()、g.sum(…)：指到库里那个方法
    fn index_aggregate(self: *Cx, t: *Type, name: []const u8, at: ast.Span) bool {
        const c = self.b.x.c;
        const nd = t.named() ?? return false;
        if (nd.generic_fns.get(name)) |f| {
            index_generic_use(c, self.b.at(at), f, nd.unit, true);
            return true;
        }
        index_fn_use(c, self.b.at(at), method_of(c.w, t, name) ?? return false);
        return true;
    }

    // g.key / g.count() / g.sum(…)：先记着，查完再登记（note_groups）
    pub fn note_group_use(
        self: *Cx,
        base: *ast.Node,
        member: []const u8,
        at: ast.Span,
        part: []const u8 = "",
        part_at: ast.Span = .{}
    ) void {
        if (self.b.x.c.w.opts.index == null) return;
        self.group_uses.push(self.al(), .{ .base = base.span, .member, .at, .part, .part_at });
    }

    pub fn lambda_var(self: *Cx, name: []const u8) ?LambdaVar {
        var i = self.lambda_vars.items.len;
        while (i > 0) {
            i -= 1;
            if (self.lambda_vars.items[i].name == name) return self.lambda_vars.items[i];
        }
        return null;
    }

    // 实体类型 t 叫 name 的关系：数据源带着 Schema 时是 Schema.graph.<实体名>.<name>（query.many(Post, …) 落成的 Relation 常量），
    // 不然是实体上 relations 里的那一项（pub const relations = comptime .{ .posts = has_many(Post, …) }）；不是关系给 null
    pub fn relation_of(self: *Cx, t: *Type, name: []const u8) ?Relation {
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
            return .{
                .decl = .{ .unit = unit, .begin = it.name_span.begin, .end = it.name_span.end },
                .target,
                .shown = if (shown.len > 60) shown[0..60] else shown,
                .many = shown.starts_with("has_many") or shown.starts_with("many_to_many")
            };
        }
        return null;
    }

    // Schema 的关系图里 t 的 name：图是编译期的常量（放着类型），取出来就是折好的 struct_init，按字段名一层层找
    pub fn schema_relation(self: *Cx, g: *Type, t: *Type, name: []const u8) ?Relation {
        const owner_name = (t.named() ?? return null).display;
        const graph = type_member_value(self.b, g, "graph", self.span, .{}, null);
        const owner = const_field(graph, owner_name) ?? return null;
        const r = const_field(owner, name) ?? return null;
        const te = const_field(r, "target") ?? return null;
        const target: ?*Type = if (te.data == .type_value and te.data.type_value.data == .struct_) te.data.type_value
            else null;
        const tn = if (target) |x| tname(self.b, x) else "?";
        const entry = schema_item(self.al(), g, owner_name, name);
        if (entry) |en| {
            self.note_filter(owner_name, name, en, t, target);
            self.note_path(g, t, en);
        }
        const decl: Span = if (entry) |en| .{
            .unit = en.unit,
            .begin = en.item.name_span.begin,
            .end = en.item.name_span.end
        }
            else r.span;
        const req = if (const_field(r, "required")) |q| q.data == .bool_ and q.data.bool_ else false;
        return .{
            .decl = decl,
            .target,
            .shown = fmt.alloc_print(self.al(), $"{owner_name}.{name} → {tn}"),
            .required = req,
            .many = if (const_field(r, "kind")) |k| is_tag(k, "has_many") or is_tag(k, "many_to_many") else false
        };
    }

    // 直达关系（query.path(Post, query.via(.users, .shown))）：路上每一段自己固定的条件也要记下，运行时连那一段时并进去。
    // 一段段走过去就行——每一段的 schema_relation 自己记。直达套直达、绕回自己的最多走 8 层
    fn note_path(self: *Cx, g: *Type, t: *Type, en: SchemaItem) void {
        const call = en.item.value;
        if (call.data != .call or call.data.call.args.len < 2 or callee_name(call) != "path") return;
        const via = call.data.call.args[1];
        if (via.data != .call or self.path_depth >= 8) return;
        self.path_depth += 1;
        defer self.path_depth -= 1;
        var cur = t;
        for seg in via.data.call.args {
            if (seg.data != .enum_lit) return;
            const r = self.schema_relation(g, cur, seg.data.enum_lit) ?? return;
            cur = r.target ?? return;
        }
    }

    // 关系上固定的条件（query.many(Post, .{ .to = .user_id, .where = big_post })：条件是一个体只有一句 return 的函数）：
    // 第一次用到这个关系时把函数内联、参数换成一个专用的范围变量，序列化成节点，记进 Tree.rel_filters（运行时连这个关系时并进 ON / 子查询的条件）
    pub fn note_filter(
        self: *Cx, owner: []const u8, name: []const u8, en: SchemaItem, owner_t: *Type, target_t: ?*Type
    ) void {
        const call = en.item.value;
        if (call.data != .call or call.data.call.args.len < 2) return;
        const cname = callee_name(call);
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
            self.bad(
                fspan,
                if (on) "many_on / one_on take a function of both rows: fn under(d: Dept, c: Dept) bool { return c.path.starts_with(d.path); }"
                    else "a relation's 'where' is a function of the target row: fn big(p: Post) bool { return p.amount > 100; }"
            );
            return;
        }
        const f = d.data.fn_decl;
        self.b.x.c.w.borrow(f);
        var ret: ?*ast.Node = null;
        if (f.body) |body| {
            if (body.data == .block
                    and body.data.block.stmts.len == 1
                    and body.data.block.stmts[0].data == .return_expr)
                ret = body.data.block.stmts[0].data.return_expr;
        }
        const r = ret ?? {
            self.bad(fspan, "a relation's 'where' function is one 'return' of a condition (it's turned into SQL)");
            return;
        };
        // 参数换成专用的范围变量（目标行；many_on / one_on 还有主人那一行），序列化时号写成 filter_var_base 起的
        const tvar_name = fmt.alloc_print(self.al(), $"__rel_t{self.filter_next}");
        const oname = fmt.alloc_print(self.al(), $"__rel_o{self.filter_next}");
        const targ = self.mk(.{ .ident = tvar_name });
        const args = if (on) mem.dupe(self.al(), *ast.Node, &.{ self.mk(.{ .ident = oname }), targ })
            else mem.dupe(self.al(), *ast.Node, &.{targ});
        const cond = subst(self, &self.b.x.c.w.mods[s.owner], r, f.params, args) ?? {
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
        self.filters.push(
            self.al(),
            self.item(
                "",
                self.anon(&.{
                    self.item("owner", self.str(owner)), self.item("rel", self.str(name)),
                    self.item("var_", self.int(vi)), self.item("owner_var", self.int(ovi)),
                    self.item("cond", self.int(node))
                })
            )
        );
    }

    // LSP：关系名（u.posts 的 posts）登记成指到实体 relations 里那一项
    pub fn note_relation(self: *Cx, span: ast.Span, name: []const u8, r: Relation) void {
        if (self.b.x.c.w.opts.index == null or span.end <= span.begin) return;
        index_builtin(
            self.b.x.c, self.b.at(span), fmt.alloc_print(self.al(), $"relation {name} = {r.shown}"), .field, r.decl
        );
    }

    // 范围变量在 from / join 子句里写名字的位置（lambda 的参数、LSP 的跳转都指它）
    pub fn decl_span(self: *Cx, name: []const u8) ?ast.Span {
        for c in self.clauses {
            if (c.name == name and c.name_span.end > c.name_span.begin) return c.name_span;
        }
        return null;
    }

    pub fn var_index(self: *Cx, name: []const u8) ?usize {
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

    // 条件、值里的子查询读哪张表：范围变量上的关系（u.posts，JSON 列里的数组也是这种写法），或者别的一个源（posts、db.from(Post)：不靠关系，
    // 和外层的行怎么对上写在 lambda 里）；都不是给 null
    pub fn sub_owner(self: *Cx, x: *ast.Node) ?SubOwner {
        if (x.data == .field and self.uses_var(x)) {
            const rel = x.data.field;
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
            return .{ .node = self.ser(rel.base), .rel = rel.name, .target = target };
        }
        const t = self.free_source(x) ?? return null;
        var at = self.frees.items.len; // 同一个名字（top3）用几次算一个
        if (x.data is .ident name) {
            for y, i in self.frees.items, [0..) { if (y.data == .ident and y.data.ident == name) at = i; }
        }
        if (at == self.frees.items.len) self.frees.push(self.al(), x);
        return .{
            .node = at as u32,
            .rel = "",
            .target = if (type_member(self.b.x.c.w, t, "Entity")) |m| m.ty else null
        };
    }

    // x 是一个和范围变量无关的 SQL 源：一张表，或者结果行是结构体的另一条查询（const first = db.from(Post).where(…)）。给它的类型
    pub fn free_source(self: *Cx, x: *ast.Node) ?*Type {
        if (!root_shape(self.b, x) or self.has_var(x)) return null;
        const t = check(self.b, x, null).ty;
        if (is_err(t) or !is_sql_source(self.b, t)) return null;
        const w = self.b.x.c.w;
        if (type_member(w, t, "Row") == null) return t;
        const m = type_member(w, t, "Entity") ?? return null; // 一列的查询是值：x in ids
        const row = m.ty ?? return null;
        return if (row.data == .struct_) t else null;
    }

    // 源的写法（名字、字段、它们上面的方法调用）里有没有范围变量
    fn has_var(self: *Cx, x: *ast.Node) bool {
        return switch (x.data) {
            .ident => |name| self.var_index(name) != null,
            .field => |f| self.has_var(f.base),
            .call => |c| self.has_var(c.callee),
            else => false,
        };
    }

    // 子树里有没有用到范围变量
    pub fn uses_var(self: *Cx, n: *ast.Node) bool {
        switch (n.data) {
            .ident => |name| return self.var_index(name) != null,
            .field => |f| return self.uses_var(f.base),
            .binary => |x| return self.uses_var(x.lhs) or self.uses_var(x.rhs),
            .unary => |x| return self.uses_var(x.operand),
            .call => |c| {
                if (self.uses_var(c.callee)) return true;
                if (window_at(self, c) != null) return true; // win.count(win.over()) 这种不带列的也翻成 SQL
                if (free_agg(self, c)) return true; // posts.count()：别的表上的子查询
                if (is_sql_fn(self, c.callee)) return true; // 参数里没有列也交给库里算：库里才有的函数，内存里的体只是占位，跑它会静默地错
                for a in c.args {
                    if (self.uses_var(a)) return true;
                }
                return false;
            },
            .as_expr => |x| return self.uses_var(x.value),
            .unwrap_error => |x| return self.uses_var(x),
            .typed_init => |x| {
                for it in x.items { if (self.uses_var(it.value)) return true; }
                return false;
            },
            .builtin_call => |x| { // #sqrt(m.x) 这些：参数用到范围变量就整个翻成 SQL
                for a in x.args {
                    if (self.uses_var(a)) return true;
                }
                return false;
            },
            .index => |x| return self.uses_var(x.base) or self.uses_var(x.index),
            .in_expr => |x| return self.uses_var(x.value) or self.uses_var(x.set),
            .slice => |x| return self.uses_var(x.base)
                or self.uses_var(x.lo)
                or (if (x.hi) |h| self.uses_var(h) else false),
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
    pub fn chain_type(self: *Cx, n: *ast.Node) ?*Type {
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
                return self.text_call_type(c);
            },
            .slice => |x| return self.text_of(x.base), // 子串接着取子串
            .index => |x| { // JSON 列里的数组取一项（t.items[0].name）：元素的类型，后面的字段照样登记
                const bt = self.chain_type(x.base) ?? return null;
                return if (bt.data == .slice) bt.data.slice.elem
                    else if (bt.data == .array) bt.data.array.elem
                    else null;
            },
            .unwrap_error => |x| return self.chain_type(x),
            .binary => |x| return if (x.op == .question2) self.text_of(x.lhs)
                ?? self.text_of(x.rhs) ?? self.chain_type(x.lhs)
                else null, // (t.title ?? "")[0..2]
            .if_expr => |x| return if (x.otherwise) |other| self.chain_type(x.then) ?? self.chain_type(other) else null, // (if (…) a else b).len
            .field => |f| {
                if (probing(self.b.x.c, f.name)) { // LSP 的补全
                    query_probe.in_row(self, f.base);
                    self.failed = true;
                    return null;
                }
                if (self.group_name) |g| {
                    if (self.of_key(f) or (f.base.data == .ident and f.base.data.ident == g)) return self.key_date(f);
                }
                const bt = self.chain_type(f.base) ?? return null;
                if (f.name == "len" and is_string(bt)) return self.b.tt().usize_t(); // p.t.trim().len as i64
                if (bt.data == .struct_) {
                    if (bt.data.struct_.field_index(f.name)) |i| {
                        member_use(self.b, f.name_span, bt, f.name, false); // 用户写的 p.age：字段名登记给 LSP（着色、跳转、悬停）
                        const ft = bt.data.struct_.fields.items[i].ty;
                        return if (ft.data == .optional) ft.data.optional else ft;
                    }
                }
                if (bt.data is .union_ ut) { // 多态的值对象（p.method.card.card_no）：变体的载荷
                    if (ut.variant_index(f.name)) |i| {
                        member_use(self.b, f.name_span, bt, f.name, false);
                        return ut.variants.items[i].payload;
                    }
                    self.fail(f.name_span, $"'{tname(self.b, bt)}' has no variant '{f.name}'");
                    return null;
                }
                if (self.relation_of(bt, f.name)) |r| { // u.company.name：导航到关系的目标实体，往下接着查字段
                    self.note_relation(f.name_span, f.name, r);
                    return r.target;
                }
                if (self.schema == null and type_member(self.b.x.c.w, bt, "relations") != null) return null;
                self.fail(f.name_span, $"{tname(self.b, bt)} has no field \'{f.name}'");
                return null;
            },
            else => return null,
        }
    }

    // n 是文字时给文字的类型（后面能接着取子串），不是给 null
    fn text_of(self: *Cx, n: *ast.Node) ?*Type {
        if (n.data == .string_lit) return self.b.tt().slice(self.b.tt().u8_t(), true);
        const t = self.chain_type(n) ?? return null;
        return if (is_string(t)) t else null;
    }

    // 分组以后的 g.key、g.key.day 是哪种日期（按天分组）；不是日期、和 g 没关系的是 null
    fn key_date(self: *Cx, f: ast.FieldExpr) ?*Type {
        const g = self.group_name ?? return null;
        const several = self.group_fields.items;
        if (f.base.data == .ident and f.base.data.ident == g)
            return if (f.name == "key" and several.len == 0) self.group_dates.items[0] else null;
        if (!self.of_key(f)) return null;
        return self.group_dates.items[several.index_of(f.name) ?? return null];
    }

    // g.key.xxx：xxx 是键里的一列（或者键那个日期的一部分）
    fn of_key(self: *Cx, f: ast.FieldExpr) bool {
        if (f.base.data != .field) return false;
        const k = f.base.data.field;
        return k.name == "key" and k.base.data == .ident and k.base.data.ident == self.group_name;
    }

    // 结果还是文字的方法和函数：x.trim()、x.to_upper_ascii(a)、x.replace(…)、fmt.alloc_print(…)
    fn text_call_type(self: *Cx, c: ast.Call) ?*Type {
        if (gives_text(self, c.callee)) return self.b.tt().slice(self.b.tt().u8_t(), true);
        if (c.callee.data != .field) return null;
        const f = c.callee.data.field;
        if (f.name == "alloc_print" and f.base.data == .ident and f.base.data.ident == "fmt")
            return self.b.tt().slice(self.b.tt().u8_t(), true);
        if (!self.uses_var(f.base)) return null;
        for m in ([_][]const u8{
            "trim", "trim_start", "trim_end", "to_lower_ascii", "to_upper_ascii", "replace", "repeat", "pad_start",
            "pad_end"
        }) {
            if (m == f.name) return self.text_of(f.base);
        }
        return null;
    }

    // 参数：范围变量以外的表达式，值运行时取（走源的 param 转成 Value）。可空的 x.! 传 x 本身（null 就是 SQL 的 NULL）：
    // 参数在跑查询之前一起取值，f.title == null or p.title.starts_with(f.title.!) 里 null 的那一截在计划时才折掉，先解开会 panic
    pub fn param(self: *Cx, n0: *ast.Node) u32 {
        var n = n0;
        if (n.data == .unwrap_error and check(self.b, n.data.unwrap_error, null).ty.data == .optional)
            n = n.data.unwrap_error;
        if (n.data == .ident or n.data == .binary or n.data == .unary) { // const two = 2：没写类型的常量按 i64 / f64 送
            const t = check(self.b, n, null).ty;
            if (t.data == .untyped_int) n = self.as_i64(n);
            if (t.data == .untyped_float)
                n = self.mk(.{ .as_expr = .{ .value = n, .ty = self.mk(.{ .ident = "f64" }) } });
        }
        self.params.push(self.al(), self.call(self.field(self.src, "param"), mem.dupe(self.al(), *ast.Node, &.{n})));
        return self.push_node("param", &.{self.item("n", self.int(self.params.items.len - 1))});
    }

    // 标量子查询：一对多关系里排好序的第一行（first）/ 第 i 行（at(i)，i 是整数字面量、从 0 数）的一个值，没有就是 NULL——
    // (SELECT 值 FROM 目标 WHERE 外键 = 父键 [AND 条件] [ORDER BY …] LIMIT 1 OFFSET i)；内层的范围变量同 any 的 lambda 参数
    pub fn scalar_sub(self: *Cx, qn: *ast.Node, c: ast.Call) u32 {
        const step = c.callee.data.field;
        self.note_step(
            step.name_span,
            if (step.name == "first") "first(): the value in the first row (a scalar subquery)"
                else "at(i): the value in row i (a scalar subquery)"
        );
        const nq = qn.data.query;
        const c0 = &nq.clauses[0];
        const src = c0.expr ?? {
            self.bad(
                qn.span,
                "a subquery used as a value reads a relation of a range variable: u.posts.select(|p| => …).first()"
            );
            return 0;
        };
        const from = (if (c0.kind == .from) self.sub_owner(src) else null) ?? {
            self.bad(
                qn.span,
                "a subquery used as a value reads a relation of a range variable, or another source: u.posts.select(|p| => …).first()"
            );
            return 0;
        };
        const target = from.target;
        var offset = self.mk(.{ .int_lit = "0" }); // 第几行（从 0 数）：整数字面量（主查询的计划在编译期定，OFFSET 要是常量）
        if (c.args.len == 1) {
            if (c.args[0].data == .int_lit) offset = c.args[0]
            else self.bad(c.args[0].span, "at(i) takes an integer literal");
        }
        const vi = self.vars.items.len;
        self.vars.push(self.al(), c0.name);
        self.lambda_vars.push(self.al(), .{ .name = c0.name, .span = c0.name_span, .ty = target });
        self.note_params(nq);
        const terms = self.sub_clauses(nq);
        var value: u32 = 0;
        if (nq.select) |sel| {
            if (sel.data == .anon_init) self.bad(sel.span, "a scalar subquery selects one value")
            else value = self.ser(sel);
        } else {
            self.bad(qn.span, "a subquery used as a value needs a select(|p| => …)");
        }
        self.lambda_vars.pop();
        self.vars.items = self.vars.items[0..vi];
        self.scalars.push(self.al(), self.item("", self.anon(&.{
            self.item("owner", self.int(from.node)),
            self.item("rel", self.str(from.rel)),
            self.item("var_", self.int(vi)),
            self.item("value", self.int(value)),
            self.item("wheres", index_list(self, terms.wheres)),
            self.item("orders", self.addr(self.anon(terms.orders))),
            self.item("offset", offset),
        })));
        const id = self.push_node("scalar_sub", &.{self.item("n", self.int(self.scalars.items.len - 1))});
        return self.int_if(id, self.is_int(value));
    }

    // 聚合的值是不是整数：个数总是，和、最小、最大同里面的值，平均不是
    fn int_agg(self: *Cx, name: []const u8, value: u32) bool {
        if (name == "count" or name == "count_distinct") return true;
        return (name == "sum" or name == "sum_distinct" or name == "min" or name == "max") and self.is_int(value);
    }

    // 子查询里的条件和排序，各成节点
    fn sub_clauses(self: *Cx, q: *const ast.Query) SubClauses {
        var wheres = RawList(u32){};
        var orders = RawList(ast.InitItem){};
        for *cl in q.clauses[1..] {
            switch (cl.kind) {
                .where => wheres.push(self.al(), self.ser(cl.expr.!)),
                .orderby => {
                    for key in cl.keys {
                        orders.push(self.al(), self.item("", self.anon(&.{
                            self.item("node", self.int(self.ser(key.expr))),
                            self.item("desc", self.mk(.{ .bool_lit = key.desc }))
                        })));
                    }
                },
                else => self.bad(cl.span, "a subquery used as a value supports where, order_by and select"),
            }
        }
        return .{ .wheres = wheres.to_owned_slice(self.al()), .orders = orders.to_owned_slice(self.al()) };
    }

    // 嵌套投影的子查询里：name 是不是外层的范围变量（select 的实体、外一层嵌套投影的变量）
    pub fn outer_name(self: *Cx, name: []const u8) bool {
        for v, i in self.vars.items, [0..) {
            if (v == name) return i < self.nested_outer;
        }
        for e in self.extra.items {
            if (e.name == name) return name != self.nested_self;
        }
        return false;
    }

    // x as i64（合成的算式当参数时要有类型：字面量的算式推不出来）
    pub fn as_i64(self: *Cx, x: *ast.Node) *ast.Node {
        return self.mk(.{ .as_expr = .{ .value = x, .ty = self.mk(.{ .ident = "i64" }) } });
    }

    // 整数字面量的节点
    pub fn int_node(self: *Cx, v: usize) u32 {
        return self.push_node("int", &.{self.item("n", self.int(v))});
    }

    // 拼接：acc 后面接上 x（第一段就是 x 自己）
    pub fn concat_with(self: *Cx, acc: ?u32, x: u32) u32 {
        const a = acc ?? return x;
        return self.call_node("concat", a, x);
    }

    // 是不是一条查询的值（basalt-query 的 Query：有 as_sub）：一条查询，或者存着查询的变量
    pub fn is_subquery(self: *Cx, n: *ast.Node) bool {
        if (n.data == .query) return true;
        if (n.data != .ident and n.data != .field) return false;
        if (n.data == .ident and self.var_index(n.data.ident) != null) return false;
        if (self.uses_var(n)) return false;
        const t = check(self.b, n, null).ty;
        return !is_err(t) and method_of(self.b.x.c.w, t, "as_sub") != null;
    }

    // x in 子查询：子查询只选一个值（不是整行、不是几列）——写在这里的看 select，存在变量里的看结果行的类型
    pub fn one_column_query(self: *Cx, n: *ast.Node) bool {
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
    pub fn bin_ids(self: *Cx, op: []const u8, a: u32, bb: u32) u32 {
        return self.push_node("bin", &.{
            self.item("op", self.enum_of(op)), self.item("a", self.int(a)), self.item("b", self.int(bb))
        });
    }

    // 白名单里的函数：一个参数时 b = a
    pub fn call_node(self: *Cx, func: []const u8, a: u32, bb: u32) u32 {
        const id = self.push_node("call", &.{
            self.item("func", self.enum_of(func)), self.item("a", self.int(a)), self.item("b", self.int(bb))
        });
        if (func == "abs") return self.int_if(id, self.is_int(a));
        if (func == "coalesce" or func == "least" or func == "greatest")
            return self.int_if(id, self.is_int(a) and self.is_int(bb));
        return self.int_if(id, is_date_part(func) or int_func(func));
    }

    // x 是 Date / DateTime 时给它的类型：字段链（e.at）、加减和方法接着写的（e.at.add_hours(2).add_minutes(30)、r.day + 1）、
    // if / ?? 的结果；没用到列的（外面的变量、常量、time.Date.of(…)）照平常查出来的类型。漏认一种就会当普通的减号写进 SQL、
    // 悄悄算错：tools/fuzz_expr.py（basalt-query）随机写了对拍
    pub fn date_type_of(self: *Cx, x: *ast.Node) ?*Type {
        if (!self.uses_var(x)) {
            if (x.data in .{ .int_lit, .float_lit, .string_lit, .null_lit, .enum_lit, .anon_init }) return null;
            const t = trial_type(self.b, x);
            return if (is_date_type(t)) t else null;
        }
        switch (x.data) {
            .binary => |y| {
                if (y.op == .question2) return self.date_type_of(y.lhs) ?? self.date_type_of(y.rhs);
                if (y.op not in .{ .plus, .minus } or self.date_type_of(y.rhs) != null) return null; // 两个日期相减是天数
                return self.date_type_of(y.lhs);
            },
            .if_expr => |y| return if (y.otherwise) |other| self.date_type_of(y.then) ?? self.date_type_of(other)
                else null,
            .call => |c| return self.date_call_type(c),
            else => {
                const t = self.chain_type(x) ?? return null;
                return if (is_date_type(t)) t else null;
            },
        }
    }

    // 调用的结果是哪种日期：d.add_days(n)、t.date()、g.max(|v| => v.day)、win.lag(v.day, …)、dates.trunc_date(d, .week)、自己的函数
    fn date_call_type(self: *Cx, c: ast.Call) ?*Type {
        if (c.callee.data is .field f) {
            if (f.base.data == .ident and self.group_name != null and f.base.data.ident == self.group_name) {
                if ((f.name != "min" and f.name != "max") or c.args.len != 1 or c.args[0].data != .lambda) return null;
                const lam = c.args[0].data.lambda;
                const mark = self.extra.items.len;
                defer self.extra.items = self.extra.items[0..mark];
                for p, i in lam.params, [0..) { self.extra.push(self.al(), .{ .name = p.pattern.name, .idx = i }); }
                return self.date_type_of(lam.body ?? return null);
            }
            if (f.name.starts_with("add_") or f.name == "start_of") return self.date_type_of(f.base);
            if (f.name in .{ "date", "time_of_day" } and c.args.len == 0) { // o.at.date()：从这里起是 Date
                const m = method_of(self.b.x.c.w, self.date_type_of(f.base) ?? return null, f.name) ?? return null;
                return (m.ty ?? return null).data.function.ret;
            }
            if (self.uses_var(f.base)) return null;
        }
        const s = callee_symbol(self, c.callee) ?? return null;
        const d = s.decl ?? return null;
        if (d.data != .fn_decl) return null;
        if (!s.generic) {
            resolve(&self.b.x.c.w.mods[s.owner], s);
            const ret = ((s.func ?? return null).ty ?? return null).data.function.ret;
            const t = if (ret.data == .optional) ret.data.optional else ret;
            return if (is_date_type(t)) t else null;
        }
        // 泛型的（lag(v: $T, o: Over) ?T）：返回的就是哪个参数的类型
        var ret = d.data.fn_decl.ret ?? return null;
        if (ret.data == .optional_type) ret = ret.data.optional_type;
        if (ret.data != .ident) return null;
        for p, i in d.data.fn_decl.params, [0..) {
            const t = p.ty ?? continue;
            if (t.data == .infer_type and t.data.infer_type == ret.data.ident and i < c.args.len)
                return self.date_type_of(c.args[i]);
        }
        const home = &self.b.x.c.w.mods[s.owner]; // 因为别的参数才是泛型的（dates.trunc(d, comptime unit)）：返回类型写着名字
        const named = lookup(home, ret.data.ident, home.at(ret.span)) ?? return null;
        const t = named.ty ?? return null;
        return if (is_date_type(t)) t else null;
    }

    // 日期的 - 和 +：照 std.core.time 的运算符。以前当普通的加减写进 SQL，SQLite 上是两段文字相减，悄悄得 0（2026-12-30）
    fn date_math(self: *Cx, n: *ast.Node, x: ast.Binary) ?u32 {
        const minus = x.op == .minus;
        const from = self.date_type_of(x.lhs) ?? (if (minus) self.date_type_of(x.rhs) else null) ?? return null; // 减去的是日期：左边一定也是
        const ts = from.data.struct_.field_index("hour") != null;
        if (self.date_type_of(x.rhs)) |other| {
            if (!minus or other != from) return null; // 平常的类型检查会报
            if (ts) {
                self.bad(
                    n.span,
                    "one time from another is a Duration, which SQL has no value for: 'earlier.seconds_until(later)' is the whole seconds between them"
                );
                return 0;
            }
            const l = self.ser(x.lhs);
            const r = self.ser(x.rhs);
            return self.int_if(
                self.bin_ids("sub", self.call_node("to_days", l, l), self.call_node("to_days", r, r)), true
            );
        }
        var by = x.rhs;
        if (ts) { // 加一段时间：秒数在这边算好当参数
            if (self.uses_var(by)) {
                self.bad(
                    n.span,
                    "a Duration made from a column can't be written in SQL: 't.add_seconds(row.seconds)' adds that many seconds"
                );
                return 0;
            }
            const secs = self.mk(.{ .binary = .{
                .op = .slash, .lhs = self.field(by, "ns"), .rhs = self.mk(.{ .int_lit = "1000000000" }),
                .op_span = n.span
            } });
            by = self.as_i64(secs);
        }
        const l = self.ser(x.lhs);
        const r = self.ser(by);
        return self.call_node(
            if (ts) "ts_add_seconds" else "add_days", l, if (minus) self.bin_ids("sub", self.int_node(0), r) else r
        );
    }

    // 日期的方法翻成节点：时分秒的加减都换成加秒（ts_add_seconds，n 乘好）、年换成 12 个月；Date 的差是 to_days 相减；不认识的给 null
    pub fn date_call(self: *Cx, f: ast.FieldExpr, c: ast.Call, t: *Type) ?u32 {
        const nm = f.name;
        const ts = date_name(t) == "DateTime";
        if (date_name(t) == "TimeOfDay") return null; // 只有时、分、秒，没有翻得成 SQL 的方法
        if (c.args.len == 0) {
            if (nm == "to_days" and !ts) {
                const a = self.ser(f.base);
                return self.call_node("to_days", a, a);
            }
            if (nm == "date" and ts) { // 按天分组：三个方言的 trunc_day 给的就是日期
                const a = self.ser(f.base);
                return self.call_node("trunc_day", a, a);
            }
            if (nm == "time_of_day" and ts) {
                const a = self.ser(f.base);
                return self.call_node("ts_time_of_day", a, a);
            }
            if (nm == "day_of_year" or nm == "weekday") {
                const a = self.ser(f.base);
                return self.call_node(nm, a, a);
            }
            return null;
        }
        if (c.args.len != 1) return null;
        const arg = c.args[0];
        if (nm == "start_of" and arg.data == .enum_lit) { // 那一周、那个月、那一年的开头（时刻还能到天、时、分）
            const unit = arg.data.enum_lit;
            const day = unit == "week" or unit == "month" or unit == "year";
            if (!day and (!ts or unit != "day" and unit != "hour" and unit != "minute")) return null;
            const a = self.ser(f.base);
            return self.call_node(fmt.alloc_print(self.al(), $"{if (ts) "ts_trunc_" else "trunc_"}{unit}"), a, a);
        }
        const per: []const u8 = if (nm == "add_seconds") "1"
            else if (nm == "add_minutes") "60"
            else if (nm == "add_hours") "3600"
            else if (nm == "add_days" and ts) "86400"
            else "";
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
            return self.int_if(self.bin_ids("sub", to, from), true);
        }
        return null;
    }

    // 比较的一边：另一边是枚举的列、这边写 .名字 时，成员名对着枚举查；枚举写了 DbType（存成员的数值）的把数值也带上（b = 1），
    // 是普通的列还是 JSON 里的字段（那里一直存名字）由 basalt-query 渲染时挑
    fn side(self: *Cx, n: *ast.Node, other: *ast.Node) u32 {
        if (n.data != .enum_lit) return self.ser(n);
        const name = n.data.enum_lit;
        const t = self.chain_type(other) ?? return self.ser(n);
        if (probing(self.b.x.c, name)) probe_type(self.b.x.c, t, true); // 补全：打到一半的 .名字
        if (t.data != .enum_) return self.ser(n);
        const i = t.data.enum_.member_index(name) ?? {
            self.fail(n.span, $"{tname(self.b, t)} has no member \'{name}'");
            return 0;
        };
        if (name_span_at_end(self.b, n.span, name)) |at| member_use(self.b, at, t, name, false); // LSP：跳到枚举的那个成员
        const w = self.b.x.c.w;
        if (type_member(w, t, "DbType") == null) return self.ser(n);
        if (method_of(w, t, "to_db") != null) {
            self.bad(n.span, "this enum has its own to_db: write the member with its type (Status.name)");
            return 0;
        }
        const v = t.data.enum_.members.items[i].value;
        const digits = self.mk(.{ .int_lit = fmt.alloc_print(self.al(), $"{if (v < 0) -v else v}") });
        return self.push_node("text", &.{
            self.item("s", self.str(name)), self.item("b", self.int(1)),
            self.item("n", if (v < 0) self.mk(.{ .unary = .{ .op = .minus, .operand = digits } }) else digits)
        });
    }

    pub fn bin(self: *Cx, op: []const u8, l: *ast.Node, r: *ast.Node) u32 {
        const a = self.side(l, r);
        const bb = self.side(r, l);
        if (!is_arith(op)) return self.bin_ids(op, a, bb);
        const whole = self.int_value(l, a) and self.int_value(r, bb);
        return self.int_if(self.bin_ids(if (whole and op == "div") "idiv" else op, a, bb), whole);
    }

    pub fn ser(self: *Cx, n: *ast.Node) u32 {
        if (!self.uses_var(n)) return self.constant(n);
        switch (n.data) {
            .ident => |name| {
                self.note_var_use(n, name);
                if (self.in_nested and self.outer_name(name)) {
                    rep(
                        self.b, "S002", n.span,
                        $"a nested projection runs as its own query and can't read the outer row's '{name}': filter the outer query, or select the value next to the list"
                    );
                    self.failed = true;
                }
                var vn = self.var_index(name).!;
                for rm in self.remaps.items {
                    if (rm[0] == vn) vn = rm[1];
                }
                const kind = self.leaf_kind(n); // 不是一行、就是一个值的：JSON 数组的元素（tags.any(|x| => x == "vip")），按它的类型取
                if (kind == 0) return self.push_node("var_", &.{self.item("n", self.int(vn))});
                const id = self.push_node("var_", &.{ self.item("n", self.int(vn)), self.item("b", self.int(kind)) });
                return self.int_if(id, kind == 2);
            },
            .unwrap_error => |x| return self.ser(x), // t.title.!：SQL 里就是那一列（NULL 照 SQL 的规矩传下去）
            .istring => |parts| return self.concat_parts(parts, true), // $"用户 {u.name}，{u.age} 岁"
            .as_expr => |x| { // u.age as f64：CAST(… AS 各家的类型名)；整数 / 浮点 / 文本（[]const u8）/ 十进制
                const kind = cast_kind(x.ty) ?? {
                    self.bad(n.span, "'as' in a query converts to an integer, a float, a decimal or []const u8");
                    return 0;
                };
                const v = self.ser(x.value);
                return self.call_node(kind, v, v);
            },
            .field => |f| return self.field_expr(n, f),
            .index => |x| { // p.settings.tags[0]：JSON 列里数组的第几个元素（下标是整数字面量，接在路径后面；没有这个元素是 NULL）
                if (x.index.data != .int_lit) {
                    self.bad(x.index.span, "an index into a JSON array in a query is an integer literal");
                    return 0;
                }
                const base = self.ser(x.base);
                const kind = self.leaf_kind(n);
                const id = self.push_node("field", &.{
                    self.item("a", self.int(base)), self.item("s", self.str(x.index.data.int_lit)),
                    self.item("n", self.int(kind))
                });
                return self.int_if(id, kind == 2);
            },
            .if_expr => |x0| { // if (c) a else b：CASE WHEN c THEN a ELSE b END（没有 else 的翻不了）
                const x = self.without_capture(x0);
                if (x.otherwise) |other| {
                    if (x.capture == null and x.else_capture == null) {
                        const c = self.ser(x.cond);
                        const t = self.side(x.then, other);
                        const e = self.side(other, x.then);
                        const id = self.push_node("cond", &.{
                            self.item("a", self.int(c)), self.item("b", self.int(t)), self.item("n", self.int(e))
                        });
                        return self.int_if(id, self.int_value(x.then, t) and self.int_value(other, e));
                    }
                }
            },
            .binary => |x| {
                const is_null_rhs = x.rhs.data == .null_lit;
                switch (x.op) {
                    .eq_eq => {
                        if (is_null_rhs)
                            return self.push_node("is_null", &.{self.item("a", self.int(self.ser(x.lhs)))});
                        return self.bin("eq", x.lhs, x.rhs);
                    },
                    .bang_eq => {
                        if (is_null_rhs)
                            return self.push_node("is_not_null", &.{self.item("a", self.int(self.ser(x.lhs)))});
                        return self.bin("ne", x.lhs, x.rhs);
                    },
                    .lt => return self.bin("lt", x.lhs, x.rhs),
                    .lt_eq => return self.bin("le", x.lhs, x.rhs),
                    .gt => return self.bin("gt", x.lhs, x.rhs),
                    .gt_eq => return self.bin("ge", x.lhs, x.rhs),
                    .kw_and => return self.bin("and_", x.lhs, x.rhs),
                    .kw_or => return self.bin("or_", x.lhs, x.rhs),
                    .plus => return self.date_math(n, x) ?? self.bin("add", x.lhs, x.rhs),
                    .minus => return self.date_math(n, x) ?? self.bin("sub", x.lhs, x.rhs),
                    .star => return self.bin("mul", x.lhs, x.rhs),
                    .slash => return self.bin("div", x.lhs, x.rhs),
                    .percent => return self.bin("mod", x.lhs, x.rhs),
                    .question2 => return self.call_node("coalesce", self.side(x.lhs, x.rhs), self.side(x.rhs, x.lhs)), // a ?? b：COALESCE(a, b)
                    else => {},
                }
            },
            .in_expr => |x| return self.in_expr(x),
            .unary => |x| {
                if (x.op == .bang) return self.push_node("not", &.{self.item("a", self.int(self.ser(x.operand)))});
                if (x.op == .minus) {
                    const zero = self.int_node(0);
                    const v = self.ser(x.operand);
                    return self.int_if(self.bin_ids("sub", zero, v), self.is_int(v));
                }
            },
            .slice => |x| if (self.slice_expr(x)) |r| return r,
            .builtin_call => |bc| { // 数学的内建：#sqrt(x) / #floor / #pow(x, y) / #atan2(y, x) …（同名的 SQL 函数；内存里是 llvm 的同名内建）
                if (math_func(bc.name, bc.args.len)) |func| {
                    const x = self.ser(bc.args[0]);
                    return self.call_node(func, x, if (bc.args.len == 2) self.ser(bc.args[1]) else x);
                }
            },
            .call => |c| {
                if (c.callee.data is .field f) if (probing(self.b.x.c, f.name)) { // u.posts.探针(…)、dates.探针(…)
                    if (self.uses_var(f.base)) {
                        _ = self.chain_type(c.callee);
                    } else {
                        _ = expr(self.b, c.callee, null);
                    }
                    self.failed = true;
                    return 0;
                };
                if (self.call_expr(n, c)) |r| return r;
            },
            else => {},
        }
        if (!self.failed and !self.broken(n) and !(n.data == .call and self.miscalled(n, n.data.call))) {
            const way = if (n.data == .call) self.other_way(n.data.call) else "";
            rep(self.b, "S002", n.span, $"this can't be translated to SQL: {n_text(self.b, n.span)}{way}");
        }
        self.failed = true;
        return 0;
    }

    // 没用到列的：字面量直接写进 SQL，别的（外面的变量、算式）在 basalt 里算好当参数
    // if (e.parent) |p| … p.name … else b：换成 if (e.parent != null) … e.parent.name … else b（自己定的 2026-12-30）
    fn without_capture(self: *Cx, x: ast.If) ast.If {
        const c = x.capture ?? return x;
        if (x.else_capture != null or x.otherwise == null or c.by_ref or c.destructure) return x;
        var out = x;
        out.capture = null;
        out.cond = self.mk(.{ .binary = .{
            .op = .bang_eq,
            .op_span = x.cond.span,
            .lhs = x.cond,
            .rhs = self.mk(.null_lit)
        } });
        out.cond.span = x.cond.span;
        out.then = ast.clone(self.al(), x.then);
        const t = self.chain_type(x.cond);
        const held = if (t) |y| (if (y.data == .optional) y.data.optional else y) else null;
        const indexed = self.b.x.c.w.opts.index != null;
        if (indexed and c.name != "_") index_local_at(self.b, c.span, c.span, c.name, held, .local);
        self.put_for(out.then, c, x.cond, if (indexed) held else null);
        return out;
    }

    // n 里叫 c 的名字都换成 with；里层的 lambda 又起了这个名字的不进去
    fn put_for(self: *Cx, n: *ast.Node, c: *const ast.Capture, with: *const ast.Node, t: ?*Type) void {
        if (n.data is .ident name) {
            if (name != c.name) return;
            if (self.b.x.c.w.opts.index != null) index_local_at(self.b, n.span, c.span, c.name, t, .local);
            n.data = with.data;
            return;
        }
        if (n.data is .lambda f) if (f.params.any(|p| => p.pattern.name == c.name)) return;
        var kids: RawList(*ast.Node) = .{};
        ast.children(self.al(), n, &kids);
        for k in kids.items { self.put_for(k, c, with, t); }
    }

    pub fn constant(self: *Cx, n: *ast.Node) u32 {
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
                    return self.push_node("int", &.{self.item(
                        "n",
                        self.mk(.{ .unary = .{ .op = .minus, .operand = lit } })
                    )});
                }
                if (x.op == .minus and x.operand.data == .float_lit) {
                    const lit = self.mk(.{ .float_lit = x.operand.data.float_lit });
                    return self.push_node("float_lit", &.{self.item(
                        "f",
                        self.mk(.{ .unary = .{ .op = .minus, .operand = lit } })
                    )});
                }
                return self.param(n);
            },
            else => return self.param(n),
        }
    }

    // 插值字符串：文字和洞一段段拼起来（SQLite / PG 的 ||，MySQL 的 CONCAT）；as_text：洞先转成文本
    pub fn concat_parts(self: *Cx, parts: []const ast.IStringPart, as_text: bool) u32 {
        // 只有一段（$"{t.stars}"）时没有拼接替它转成文字
        var exprs: usize = 0;
        var words: usize = 0;
        for part in parts {
            if (part.expr != null) exprs += 1;
            words += part.text.len;
        }
        const alone = exprs == 1 and words == 0;
        var acc: ?u32 = null;
        for part in parts {
            if (part.text.len != 0)
                acc = self.concat_with(acc, self.push_node("text", &.{self.item("s", self.str(part.text))}));
            if (part.expr) |e| {
                if (part.spec.len != 0) {
                    self.bad(part.span, "a query can't format with a spec here: write {x} without ':…'");
                    return 0;
                }
                const v = self.ser(e);
                const t = self.chain_type(e);
                const is_text = t != null and is_string(t);
                // 本来就是文字的列不转：MySQL 的 CAST 会把列的排序规则换成连接的，再和别的列比就报错
                const turn = (as_text or alone) and !(is_text and (self.uses_var(e) or !as_text));
                acc = self.concat_with(acc, if (turn) self.call_node("cast_text", v, v) else v);
            }
        }
        return acc ?? self.push_node("text", &.{self.item("s", self.str(""))});
    }

    // JSON 列里取值时叶子的类型（1 文本、2 整数、3 浮点、4 布尔，别的 0）：PostgreSQL / MySQL 要按它转类型
    pub fn leaf_kind(self: *Cx, n: *ast.Node) usize {
        const t = self.chain_type(n) ?? return 0;
        if (is_string(t)) return 1;
        return switch (t.data) {
            .int => 2,
            .float => 3,
            .bool_ => 4,
            else => 0,
        };
    }

    // 字段：列、分组的键、日期的一部分、文字的长度、JSON 列里的路径
    pub fn field_expr(self: *Cx, n: *ast.Node, f: ast.FieldExpr) u32 {
        if (self.group_name != null and probing(self.b.x.c, f.name)) { // LSP 的补全：g.探针、g.key.探针
            query_probe.in_row(self, f.base);
            self.failed = true;
            return 0;
        }
        if (self.group_name) |g| {
            // 键就是一个日期（按天分组）：g.key.month 往下当日期的一部分
            const day = self.group_fields.items.len == 0 and self.group_dates.items[0] != null and is_date_part(f.name);
            // g.key.a：多列的键里的一列（n = 第几列 + 1）
            if (self.of_key(f) and !day) {
                self.note_group_use(f.base.data.field.base, "key", f.base.data.field.name_span, f.name, f.name_span);
                for nm, i in self.group_fields.items, [0..) {
                    if (nm != f.name) continue;
                    const id = self.push_node("group_key", &.{self.item("n", self.int(i + 1))});
                    return self.int_if(id, self.group_ints.items[i]);
                }
                self.bad(n.span, "the group key has no such column");
                return 0;
            }
            if (f.base.data == .ident and f.base.data.ident == g) {
                self.note_group_use(f.base, f.name, f.name_span);
                if (f.name == "key") {
                    if (self.group_fields.items.len != 0) {
                        // 不是写的 g.key：没写 select 的分组，默认给整个键
                        const one = self.group_fields.items[0];
                        self.bad(n.span, if (self.b.x.c.span_text(self.b.at(n.span)).ends_with("key"))
                            fmt.alloc_print(
                                self.al(), $"a key of several columns is read a column at a time: {g}.key.{one}"
                            )
                            else fmt.alloc_print(
                                self.al(),
                                $"groups by several columns need a 'select' that says what each row is: 'select(|g| => .{{ .{one} = g.key.{one}, .n = g.count() }})'"
                            ));
                        return 0;
                    }
                    return self.int_if(self.push_node("group_key", &.{}), self.group_ints.items[0]);
                }
                self.bad(
                    n.span,
                    "after group_by take g.key or an aggregate: g.count(), g.sum(|x| => …), g.min(…), g.max(…), g.avg(…)"
                );
                return 0;
            }
        }
        // d.year / month / day（DateTime 还有 hour / minute / second）：取日期的一部分
        if (is_date_part(f.name)) {
            const t = self.date_type_of(f.base);
            if (t != null and has_part(t, f.name)) {
                self.note_part(f.name_span, fmt.alloc_print(self.al(), $"{f.name}: this part of the date"));
                const a = self.ser(f.base);
                return self.call_node(f.name, a, a);
            }
        }
        // s.len：字节数（同内存里的 len）
        if (f.name == "len") {
            if (self.chain_type(f.base)) |bt| {
                if (is_string(bt)) {
                    self.note_part(f.name_span, "len: the number of bytes");
                    const a = self.ser(f.base);
                    return self.call_node("octet_length", a, a);
                }
            }
        }
        if ((f.base.data == .if_expr or f.base.data == .binary or f.base.data == .as_expr)
                and self.chain_type(f.base) == null) {
            self.bad(
                f.name_span,
                "in a query only a row, a relation, a date and a JSON column have fields (and a text its 'len')"
            );
            return 0;
        }
        const base = self.ser(f.base);
        const kind = self.leaf_kind(n);
        const id = self.push_node("field", &.{
            self.item("a", self.int(base)), self.item("s", self.str(f.name)), self.item("n", self.int(kind))
        });
        return self.int_if(id, kind == 2);
    }

    // x in 数组：参数要的是切片，换成 数组[0..]
    fn whole_list(self: *Cx, set: *ast.Node) *ast.Node {
        if (check(self.b, set, null).ty.data != .array) return set;
        return self.mk(.{ .slice = .{ .base = set, .lo = self.mk(.{ .int_lit = "0" }), .hi = null } });
    }

    // x in [lo..hi)：区间翻成比较；x in .{ a, b }：逐个比相等；x in ids（运行时的切片）：IN (…)，切片当一个参数、渲染时展开；x in 子查询
    // v 在不在这个区间里
    fn within(self: *Cx, v: u32, r: ast.Range) u32 {
        var parts: ?u32 = null;
        if (r.lo) |lo| parts = self.bin_ids(if (r.open_left) "gt" else "ge", v, self.ser(lo));
        if (r.hi) |hi| {
            const c2 = self.bin_ids(if (r.inclusive) "le" else "lt", v, self.ser(hi));
            parts = if (parts) |p1| self.bin_ids("and_", p1, c2) else c2;
        }
        return parts ?? self.push_node("boolean", &.{self.item("n", self.int(1))});
    }

    pub fn in_expr(self: *Cx, x: ast.InExpr) u32 {
        const v = self.ser(x.value);
        var cond: u32 = 0;
        if (x.set.data == .range) {
            cond = self.within(v, x.set.data.range);
        } else if (x.set.data is .anon_init items) { // x in .{ a, b, c }：同普通代码，x = a OR x = b OR x = c（列出的按 x 的类型落地，枚举写 .名字）
            var any: ?u32 = null;
            for it in items {
                if (it.name.len != 0 or it.spread) {
                    self.bad(it.value.span, "'in .{ … }' takes a list of values");
                    return 0;
                }
                const one = if (it.value.data is .switch_range r) self.within(v, r)
                    else self.bin("eq", x.value, it.value);
                any = if (any) |old| self.bin_ids("or_", old, one) else one;
            }
            cond = any ?? self.push_node("boolean", &.{self.item("n", self.int(0))});
        } else if (self.is_subquery(x.set)) { // x in 子查询（另一条 SQL 源上的查询）
            if (!self.one_column_query(x.set)) {
                rep(
                    self.b, "S002", x.set.span,
                    $"the subquery after 'in' selects exactly one value (.select(|p| => p.id)), not a row or several columns"
                );
                self.failed = true;
                return 0;
            }
            if (self.as_exists(x)) |e| {
                const found = self.ser(e);
                return if (x.negated) self.push_node("not", &.{self.item("a", self.int(found))}) else found;
            }
            self.subs.push(self.al(), x.set);
            return self.push_node("in_sub", &.{
                self.item("a", self.int(v)), self.item("n", self.int(self.subs.items.len - 1)),
                self.item("b", self.int(if (x.negated) 1 else 0))
            });
        } else {
            if (self.uses_var(x.set)) {
                self.bad(
                    x.set.span,
                    "on a SQL source 'in' takes a range or a list of values from outside the query (x in ids)"
                );
                return 0;
            }
            return self.push_node("in_many", &.{
                self.item("a", self.int(v)), self.item("b", self.int(self.ser(self.whole_list(x.set)))),
                self.item("n", self.int(if (x.negated) 1 else 0))
            });
        }
        return if (x.negated) self.push_node("not", &.{self.item("a", self.int(cond))}) else cond;
    }

    // 子查询里用到外面那行的 IN：a.code in same.where(|x| => x.city_code == a.city.code).select(|x| => x.code) 照
    // same.where(…).any(|x| => x.code == a.code) 翻（EXISTS；NOT IN 是 NOT EXISTS，子查询里有 NULL 时也和内存里的一样）。
    // 没用到外面的、分组或连接过的是 null（独立的子查询，只算一次）
    fn as_exists(self: *Cx, x: ast.InExpr) ?*ast.Node {
        if (x.set.data != .query) return null;
        const q = x.set.data.query;
        const row = q.clauses[0];
        const picked = q.select ?? return null;
        var parts = RawList(*ast.Node){};
        defer parts.deinit(self.al());
        for c in q.clauses { if (c.expr) |e| ast.walk(self.al(), e, &parts); }
        ast.walk(self.al(), picked, &parts);
        var outer = false;
        for n in parts.items {
            if (n.data is .ident name) outer = outer or (name != row.name and self.var_index(name) != null);
        }
        if (!outer) return null;
        var wheres = RawList(ast.QueryClause){};
        defer wheres.deinit(self.al());
        for c, i in q.clauses, [0..) {
            if (i != 0 and c.kind != .where and c.kind != .orderby) return null; // 没有 take：排不排一样，去掉
            if (c.kind != .orderby) wheres.push(self.al(), c);
        }
        var rows = row.expr ?? return null;
        if (wheres.items.len > 1) {
            const whole = mem.create(self.al(), ast.Query);
            whole.* = q.*;
            whole.clauses = mem.dupe(self.al(), ast.QueryClause, wheres.items);
            whole.select = self.mk(.{ .ident = row.name });
            rows = self.mk(.{ .query = whole });
        }
        const cap = mem.create(self.al(), ast.Capture);
        cap.* = .{ .name = row.name, .span = row.name_span, .quiet = true };
        return self.call(self.field(rows, "any"), mem.dupe(self.al(), *ast.Node, &.{self.mk(.{ .lambda = .{
            .params = mem.dupe(self.al(), ast.LambdaParam, &.{.{ .pattern = cap }}),
            .body = self.mk(.{ .binary = .{ .op = .eq_eq, .op_span = self.synth(), .lhs = picked, .rhs = x.value } })
        } })}));
    }

    // s[i..j] / s[i..]：按字符的 substr(s, i + 1, j - i)（只有 ASCII 时和内存里按字节切的一样）；不是文字时是 null
    pub fn slice_expr(self: *Cx, x: ast.SliceExpr) ?u32 {
        if (self.chain_type(x.base)) |bt| {
            if (is_string(bt)) {
                // 起点、长度没用到列时在 basalt 里算好、当一个 i64 参数（SQL 里写 $1 + $2，PostgreSQL 认不出两个类型未知的参数相加）
                const str_n = self.ser(x.base);
                const one = self.mk(.{ .int_lit = "1" });
                const start = if (self.uses_var(x.lo))
                    self.push_node("bin", &.{
                        self.item("op", self.enum_of("add")), self.item("a", self.int(self.ser(x.lo))),
                        self.item("b", self.int(self.int_node(1)))
                    })
                else
                    self.ser(self.as_i64(self.mk(.{ .binary = .{
                        .op = .plus,
                        .op_span = .{},
                        .lhs = x.lo,
                        .rhs = one
                    } })));
                var len: u32 = 0; // 节点号 + 1，0 是到结尾
                if (x.hi) |h| {
                    len = 1 + if (self.uses_var(h) or self.uses_var(x.lo))
                        self.push_node("bin", &.{
                            self.item("op", self.enum_of("sub")), self.item("a", self.int(self.ser(h))),
                            self.item("b", self.int(self.ser(x.lo)))
                        })
                    else
                        self.ser(self.as_i64(self.mk(.{ .binary = .{
                            .op = .minus,
                            .op_span = .{},
                            .lhs = h,
                            .rhs = x.lo
                        } })));
                }
                return self.push_node("substr", &.{
                    self.item("a", self.int(str_n)), self.item("b", self.int(start)), self.item("n", self.int(len))
                });
            }
        }
        return null;
    }

    // 调用：标量子查询、窗口函数、@SqlFn、认识的模块函数、分组和关系上的聚合、方法，最后是展开用户的函数；都不是时是 null
    pub fn call_expr(self: *Cx, n: *ast.Node, c: ast.Call) ?u32 {
        if (scalar_query(c)) |qn| return self.scalar_sub(qn, c); // u.posts.select(|p| => 值).first() / .at(i)
        if (sql_fn_call(self, c)) |nn| return nn; // 带 @SqlFn / @SqlCall 的函数（窗口函数也是）、Methods 里有的字符串方法
        if (self.module_call(c)) |r| return r;
        if (self.group_name) |g| {
            if (c.callee.data == .field
                    and c.callee.data.field.base.data == .ident
                    and c.callee.data.field.base.data.ident == g)
                return self.group_agg(n, c);
        }
        if (self.rel_call(c)) |r| return r;
        if (self.method_call(c)) |r| return r;
        // 用户的函数（fn of_tenant(row: $R, id: i64) bool { return row.tenant_id == id; }）：体只是一句 return 的，参数换成实参
        // （复制一份表达式）再翻——设计文档 5.3 的可复用条件，@Scope 也靠它
        if (self.inline_depth < 16) { // 体里又调用户的函数：接着内联（递归的函数到 16 层为止，报“翻不了”）
            if (inline_call(self, c)) |e| {
                self.inline_depth += 1;
                defer self.inline_depth -= 1;
                return self.ser(e);
            }
        }
        return null;
    }

    // std.core.fmt 里认识的函数
    pub fn module_call(self: *Cx, c: ast.Call) ?u32 {
        // fmt.alloc_print(a, $"{p.name}#{p.id}")：拼接（SQLite / PG 的 ||，MySQL 的 CONCAT）；插值里不能带格式（{x:02} 这些）
        if (c.callee.data == .field
                and c.callee.data.field.name == "alloc_print"
                and c.callee.data.field.base.data == .ident
                and c.callee.data.field.base.data.ident == "fmt"
                and c.args.len == 2
                and c.args[1].data == .istring) {
            self.skipped(c.args[0]); // 分配器：SQL 里不用
            if (self.b.x.c.w.opts.index != null) index_callee(self.b, c.callee); // LSP：fmt、alloc_print
            return self.concat_parts(c.args[1].data.istring, false);
        }
        return null;
    }

    // 连接以后分组的聚合 g.sum(|o, b| => …)：GroupRows 上的 f 是 $F，lambda 的参数类型由这里给；带条件的 count 是它的 count_if
    pub fn note_rows(self: *Cx, n: *ast.Node, c: ast.Call) void {
        if (self.group_rows.len < 2 or c.args.len == 0 or c.args[0].data != .lambda) return;
        know_lambda(self.b, c.args[0], self.group_rows);
        if (c.callee.data.field.name != "count" or rewrites(self.b).contains(n)) return;
        const callee = mem.create(self.al(), ast.Node);
        callee.* = c.callee.*;
        callee.data.field.name = "count_if";
        const made = mem.create(self.al(), ast.Node);
        made.* = .{ .span = n.span, .data = .{ .call = .{ .callee, .args = c.args } } };
        rewrites(self.b).put(self.al(), n, made);
    }

    // g.count() / g.sum(|x| => e) / min / max / avg：group_by 以后的聚合（x 是分组前的范围变量，也就是第 0 个）
    pub fn group_agg(self: *Cx, n: *ast.Node, c: ast.Call) u32 {
        const m = c.callee.data.field.name;
        self.note_group_use(c.callee.data.field.base, m, c.callee.data.field.name_span);
        if (m == "count" and c.args.len == 0)
            return self.int_if(self.push_node("agg", &.{self.item("func", self.enum_of("count"))}), true);
        // g.join_text(|x| => x.title, "|")：拼成一段文字（GROUP_CONCAT / string_agg），分隔符是字符串字面量
        const joins = is_join_text(m)
            and c.args.len == 2
            and c.args[0].data == .lambda
            and c.args[1].data == .string_lit;
        // g.count(|x| => 条件)：满足条件的有几行（COUNT(CASE WHEN 条件 THEN 1 END)，n = 1 标出有条件）；g.count_distinct(|x| => 值)
        const counts_if = m == "count" and c.args.len == 1 and c.args[0].data == .lambda;
        if ((one_value_agg(m) and c.args.len == 1 and c.args[0].data == .lambda) or joins or counts_if) {
            const lam = c.args[0].data.lambda;
            if (lam.params.len == self.group_vars and lam.body != null) {
                self.note_rows(n, c);
                const mark = self.extra.items.len;
                for p, pi in lam.params, [0..) {
                    self.extra.push(self.al(), .{ .name = p.pattern.name, .idx = pi });
                    // LSP：参数的声明都登记——体里没用到的（g.avg(|t, b, c, d| => b.star) 的 t、c、d）以前没有颜色
                    const at = p.pattern.span;
                    if (p.pattern.name != "_" and at.end > at.begin)
                        index_local_at(
                            self.b, at, at, p.pattern.name, if (pi < self.group_rows.len) self.group_rows[pi] else null
                        );
                }
                const body = self.ser(lam.body);
                self.extra.items = self.extra.items[0..mark];
                for p, pi in lam.params, [0..) {
                    if (pi < self.nullable.len and self.nullable[pi]) mark_opt(lam.body, p.pattern.name);
                } // 没配上的那行：b.star 是 b?.star
                if (joins)
                    return self.push_node("agg", &.{
                        self.item("func", self.enum_of(m)), self.item("a", self.int(body)),
                        self.item("s2", self.str(c.args[1].data.string_lit))
                    });
                if (counts_if) {
                    const id = self.push_node("agg", &.{
                        self.item("func", self.enum_of(m)), self.item("a", self.int(body)), self.item("n", self.int(1))
                    });
                    return self.int_if(id, true);
                }
                const id = self.push_node("agg", &.{
                    self.item("func", self.enum_of(m)), self.item("a", self.int(body))
                });
                return self.int_if(id, self.int_agg(m, body));
            }
        }
        self.bad(
            n.span,
            "after group_by the aggregates are g.count(), g.count(|x| => condition), g.sum(|x| => …), g.min(…), g.max(…), g.avg(…), g.count_distinct(…), g.sum_distinct(…), g.avg_distinct(…)"
        );
        return 0;
    }

    // u.posts.any() / u.posts.any(|p| => 条件) / u.posts.count()：一对多关系的相关子查询；lambda 的参数是内层的范围变量。
    // 关系的位置写别的源（posts.any(|p| => p.user_id == u.id)）就是不靠关系的子查询
    pub fn rel_call(self: *Cx, c: ast.Call) ?u32 {
        if (c.callee.data == .field and (c.args.len <= 1 or is_rel_agg(c))) {
            const f = c.callee.data.field;
            const rel_agg = is_rel_agg(c); // u.posts.sum(|p| => p.amount) / min / max / avg：关系上的聚合（标量子查询）
            const is_all = f.name == "all" and c.args.len == 1; // u.posts.all(|p| => 条件)：NOT EXISTS (… AND NOT 条件)（没有相关的行也算满足）
            // u.posts.group_join().count()：同 u.posts.count()，标上 g = 1（同一个关系上的几个聚合共用一个分组的 LEFT JOIN，对照 easy-query 的 groupJoin）
            const gj = group_join_of(f.base);
            if (gj != null)
                self.note_step(
                    f.base.data.call.callee.data.field.name_span,
                    "group_join(): one LEFT JOIN of a grouped subquery instead of a subquery per row"
                );
            const fbase = gj ?? f.base;
            if (f.name == "any" or f.name == "count" or is_all or rel_agg) {
                const rows = rows_of(fbase); // 先筛、排、取一段再聚合：db.from(Post).where(|p| => p.user_id == u.id).sum(|p| => p.score)
                const from = self.sub_owner(rows.src) ?? return null;
                const target = from.target; // LSP：lambda 参数的类型
                if (self.b.x.c.w.opts.index != null and f.name_span.end > f.name_span.begin) {
                    index_builtin(
                        self.b.x.c, self.b.at(f.name_span),
                        switch (f.name) {
                            "any" => "any(|x| => condition): there is a related row that matches (EXISTS)",
                            "all" => "all(|x| => condition): no related row fails it (NOT EXISTS … NOT; true with no rows)",
                            "count" => "count(): how many related rows (a subquery)",
                            else => fmt.alloc_print(
                                self.al(), $"{f.name}(|x| => value) over the related rows (a subquery)"
                            ),
                        },
                        .method, self.b.at(f.name_span)
                    );
                }
                const owner = from.node;
                const vi = self.vars.items.len;
                var cond: u32 = 0; // 条件的节点号 + 1，0 是没有条件
                var filter: u32 = 0; // 前面 where 的条件，同上
                var picked: usize = 0; // 排了序、取了一段的：Tree.rows 的下标 + 1
                var terms = SubClauses{};
                if (rows.q) |q| {
                    const v = q.clauses[0];
                    self.vars.push(self.al(), v.name);
                    self.lambda_vars.push(self.al(), .{ .name = v.name, .span = v.name_span, .ty = target });
                    self.note_params(q);
                    var ordered = rows.limit != null or rows.offset != null;
                    for c2 in q.clauses[1..] { ordered = ordered or c2.kind == .orderby; }
                    if (ordered) terms = self.sub_clauses(q) else {
                        var all = q.clauses[1].expr.!;
                        for x in q.clauses[2..] {
                            all = self.mk(.{ .binary = .{
                                .op = .kw_and,
                                .op_span = self.synth(),
                                .lhs = all,
                                .rhs = x.expr.!
                            } });
                        }
                        filter = self.ser(all) + 1;
                    }
                    self.lambda_vars.pop();
                    self.vars.items = self.vars.items[0..vi];
                }
                if (filter == 0 and (rows.q != null or rows.limit != null or rows.offset != null)) {
                    var parts = RawList(ast.InitItem){};
                    parts.append_slice(self.al(), &.{
                        self.item("wheres", index_list(self, terms.wheres)),
                        self.item("orders", self.addr(self.anon(terms.orders)))
                    });
                    if (rows.limit) |x| parts.push(self.al(), self.item("limit", x));
                    if (rows.offset) |x| parts.push(self.al(), self.item("offset", x));
                    self.rows.push(self.al(), self.item("", self.anon(parts.to_owned_slice(self.al()))));
                    picked = self.rows.items.len;
                }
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
                    if (cap.span.end > cap.span.begin) index_local_at(self.b, cap.span, cap.span, cap.name, target);
                    cond = self.ser(lam.body) + 1;
                    if (is_all) cond = self.push_node("not", &.{self.item("a", self.int(cond - 1))}) + 1;
                    self.lambda_vars.pop();
                } else {
                    self.vars.push(self.al(), "");
                }
                self.vars.items = self.vars.items[0..vi];
                var items = RawList(ast.InitItem){};
                defer items.deinit(self.al());
                items.append_slice(self.al(), &.{
                    self.item("n", self.int(vi)), self.item("a", self.int(owner)), self.item("s", self.str(from.rel)),
                    self.item("b", self.int(cond))
                });
                if (filter != 0) items.push(self.al(), self.item("w", self.int(filter))); // w、g 用到才带（自己定义 Node 的数据源可以没有这两个字段）
                if (picked != 0) items.push(self.al(), self.item("rows", self.int(picked)));
                if (gj != null) items.push(self.al(), self.item("g", self.int(1)));
                if (rel_agg) { // b：值的节点号 + 1；join_text 的分隔符在 s2
                    items.append_slice(self.al(), &.{
                        self.item("func", self.enum_of(f.name)),
                        self.item("s2", self.str(if (is_join_text(f.name)) c.args[1].data.string_lit else ""))
                    });
                    return self.int_if(self.push_node("rel_agg", items.items), self.int_agg(f.name, cond - 1));
                }
                const sub = self.push_node(if (f.name == "count") "count" else "exists", items.items);
                return if (is_all) self.push_node("not", &.{self.item("a", self.int(sub))}) else sub;
            }
        }
        return null;
    }

    // 列上调的内置方法（s.contains(…)、s.trim()、x.abs()、d.add_days(…)）：条件、排序的 lambda 不当代码查，方法名在这里
    // 登记给 LSP——指到 std 里那个函数（select 里照普通代码查出来的也是它）；不是内置类型、结构体上的方法的不登记
    // 条件里没有声明可指的成员（g.key.a 的 a、s.len、d.year）：登记成内置的（着色、悬停有说明、不跳转）
    fn note_part(self: *Cx, at: ast.Span, detail: []const u8) void {
        if (self.b.x.c.w.opts.index == null or at.end <= at.begin) return;
        index_builtin(self.b.x.c, self.b.at(at), detail, .field, self.b.at(at));
    }

    /// 查询里没有声明可指的那几步（嵌套的查询后面的 .first() / .at(i) / .take(n)、关系上的 .group_join()）：登记成内置的方法
    pub fn note_step(self: *Cx, at: ast.Span, detail: []const u8) void {
        if (self.b.x.c.w.opts.index == null or at.end <= at.begin) return;
        index_builtin(self.b.x.c, self.b.at(at), detail, .method, self.b.at(at));
    }

    /// SQL 里用不到的实参（分配器）：算用过了；LSP 照普通的表达式登记（着色、悬停、跳到声明）
    pub fn skipped(self: *Cx, x: *ast.Node) void {
        mark_used_in(self.b, x);
        if (self.b.x.c.w.opts.index != null and !self.uses_var(x)) _ = check(self.b, x, null);
    }

    pub fn note_method(self: *Cx, f: ast.FieldExpr) void {
        const c = self.b.x.c;
        if (c.w.opts.index == null or f.name_span.end <= f.name_span.begin) return;
        const like = f.name == "contains" or f.name == "starts_with" or f.name == "ends_with";
        // 插值的字符串、拼出来的文字上的 contains（$"{b.star}".contains("9")）：没有列的类型，按字符串找
        // 接在日期的加减后面的（e.day.add_months(1).day_of_year()）：还是那种日期
        var t = (if (self.uses_var(f.base)) self.chain_type(f.base) ?? self.date_type_of(f.base) else null)
            ?? (if (like) self.b.tt().slice(self.b.tt().u8_t(), true) else return);
        if (t.data == .optional) t = t.data.optional;
        if (t.data == .struct_) {
            // 结构体（日期）上的方法；泛型的、还没解析的找不到函数：登记成内置的，至少有颜色
            if (method_of(c.w, t, f.name)) |m| index_fn_use(c, self.b.at(f.name_span), m)
            else self.note_step(f.name_span, fmt.alloc_print(self.al(), $"{f.name}(…)"));
            return;
        }
        const s = builtin_method(self.b, t, f.name) ?? return;
        const d = s.decl ?? return;
        if (d.data == .fn_decl) index_generic_use(c, self.b.at(f.name_span), d.data.fn_decl, s.owner, false); // 种类同平常代码里调它：std 的函数
    }

    // 列的方法：文字、数、日期的（内存里是 std 的方法，同一句两边一样）
    pub fn method_call(self: *Cx, c: ast.Call) ?u32 {
        if (c.callee.data == .field) self.note_method(c.callee.data.field);
        // 白名单里的方法（内存里是 std 的 str / num 的方法，同一句两边一样）：s.trim() / trim_start / trim_end、x.abs()、
        // s.to_lower_ascii(a) / to_upper_ascii(a)（分配器在 SQL 里不用）、x.min(y) / x.max(y)（两个值里小的 / 大的）
        if (c.callee.data == .field and !self.uses_var(c.callee.data.field.base)) { // start.days_until(r.day)：外面的日期，参数才是列
            const f = c.callee.data.field;
            if (self.date_type_of(f.base)) |bt| {
                if (self.date_call(f, c, bt)) |nn| return nn;
            }
        }
        if (c.callee.data == .field and self.uses_var(c.callee.data.field.base)) {
            const f = c.callee.data.field;
            const one: ?[]const u8 = if (c.args.len == 0) (if (f.name == "trim") "trim"
                else if (f.name == "trim_start") "ltrim"
                else if (f.name == "trim_end") "rtrim"
                else if (f.name == "abs") "abs"
                else null)
                else if (c.args.len == 1) (if (f.name == "to_lower_ascii") "lower"
                    else if (f.name == "to_upper_ascii") "upper"
                    else null)
                else null;
            if (one) |func| {
                for x in c.args { self.skipped(x); }
                const a = self.ser(f.base);
                return self.call_node(func, a, a);
            }
            // std.core.time 的 Date / DateTime 的方法：加减（add_days / add_hours / add_months …）、差（days_until / seconds_until）、星期、第几天
            if (self.date_type_of(f.base)) |bt| {
                if (self.date_call(f, c, bt)) |nn| return nn;
            }
            if (c.args.len == 1 and (f.name == "min" or f.name == "max")) {
                return self.call_node(
                    if (f.name == "min") "least" else "greatest", self.ser(f.base), self.ser(c.args[0])
                );
            }
        }
        // x.contains("字面") / starts_with / ends_with：LIKE；字面的在编译期拼好模式，别的（外面的变量：f.title.!）是参数，
        // 渲染时按它的值转义再加 %（n = 1，b 是参数的节点）
        if (c.callee.data == .field and c.args.len == 1) {
            const f = c.callee.data.field;
            if (f.name == "contains" or f.name == "starts_with" or f.name == "ends_with") {
                const a = self.ser(f.base);
                if (c.args[0].data == .string_lit)
                    return self.push_node(f.name, &.{
                        self.item("a", self.int(a)), self.item("s", self.str(c.args[0].data.string_lit))
                    });
                const arg = self.ser(c.args[0]);
                return self.push_node(f.name, &.{
                    self.item("a", self.int(a)), self.item("b", self.int(arg)), self.item("n", self.int(1))
                });
            }
        }
        return null;
    }
};

fn is_arith(op: []const u8) bool {
    return op == "add" or op == "sub" or op == "mul" or op == "div" or op == "mod";
}

// 结果总是整数的函数（plan.Func 的名字）
fn int_func(name: []const u8) bool {
    for f in ([_][]const u8{ "to_days", "day_of_year", "weekday", "ts_seconds_between", "octet_length", "cast_int" }) {
        if (f == name) return true;
    }
    return false;
}

// std.core.time 的 Date / DateTime：查询里取它们的字段、调 add_days / to_days 翻成日期函数
// posts.count() / posts.any(…) 这些，posts 是和范围变量无关的 SQL 源
pub fn free_agg(cx: *Cx, c: ast.Call) bool {
    if (c.callee.data != .field) return false;
    const f = c.callee.data.field;
    if (f.name != "any" and f.name != "count" and f.name != "all" and !is_rel_agg(c)) return false;
    return cx.free_source(agg_source(f.base)) != null;
}

// 聚合前面怎么取的行：源.where(…).order_by(…).skip(1).take(2)
const Rows = struct {
    src: *ast.Node,
    q: ?*const ast.Query = null, // 条件和排序（lambda 里的已经改写成查询）
    limit: ?*ast.Node = null,
    offset: ?*ast.Node = null
};

pub fn rows_of(n: *ast.Node) Rows {
    var out = Rows{ .src = n };
    var at = n;
    while (at.data == .call and at.data.call.callee.data == .field) { // take、skip 各一次，个数是字面量
        const c = at.data.call;
        const f = c.callee.data.field;
        if (c.args.len != 1 or c.args[0].data != .int_lit) return .{ .src = n };
        const slot = if (f.name == "take") &out.limit else if (f.name == "skip") &out.offset else return .{ .src = n };
        if (slot.* != null) return .{ .src = n };
        slot.* = c.args[0];
        at = f.base;
    }
    out.src = at;
    if (at.data != .query) return out;
    const q = at.data.query;
    if (q.clauses.len < 2) return .{ .src = n };
    for c in q.clauses[1..] { if (c.kind != .where and c.kind != .orderby) return .{ .src = n }; }
    if (q.select) |sel| { if (sel.data != .ident or sel.data.ident != q.clauses[0].name) return .{ .src = n }; }
    out.src = q.clauses[0].expr ?? return .{ .src = n };
    out.q = q;
    return out;
}

// 聚合读的是哪个源：越过前面的 where、order_by、take、skip
pub fn agg_source(n: *ast.Node) *ast.Node {
    return rows_of(n).src;
}

/// Date、DateTime、TimeOfDay（std.core.time 的）
pub fn is_date_type(t: *Type) bool { return date_name(t) in .{ "Date", "DateTime", "TimeOfDay" }; }

pub fn date_name(t: *Type) []const u8 {
    const name = (t.named() ?? return "").name;
    return if (name.starts_with("std.core.time.")) name["std.core.time.".len..] else "";
}

/// 那种日期有没有这一部分：Date 没有时分秒，TimeOfDay 没有年月日
pub fn has_part(t: *Type, name: []const u8) bool {
    return date_name(t) == "DateTime"
        or (date_name(t) == "Date") == (name == "year" or name == "month" or name == "day");
}

pub fn is_date_part(name: []const u8) bool {
    return name == "year" or name == "month" or name == "day" or name == "hour" or name == "minute" or name == "second";
}

// Tree.nodes 的元素们
pub fn node_items(cx: *Cx) []const ast.InitItem {
    var items = RawList(ast.InitItem){};
    for nd in cx.nodes.items {
        items.push(cx.al(), cx.item("", nd));
    }
    return items.to_owned_slice(cx.al());
}

// 构造 Tree 字面量里的 [n]u32 序号数组：&.{ 1, 2 }
pub fn index_list(cx: *Cx, ids: []const u32) *ast.Node {
    var items = RawList(ast.InitItem){};
    for i in ids {
        items.push(cx.al(), cx.item("", cx.int(i)));
    }
    return cx.addr(cx.anon(items.to_owned_slice(cx.al())));
}

// 折好的常量结构体（struct_init）里叫 name 的字段的值；不是常量结构体、没有这个字段给 null
pub fn const_field(e: *hir.Expr, name: []const u8) ?*hir.Expr {
    if (e.data != .struct_init or e.ty.data != .struct_) return null;
    for f, i in e.ty.data.struct_.fields.items, [0..) {
        if (f.name == name and i < e.data.struct_init.len) return e.data.struct_init[i];
    }
    return null;
}

// 枚举常量 e 是不是成员 name
fn is_tag(e: *hir.Expr, name: []const u8) bool {
    if (e.ty.data != .enum_ or e.data != .int) return false;
    const et = e.ty.data.enum_;
    const i = et.member_index(name) ?? return false;
    return et.members.items[i].value as i512 == e.data.int;
}

// query.many(…) / many(…) 这样的调用里被调的名字（不是这两种写法给空的）
fn callee_name(call: *ast.Node) []const u8 {
    const callee = call.data.call.callee;
    return if (callee.data == .field) callee.data.field.name else if (callee.data == .ident) callee.data.ident else "";
}

// Schema 的实参里 .{ .Owner = .{ .name = query.many(…) } } 那一项（App 起别名时记下的右边；没记下给 null）：LSP 跳到它、关系上的条件从它读
pub const SchemaItem = struct { item: ast.InitItem, unit: u32 };

pub fn schema_item(a: mem.Allocator, g: *Type, owner: []const u8, name: []const u8) ?SchemaItem {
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

// 调用写的是哪个名字：x.format(…)、dates.format(…) 是 format，over(…) 是 over；别的是空的
fn called_name(c: ast.Call) []const u8 {
    return switch (c.callee.data) { .field => |f| f.name, .ident => |x| x, else => "" };
}
