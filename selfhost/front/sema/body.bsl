//*
函数体的检查：查一段代码时的状态 `Body`（所在的模块、类型、泛型绑定、函数、作用域、循环），函数体、语句、
捕获，函数体以外的一段表达式（初值、默认值、长度）和编译期求值的接口。switch 在 switches.bsl、for 在 for_loops.bsl，表达式在 exprs.bsl、调用在 calls.bsl（调错了怎么说在 call_hints.bsl、泛型的在 generic_calls.bsl、lambda 和贴进来的在 lambdas.bsl）、
接口和插值字符串在 ifaces.bsl，内建在 builtins.bsl（向量和矩阵的在 vectors.bsl、反射的在 reflect.bsl、测试断言在 expect.bsl）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList};
import std.core.text.ascii;
import basalt.syntax.ast;
import basalt.syntax.lexer.{find_word, Tok, tok_text};
import .hir;
import .types;
import .regions;
import .spelling;
import .code_index;
import .eval;
import .guesses;

// break 和 continue 的目标是循环或带标签的 switch。

const LabelDecl = struct { name: []const u8, at: Span };

// 带标签的循环、switch 的标签（节点开头的那个词）记进 labels，LSP 登记成声明；返回之前的个数（离开时退回去）
fn enter_label(b: *Body, n: *ast.Node, label: []const u8) usize {
    const k = b.labels.items.len;
    if (label.len == 0) return k;
    const at = b.at(.{ .begin = n.span.begin, .end = n.span.begin + label.len as u32 });
    if (b.x.c.w.opts.index != null) {
        if (b.x.c.span_text(at) != label) return k;
        code_index.index_decl(b.x.c, at, label, .label, false);
    }
    b.labels.push(b.al(), .{ .name = label, .at });
    return k;
}

// LSP：break :x / continue :x 的 x 跳到标签
fn label_use(b: *Body, n: *ast.Node, label: []const u8) void {
    if (label.len == 0 or b.x.c.w.opts.index == null) return;
    var i = b.labels.items.len;
    while (i > 0) {
        i -= 1;
        const d = b.labels.items[i];
        if (d.name != label) continue;
        const text = b.x.c.span_text(b.at(n.span));
        const k = text.index_of(":") ?? return;
        if (k + 1 + label.len > text.len or text[k + 1 .. k + 1 + label.len] != label) return;
        const begin = n.span.begin + (k + 1) as u32;
        code_index.index_label_ref(b.x.c, b.at(.{ .begin, .end = begin + label.len as u32 }), d.at, label);
        return;
    }
}

const Loop = struct {
    label: []const u8,
    w: *hir.While,
    owns_iterator: bool = false, // 离开循环前必须先释放临时迭代器。
    iter: ?*hir.While = null, // 反射循环 的这一遍：continue 跳出它
    dispatch: ?*hir.Local = null, // 带标签的 switch：continue :sw 值 写进它、再分派一次
    hops: u32 = 0, // 那个值跑起来才知道的有几处
    cont: ?*hir.While = null, // for x in (查询)：break 跳出整个（w），continue 到最里层的这一个循环
    used_break: bool = false,
    outside: u32 = 0xffff_ffff, // 循环外面是第几层 { }：声明在更里层的变量，break / continue 以后就到头了
    used_cont: bool = false,
};

pub const Scoped = struct {
    name: []const u8,
    local: *hir.Local,
};

// 一条纯的字段路径（path_steps 认的）上各个字段、变体的名字，从根往外
fn step_names(a: mem.Allocator, e: *hir.Expr, out: *RawList([]const u8)) void {
    switch (e.data) {
        .field => |f| {
            step_names(a, f.base, out);
            if (f.base.ty.data is .struct_ s) out.push(a, s.fields.items[f.index].name);
        },
        .payload => |p| {
            step_names(a, p.base, out);
            if (p.base.ty.data is .union_ u) out.push(a, u.variants.items[p.variant].name);
        },
        .deref => |p| step_names(a, p, out),
        .opt_value => |o| step_names(a, o.opt, out),
        else => {},
    }
}

// 只有不可变局部量的标签在分支内保持不变。多个提前退出可逐一排除分支。
// path：判的是这个局部变量底下的一条字段路径（b.inner、self.report.errors；用户 2026-12-25 定）时，从变量往外依次是哪几步
// （字段的下标、deref_step、value_step）；空的是变量自己
pub const ChoiceFact = struct {
    local: *hir.Local,
    variant: u32,
    matches: bool,
    dead: bool = false, // 之后又赋了可能为空的值
    path: []const u32 = &.{},
    names: []const []const u8 = &.{} // 路径上各个字段的名字（赋值的左边和它比，forget_assigned）
};

const deref_step: u32 = 0xFFFF_FFFF; // 路径上的一步：经指针
const value_step: u32 = 0xFFFF_FFFE; // 路径上的一步：前面那一段判过空，取的是里面的值
const payload_step: u32 = 0x8000_0000; // 路径上的一步：取联合的一个变体里的值（低位是第几个变体）

// e 是不是一条纯的字段路径：从一个局部变量起，一路取字段、过指针、取联合的变体、过已经判过空的那一段；中间有调用、下标的不算
// （每次算出来的可能不是同一个）。是的话给根上的变量，steps 里是从根往外的各步
fn path_steps(a: mem.Allocator, e: *hir.Expr, steps: *RawList(u32)) ?*hir.Local {
    switch (e.data) {
        .local => |l| return l,
        .field => |f| {
            const root = path_steps(a, f.base, steps) ?? return null;
            steps.push(a, f.index);
            return root;
        },
        .deref => |inner| {
            const root = path_steps(a, inner, steps) ?? return null;
            steps.push(a, deref_step);
            return root;
        },
        .opt_value => |o| {
            const root = path_steps(a, o.opt, steps) ?? return null;
            steps.push(a, value_step);
            return root;
        },
        .payload => |p| { // t.data.struct_.backing 的 .struct_：变体对不上由取它的那次检查管，这里只当路径上的一步
            const root = path_steps(a, p.base, steps) ?? return null;
            steps.push(a, payload_step | p.variant);
            return root;
        },
        else => return null,
    }
}
const ScopeMark = struct { names: usize, facts: usize, defers: u32, errdefers: u32, restores: usize };
// named：of 是编译器造的临时的（.{ … }、lambda 的上下文）时，里头写着的、和它同一个块里的变量——报错时说它的名字
const Borrow = struct {
    holder: *hir.Local,
    of: *const hir.Local,
    field: i32,
    at: Span,
    named: ?*const hir.Local = null
};

// 查一段代码（函数体；以后还有全局变量的初值、默认值）时的状态
/// 一个 .{ .x = …, .y = … }：造出来的类型、各字段的名字写在哪（按字段的顺序）
pub const Shape = struct { ty: *Type, names: []const ast.Span };

pub const Body = struct {
    x: Ctx,
    func: ?*hir.Function = null,
    names: RawList(Scoped) = .{}, // 作用域里的名字：往外找就是从后往前
    marks: RawList(ScopeMark) = .{},
    facts: RawList(ChoiceFact) = .{},
    left: RawList(ChoiceFact) = .{}, // 刚离开的那个作用域走到末尾时知道的（if 的几支走完以后合并用，keep_common）
    binding: bool = false, // 正在查循环里一个局部变量的初值（var t = try thread.spawn(…)）：S119 先记在 later 里
    later: ?*const hir.LaterWarning = null,
    own_braces: bool = false, // 正在查的字符串里 {…} 是它自己的语法（#asm 的模板）：不报 S118
    tuple_depth: u32 = 0, // 正在查没有类型的 .{ … }，几层
    tuple_said: bool = false, // 最外面那个里已经说过一次“数要写类型”：十几个数是同一回事，不一个个报
    tail_said: bool = false, // 函数体最后一句是个值、已经说过“要写 return”：不再报走到末尾没有 return
    locals: RawList(*hir.Local) = .{}, // 声明过的局部变量（S103）
    placed: HashMap(*ast.Node, *Type) = .{}, // 就地写的、每处自己的类型（resolve 的 named_in_place）；记在最外面那层
    loops: RawList(Loop) = .{},
    labels: RawList(LabelDecl) = .{}, // LSP：外面那些带标签的循环、switch 的标签写在哪（break :x 跳到它）
    ct_values: HashMap(*hir.Local, *hir.Expr) = .{}, // 没定类型的局部常量（const n = 4;）：用到的地方直接是它的值
    const_inits: HashMap(*hir.Local, *hir.Expr) = .{}, // 初值是常量的 const 局部变量：编译期求值也能读
    computing: bool = false, // 在 comptime 后面的式子里：全局的初值里 &.{ f(x) } 也能算
    in_hole: bool = false, // 正在查插值字符串里的一个洞：两支都是数的 if 不用再写类型，打出来都一样
    text_sink: ?TextSink = null, // 正在写洞里的 if / switch：走到的那支往哪写（ifaces.bsl 的 write_text）
    masks: RawList(Mask) = .{}, // #where 的块里：现在的掩码（套着的和外层与起来了）
    ct_error_mark: ?World.Mark = null, // 报了 #compile_error：这以后这个函数里连带的错不报
    owned: RawList(*hir.Local) = .{}, // 有 deinit 的局部变量（S106 看它放了没有）
    hints: RawList(ReleaseHint) = .{}, // 声明和释放之间隔着的（S110）
    branch_hints: RawList(*ast.Node) = .{}, // 认下的 #branch_hint（分支体的第一句）：查到它时不报放错了地方
    bit_fields: HashMap(*hir.Expr, BitField) = .{}, // 读位字段 / 一位的表达式（赋值、取地址时认出来）
    ct_vars: HashMap(*hir.Local, u32) = .{}, // comptime var：声明时套在几层运行时的循环 / 分支里（更深处改它是错）
    runtime_depth: u32 = 0, // 现在套在几层运行时的循环 / 分支里
    returns: ?*Returns = null, // 正在试查一个 lambda 的体：return 只记类型
    trial: ?*Returns = null, // 交给下一个查的 lambda 的 returns
    loose: ?[]const []const u8 = null, // narrowable：这个函数里取过地址、在 lambda 里赋值的名字，要用时收一遍
    only_hint: ?*ast.Node = null, // 传给这个 if 的“要的类型”只是前一支的类型（else if）：可以给别的
    query_at: ?ast.Span = null, // 正在查一条 SQL 查询翻出来的调用：整条查询写在哪
    query_cmp: u32 = 0, // 现在在查询的 where 条件里：?T 和 T 比较时没有值算不成立（同 SQL 的 NULL，docs/query.md）
    defer_depth: u32 = 0, // 现在在几层 defer / errdefer 的体里（体里不能离开）
    live_defers: u32 = 0, // 现在的作用域里登记了的 defer / errdefer（return #tail 不能越过）
    live_errdefers: u32 = 0,
    plain_defer_depth: u32 = 0, // 现在在几层 defer（不含 errdefer）的体里
    defer_keys: RawList([]const u8) = .{}, // 正在查的 defer 体给全局 / 调用方内存赋的非局部值（escape_key）
    restores: RawList([]const u8) = .{}, // 作用域里登记了的 defer 离开时会恢复的地方：先暂存局部地址、defer 恢复的不算逃逸（S031）
    depth: u32 = 0, // 现在在第几层 { } 里（push_stmts）
    borrows: RawList(Borrow) = .{}, // 外层的变量里存着里层块的局部变量 / 临时值的地址：那个块结束时记到变量上（Local.stale）
    quiet_stale: bool = false, // 正在查赋值的目标、取字段的左边：读到悬空的变量先不报（由它们自己判）
    wants: ?*Type = null, // 正在查的这个调用，外面要什么类型（少写了类型参数时照它补）
    watch: ?*Watch = null, // #expect 正查的比较（expect.watched）
    keep_optional: bool = false, // x.! / ?? / ?. / == null / 捕获的左边：要可空值本身，判过空也不缩小（check_optional）
    recast: bool = false, // f as *fn () void 正在查 f：类型不一样时给它自己的函数指针，由 as 换
    addr_of_unwrap: bool = false, // 正查的 x.! 是 & 的操作数（&x.!）：那里的 .! 不算多余（unwrap_error 不报 S116）
    catch_depth: u32 = 0, // 当前函数内正在检查的错误处理分支，lambda 有独立的 Body。
    dropping: ?*ast.Node = null, // 正在查 _ = 右边的这一个：值不要
    in_query: u32 = 0, // 正在查 SQL 查询翻出来的树：参数放的临时变量活得久（hidden_local）
    joining: ?*ast.Node = null, // 正在查的 a ++ b ++ c 最外面那个（报错时整条说怎么写）
    ct_block_depth: u32 = 0, // comptime { … } 里（变量是普通的变量，整块交给解释器跑）
    loop_floor: usize = 0, // break / continue 只找 loops 里这以后的（comptime { … } 跳不出去）
    lambda_params: HashMap(*ast.Node, []const *Type) = .{}, // 编译器知道参数类型的 lambda（SQL 查询的范围变量）：没有写出来，也不用外面给函数类型；记在最外层的 Body 上
    rewrites: HashMap(*ast.Node, *ast.Node) = .{}, // 链式查询改写成的节点（键是原来的；query_chain.bsl，记在最外层的 Body 上）
    local_views: HashMap(u32, *ast.Node) = .{}, // 局部常量是视图（const card = query.view(…)）：声明处名字的位置 → 那个 lambda（记在最外层）
    view_seq: u32 = 0, // select(视图) 合成的范围变量的编号（记在最外层：一层套一层的也不重名）
    chain_base: HashMap(*ast.Node, *hir.Expr) = .{}, // a?.b 的链里已经取出来的值（键是 ?. 那一环的字段节点）
    parent: ?*Body = null, // lambda 的体：写它的那一段（外层的局部变量经上下文捕获）
    shapes: RawList(Shape) = .{}, // LSP：这个函数里写的没写类型的结构体字面量（记在最外层的 Body 上；取它的字段时跳到字面量里那个名字）
    paste: ?*Paste = null, // 插值或泛型回调的调用处展开帧
    through: ?*types.InterfaceInfo = null, // 正在查的这个调用写成 Shape.f(&x)：没给的参数照接口写的默认值
    frame: ?*Frame = null, // lambda 的体：它的上下文
    naming: []const u8 = "", // 正在查 const 名字 = |…| => … 的初值（没写类型）：里面用到这个名字时说该写类型

    // 在这个函数体里解析类型（类型里的长度能写局部常量）
    pub fn ctx(self: *Body) Ctx {
        var x = self.x;
        x.scope = self;
        return x;
    }

    @arena
    pub fn al(self: *const Body) mem.Allocator {
        return self.x.c.al();
    }

    pub fn tt(self: *const Body) *TypeTable {
        return self.x.c.w.types;
    }

    pub fn at(self: *const Body, s: ast.Span) Span {
        return self.x.c.at(s);
    }

    // 实例在哪里造的、方法在哪里调的（报错时附注指过去）：SQL 查询翻出来的节点没有长度，指到写查询的地方
    pub fn used_at(self: *const Body, s: ast.Span) Span {
        if (s.end > s.begin) return self.at(s);
        var it: ?*const Body = self;
        while (it) |b| {
            if (b.query_at) |q| return self.at(q);
            it = b.parent;
        }
        return self.at(s);
    }

    pub fn push_scope(self: *Body) void {
        self.marks.push(self.al(), .{
            .names = self.names.items.len,
            .facts = self.facts.items.len,
            .defers = self.live_defers,
            .errdefers = self.live_errdefers,
            .restores = self.restores.items.len
        });
    }

    pub fn pop_scope(self: *Body) void {
        const mark = self.marks.pop().!;
        self.left.clear();
        if (self.live_defers == mark.defers) { // 有 defer 的不算：它在离开时跑，可能又设成空的
            for f in self.facts.items[mark.facts..] {
                if (!f.dead) self.left.push(self.al(), f);
            }
        }
        self.names.items = self.names.items[0..mark.names];
        self.facts.items = self.facts.items[0..mark.facts];
        self.live_defers = mark.defers; // 块里的 defer 出了块就做完了
        self.live_errdefers = mark.errdefers;
        self.restores.items = self.restores.items[0..mark.restores];
    }

    /// 条件编译期就知道是真是假吗（知道的只查走得到的那支）。errors：查这个条件之前报了几个错——查它时报过错的不算：
    /// 出错的式子留下的占位值多半是 false，照它跳过一支，那支里的错就一条也不报了
    pub fn known_choice(self: *Body, cond: *hir.Expr, errors: u32) ?bool {
        if (self.x.c.w.errors != errors) return null;
        const k = ct_value(self, cond);
        return if (k.data == .bool_) k.data.bool_ else null;
    }

    pub fn assume_choice(self: *Body, cond: *hir.Expr, yes: bool) void {
        if (cond.data == .logical) { // a and b 成立、a or b 不成立时，两边都定了
            const l = cond.data.logical;
            if (l.is_and == yes) {
                self.assume_choice(l.lhs, yes);
                self.assume_choice(l.rhs, yes);
            }
            return;
        }
        if (cond.data is .unary u and u.op == .not) return self.assume_choice(u.operand, !yes); // !(p != null and …)
        if (cond.data != .compare) return;
        const cmp = cond.data.compare;
        if (cmp.lhs.data == .opt_has and cmp.rhs.data == .bool_ and !cmp.rhs.data.bool_) { // x == null / x != null
            const o = cmp.lhs.data.opt_has;
            const has = yes == (cmp.op == .ne);
            var l: ?*hir.Local = self.captured_source(o);
            var captured = l != null;
            if (o.data == .local) l = o.data.local;
            if (has and l != null) {
                // var 经闭包读的不收窄（外层随时能改）；自己的 var 要没人能绕过赋值去改它
                const holds = if (captured) !l.is_mut else self.narrowable(l);
                if (holds) self.facts.push(self.al(), .{ .local = l, .variant = 1, .matches = true });
            }
            if (has and l == null) { // x.f != null：记在这条字段路径上（narrowed_path）
                var steps: RawList(u32) = .{};
                if (path_steps(self.al(), o, &steps)) |root| {
                    if (steps.items.len != 0) self.path_present(root, o, steps.items);
                }
            }
            return;
        }
        if ((cmp.op != .eq and cmp.op != .ne) or cmp.lhs.data != .tag_of or cmp.rhs.data != .int) return;
        const base = cmp.lhs.data.tag_of;
        if (base.data != .local or base.data.local.is_mut or base.ty.data != .union_ or !base.ty.data.union_.choice)
            return;
        // （可空值 ?T 的判空在下面的 assume_optional）
        self.facts.push(self.al(), .{
            .local = base.data.local,
            .variant = cmp.rhs.data.int as u32,
            .matches = yes == (cmp.op == .eq)
        });
    }

    // 闭包体里：外层的 name 是不是判过不是 null（事实记在声明它的那一层或中间的层上）
    pub fn outer_present(self: *Body, name: []const u8) bool {
        var p = self.parent;
        var found: ?*hir.Local = null;
        while (p != null and found == null) {
            found = p.find_local(name);
            if (found == null) p = p.parent;
        }
        if (found == null) return false;
        var q: ?*Body = self;
        while (q != null) {
            for f in q.facts.items {
                if (f.local == found and f.path.len == 0 and f.matches and !f.dead and !f.local.is_mut) return true;
            }
            q = q.parent;
        }
        return false;
    }

    // 一支走完的时候知道哪些不是空的：条件给的（从 saved 起）和这一支里新知道的（left）
    pub fn known_after(self: *Body, saved: usize) []const ChoiceFact {
        var all: RawList(ChoiceFact) = .{};
        for f in self.facts.items[saved..] { if (!f.dead) all.push(self.al(), f); }
        all.append_slice(self.al(), self.left.items);
        return all.items;
    }

    // if 走完以后：走得下来的那一支（两支都走得下来的，两边都成立的）知道的接着算数——
    // if (p == null) { p = make(); } 以后 p 不是空的。yes 是 then 走到末尾时知道的，现在站在 otherwise 的末尾
    fn join_if(self: *Body, saved: usize, then: *hir.Stmt, yes: []const ChoiceFact, otherwise: ?*hir.Stmt) void {
        if (otherwise == null) self.left.clear();
        if (diverges(then)) self.facts.append_slice(self.al(), self.left.items)
        else if (otherwise != null and diverges(otherwise)) self.keep_common(saved, &.{yes})
        else self.keep_common(saved, &.{ yes, self.known_after(saved) });
    }

    // 几支合到一起：saved 以后只留每一支都知道的
    pub fn keep_common(self: *Body, saved: usize, sides: []const []const ChoiceFact) void {
        self.facts.items = self.facts.items[0..saved];
        if (sides.len == 0) return; // 哪一支也走不下来
        for f in sides[0] {
            var everywhere = true;
            for side in sides[1..] { everywhere = everywhere and says_same(side, f); }
            if (everywhere) self.facts.push(self.al(), f);
        }
    }

    fn says_same(side: []const ChoiceFact, f: ChoiceFact) bool {
        for x in side {
            if (x.local == f.local and x.variant == f.variant and x.matches == f.matches and x.path.eql(f.path))
                return true;
        }
        return false;
    }

    // var 能不能在判过空以后当载荷：函数里没有对它取地址，闭包里也没给它赋可能为空的值
    fn narrowable(self: *Body, l: *hir.Local) bool {
        if (!l.is_mut) return true;
        if (self.func == null) return false;
        const body = self.func.decl.body ?? return false;
        if (self.loose == null) { // 取过地址的、在 lambda 里赋值的：整个函数体只看一遍
            const a = self.al();
            var names: RawList([]const u8) = .{};
            ast.visit(a, body, |x| => {
                if (x.data is .unary u)
                    if (u.op == .amp and u.operand.data == .ident) names.push(a, u.operand.data.ident);
                if (x.data is .lambda f) if (f.body) |inside| assigned_names(a, inside, &names);
            });
            self.loose = names.items;
        }
        for name in self.loose ?? &.{} { if (name == l.name) return false; }
        return true;
    }

    // n 里给这些名字赋了可能为空的值：之前判过的不再算数（赋值处、进循环前）
    pub fn forget_assigned(self: *Body, n: *ast.Node) void {
        if (self.facts.items.len == 0) return;
        var names: RawList([]const u8) = .{};
        defer names.deinit(self.al());
        assigned_names(self.al(), n, &names);
        var places: RawList(Place) = .{}; // 赋值写到的地方：经过它的字段路径不再算数，旁边的字段照旧
        defer places.deinit(self.al());
        var paths = false;
        for f in self.facts.items { paths = paths or f.path.len != 0; }
        if (paths) assigned_places(self.al(), n, &places);
        for *f in self.facts.items {
            if (f.path.len != 0) {
                for p in places.items { f.dead = f.dead or p.root == f.local.name and p.reaches(f.names); }
                continue;
            }
            if (f.local.ty.data != .optional) continue;
            for name in names.items {
                if (name == f.local.name) f.dead = true;
            }
        }
    }

    // o 是经闭包上下文读的外层变量时，它是哪一个
    pub fn captured_source(self: *Body, o: *hir.Expr) ?*hir.Local {
        const fr = self.frame ?? return null;
        const read = if (o.data == .deref) o.data.deref else o;
        if (read.data != .field) return null;
        const base = read.data.field.base;
        const ctx = if (base.data == .deref) base.data.deref else base;
        if (ctx.data != .local or ctx.data.local != fr.ctx) return null;
        return fr.captured.items[read.data.field.index];
    }

    // 知道 l 底下这条路径不是空的：判过，或者刚存了非空的值
    fn present(self: *const Body, l: *const hir.Local, path: []const u32) bool {
        for f in self.facts.items { if (f.local == l and !f.dead and f.matches and f.path.eql(path)) return true; }
        return false;
    }

    /// 往 lhs（局部变量、字段路径）里存了非空的值：以后当非空用，到下次可能存空的为止（同 TypeScript）
    fn assume_stored(self: *Body, lhs: *hir.Expr) void {
        if (lhs.ty.data != .optional) return;
        var steps: RawList(u32) = .{};
        const l = path_steps(self.al(), lhs, &steps) ?? return;
        if (!self.narrowable(l)) return;
        self.path_present(l, lhs, steps.items);
    }

    // e（根是 l、一路是 steps）不是空的
    fn path_present(self: *Body, l: *hir.Local, e: *hir.Expr, steps: []const u32) void {
        var names: RawList([]const u8) = .{};
        step_names(self.al(), e, &names);
        self.facts.push(
            self.al(), .{ .local = l, .variant = 1, .matches = true, .path = steps, .names = names.items }
        );
    }

    pub fn narrowed(self: *Body, l: *hir.Local, span: ast.Span) ?*hir.Expr {
        if (self.facts.items.len == 0) return null;
        if (l.ty.data == .optional) { // 判过不是 null 的 ?T：当它的载荷
            if (self.keep_optional) return null;
            if (!self.present(l, &.{})) return null;
            // defer 的体到离开时才跑：那时它可能又被设成空的了，取的时候查一下
            const late = self.defer_depth > 0 and l.is_mut;
            return mk(self, l.ty.data.optional, span, .{ .opt_value = .{
                .opt = local_ref(self, l, span), .checked = late, .narrowed = late
            } });
        }
        if (l.ty.data != .union_ or !l.ty.data.union_.choice) return null;
        var remaining: ?u32 = null;
        const variants = l.ty.data.union_.variants.items;
        for _, i in variants, [0..) {
            var possible = true;
            for f in self.facts.items {
                if (f.local == l and f.path.len == 0 and (f.variant == i) != f.matches) {
                    possible = false;
                    break;
                }
            }
            if (!possible) continue;
            if (remaining != null) return null;
            remaining = i as u32;
        }
        const k = remaining ?? return null;
        const ty = variants[k].payload;
        if (ty.data == .void_) return null;
        return mk(self, ty, span, .{ .payload = .{
            .base = local_ref(self, l, span),
            .variant = k,
            .checked = false
        } });
    }

    /// e 是一条判过不是 null 的字段路径（if (b.inner != null) 里的 b.inner）：给它里面的值；不是的给 null。
    /// 根是 const 的值、一路没过指针：字段变不了，直接当里面的值。别的（var、经指针）判完到用之间可能被方法、别名改掉，
    /// 检查器看不全：取的时候查一下（等于替你写了 .!，没有值就停），只省掉手写、不放松检查
    pub fn narrowed_path(self: *Body, e: *hir.Expr, span: ast.Span) ?*hir.Expr {
        if (e.ty.data != .optional or e.data == .local) return null;
        var any = false;
        for f in self.facts.items { any = any or (f.path.len != 0 and f.matches and !f.dead); }
        if (!any) return null;
        var steps: RawList(u32) = .{};
        defer steps.deinit(self.al());
        const root = path_steps(self.al(), e, &steps) ?? return null;
        if (steps.items.len == 0) return null;
        if (!self.present(root, steps.items)) return null;
        return mk(self, e.ty.data.optional, span, .{ .opt_value = .{
            .opt = e,
            .checked = root.is_mut or steps.items.contains(deref_step),
            .narrowed = true
        } });
    }

    // 局部的类型别名（const W = #Int(.unsigned, 64);）：名字是这样一个常量时给它的类型；use 是写着名字的地方（登记给 LSP）。
    // 写在 lambda 里的也看得见外面函数的（类型不占地方，不算带进来的变量）
    pub fn local_type(self: *Body, name: []const u8, use: ast.Span) ?*Type {
        const l = self.outer_local(name) ?? return null;
        const e = const_init(self, l) ?? return null;
        if (e.data != .type_value) return null;
        l.used = true;
        code_index.index_local_type(self, use, l, e.data.type_value);
        return e.data.type_value;
    }

    // 推不出类型的局部（占位实例里的 const Child = S.Entity;，S 是占位的类型；走不到的分支里的；初值写错了的）写在类型的位置上
    //（List(Child)）：名字照样认——暂定登记到那个局部上，类型当成错的（不另报错）。不是这种情况是 false
    pub fn guessed_type(self: *Body, name: []const u8, use: ast.Span) bool {
        const l = self.outer_local(name) ?? return false;
        if (!l.guessed and !is_err(l.ty)) return false;
        l.used = true;
        code_index.index_guessed_local(self, use, l);
        return true;
    }

    // 同 find_local，这一层没有就往外面的函数找
    pub fn outer_local(self: *const Body, name: []const u8) ?*hir.Local {
        var at: ?*const Body = self;
        while (at) |x| : (at = x.parent) {
            if (x.find_local(name)) |l| return l;
        }
        return null;
    }

    pub fn find_local(self: *const Body, name: []const u8) ?*hir.Local {
        var i = self.names.items.len;
        while (i > 0) {
            i -= 1;
            if (self.names.items[i].name == name) return self.names.items[i].local;
        }
        return null;
    }
};

pub fn rep(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.err(code, b.at(span), fmt.alloc_print(b.al(), s));
}

/// 起线程、起任务的毛病（S119、S121）：结果正放进一个局部变量的先记着（它 detach 了、交出去了才报），不然当场报
pub fn warn_unless_waited(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    if (b.binding) b.later = mem.new(b.al(), hir.LaterWarning{ .code, .at = span, .text = fmt.alloc_print(b.al(), s) })
    else warn(b, code, span, s);
}

pub fn warn(b: *Body, code: []const u8, span: ast.Span, s: fmt.Interp) void {
    b.x.c.warn(code, b.at(span), fmt.alloc_print(b.al(), s));
}

// 给刚报的那条加一个改法（这个模块里的位置）
pub fn fix(b: *Body, title: []const u8, span: ast.Span, text: []const u8) void {
    b.x.c.fix(title, b.at(span), text);
}

pub fn tname(b: *Body, t: *const Type) []const u8 {
    return types.brief(b.al(), types.type_name(b.al(), t));
}

// “要 A、给的是 B”的两个名字：写出来一样时（两个模块里同名的类型）换成带模块的全名，不然报错看不出差在哪
pub fn tname_pair(b: *Body, want: *const Type, got: *const Type) [2][]const u8 {
    const p = tname(b, want);
    const q = tname(b, got);
    if (p != q) return .{ p, q };
    const x = placed_in(want);
    const y = placed_in(got);
    if (x != null and y != null and x != y) return .{ p, fmt.alloc_print(
        b.al(),
        $"{q}: '{y.display}' is written out in two places, and each is a type of its own; give it a name ('const Name = …;') and use that in both"
    ) };
    return .{ types.type_key(b.al(), want), types.type_key(b.al(), got) };
}

// 里头就地写的类型（HashMap(At, enum { open, done }) 的那个 enum）
fn placed_in(t: *const Type) ?*const types.Named {
    switch (t.data) {
        .pointer => |p| return placed_in(p.elem),
        .slice => |s| return placed_in(s.elem),
        .array => |a| return placed_in(a.elem),
        .optional => |x| return placed_in(x),
        .error_union => |u| return placed_in(u.payload),
        else => {},
    }
    const nd = #const_cast(t).named() ?? return null;
    if (nd.name.contains("in_place")) return nd;
    const env = nd.env ?? return null;
    for e in env.items { if (e.value is .ty x) if (placed_in(x)) |found| return found; }
    return null;
}

pub fn mk(b: *Body, ty: *Type, span: ast.Span, data: hir.ExprData) *hir.Expr {
    const e = mem.create(b.al(), hir.Expr);
    e.* = .{ .ty, .span = b.at(span), .data };
    return e;
}

// 已经有位置的（换个类型、包一层）
pub fn mk_at(b: *Body, ty: *Type, span: Span, data: hir.ExprData) *hir.Expr {
    const e = mem.create(b.al(), hir.Expr);
    e.* = .{ .ty, .span, .data };
    return e;
}

pub fn st(b: *Body, span: ast.Span, data: hir.StmtData) *hir.Stmt {
    const s = mem.create(b.al(), hir.Stmt);
    s.* = .{ .span = b.at(span), .data };
    return s;
}

pub fn new_block(b: *Body, span: ast.Span) *hir.Block {
    const blk = mem.create(b.al(), hir.Block);
    blk.* = .{ .span = b.at(span) };
    return blk;
}

pub fn error_expr(b: *Body, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().error_t, span, .undef);
}

pub fn is_err(t: *const Type) bool {
    return t.data == .error_;
}

// ---------------------------------------------------------------- 函数体

// 这个模块排着的函数体（签名都定了再查）
// first 以后的诊断里和前面一样的（编号、位置、说法）去掉
fn drop_repeats(w: *World, first: usize) void {
    var kept = first;
    for i in [first..w.diags.items.len) {
        const d = w.diags.items[i];
        var dup = false;
        for e in w.diags.items[0..first] {
            dup = dup
                or (e.code == d.code
                    and e.span.unit == d.span.unit
                    and e.span.begin == d.span.begin
                    and e.message == d.message);
        }
        if (dup) {
            if (d.severity == .error_) w.errors -= 1;
            continue;
        }
        w.diags.items[kept] = d;
        kept += 1;
    }
    w.diags.items = w.diags.items[0..kept];
    w.last = null;
}

pub fn check_bodies(c: *Checker) void {
    while (c.next_body < c.bodies.items.len) {
        if (c.w.cancelled() or c.w.out_of_guesses()) return; // 一个函数体一查：取消了马上停（drain 也看它，不会一直转）
        const func = c.bodies.items[c.next_body];
        c.next_body += 1;
        check_one(c, func);
    }
}

// 编辑器的索引要知道登记的是不是函数体里的（code_index.CodeIndex.in_body）；给原来的
pub fn in_body(w: *World, on: bool) bool {
    const ix = w.opts.index ?? return false;
    return mem.replace(&ix.in_body, on);
}

pub fn check_one(c: *Checker, func: *hir.Function) void {
    const from = c.w.diags.items.len;
    if (c.w.guessing) func.guessed = true;
    if (c.w.guesses_left) |n| c.w.guesses_left = n -| 1;
    const was = in_body(c.w, true);
    defer _ = in_body(c.w, was);
    if (func.test_decl) |t| check_test(c, func, t) else check_body(c, func);
    if (c.w.guessing) guesses.keep(c.w, func, from);
    reach(c.w, func); // 它用到的（依赖包里还没查的）排进各自的队列
}

// test "名字" { … } / 表测试 / fuzz 块：一个返回 !void 的函数（表测试多一个第几组的参数，fuzz 多一个输入）
pub fn new_test(c: *Checker, t: *ast.TestDecl, index: usize) void {
    const a = c.al();
    const tt = c.w.types;
    const kind = if (t.is_bench) "bench" else if (t.is_fuzz) "fuzz" else "test";
    const decl = mem.create(a, ast.FnDecl);
    decl.* = .{ .name = fmt.alloc_print(a, $"{kind} \"{t.name}\""), .name_span = t.name_span, .body = t.body };
    var params = List(*hir.Local).init(a);
    var ps = List(*Type).init(a);
    if (t.is_fuzz) { // 收输入的字节；带类型的参数在体的开头从字节切出来（fuzz_inputs）
        const typed = typed_fuzz(t);
        for p in t.fuzz {
            const cap = p.pattern;
            if (cap.by_ref or cap.destructure)
                c.err(
                    "S005", c.at(cap.span),
                    "a fuzz block's inputs are plain names: 'fuzz \"…\" |data| { … }' or 'fuzz \"…\" |n: u16, s: []const u8| { … }'"
                );
            if (typed and p.ty == null)
                c.err(
                    "S005", c.at(cap.span),
                    fmt.alloc_print(
                        a, $"'{cap.name}' needs a type: when one input of a fuzz block has a type, every one does"
                    )
                );
        }
        const at = if (t.fuzz.len > 0) t.fuzz[0].pattern.span else t.name_span;
        const name = if (typed or t.fuzz.len == 0 or t.fuzz[0].pattern.destructure) "_" else t.fuzz[0].pattern.name;
        const l = mem.create(a, hir.Local);
        l.* = .{ .name, .ty = tt.slice(tt.u8_t(), true), .span = c.at(at), .is_param = true, .used = typed };
        params.push(l);
        ps.push(l.ty);
    }
    if (t.table) |tb| {
        const l = mem.create(a, hir.Local);
        l.* = .{
            .name = "case_index",
            .ty = tt.usize_t(),
            .span = c.at(tb.span),
            .is_param = true,
            .used = true,
            .param_index = params.items.len as u32
        }; // 表头绑捕获时用
        params.push(l);
        ps.push(l.ty);
    }
    const func = mem.create(a, hir.Function);
    func.* = .{
        .decl,
        .display = decl.name,
        .symbol = fmt.alloc_print(a, $"{c.src().prefix}.{kind}.{index + 1}"),
        .unit = c.unit,
        .test_decl = t
    };
    func.params = params.to_owned_slice();
    func.ty = tt.function(ps.items, tt.error_union(tt.void_t));
    c.w.functions.push(c.w.a, func);
    c.bodies.push(a, func);
    ps.deinit();
}

fn check_test(c: *Checker, func: *hir.Function, t: *ast.TestDecl) void {
    const errors = c.w.errors;
    var b = Body{ .x = .{ .c }, .func };
    b.push_scope();
    const body_n = if (t.table) |tb| tb.data.for_loop.body else t.body.!;
    const body = new_block(&b, body_n.span);
    if (t.is_fuzz and typed_fuzz(t)) {
        fuzz_inputs(&b, func, t, body);
    } else if (t.is_fuzz and func.params[0].name != "_") {
        b.names.push(c.al(), .{ .name = func.params[0].name, .local = func.params[0] });
    }
    if (t.table) |tb| func.test_cases = table_case(&b, func, tb, body);
    if (body_n.data == .block) {
        push_stmts(&b, body, body_n.data.block.stmts);
    } else if (stmt(&b, body_n)) |x| {
        body.stmts.push(c.al(), x);
    }
    func.body = body;
    finish_body(&b, func, body_n.span, errors);
}

// 模糊测试块的输入带类型（|n: u16, p: Point|；不止一个也算）：不是原样的字节
fn typed_fuzz(t: *const ast.TestDecl) bool {
    return t.fuzz.len > 1 or (t.fuzz.len == 1 and t.fuzz[0].ty != null);
}

// 带类型的输入（syntax.md 第 18 节）：体的开头 std.core.diag.fuzz.begin(data)，每个参数 const 名字 = take(T, 是不是最后一个)
fn fuzz_inputs(b: *Body, func: *hir.Function, t: *ast.TestDecl, body: *hir.Block) void {
    const a = b.al();
    const s = t.name_span;
    const data = local_ref(b, func.params[0], s);
    body.stmts.push(a, st(b, s, .{ .expr = call_std(b, "std.diag.fuzz", "begin", &.{}, &.{data}, b.at(s)) }));
    for p, k in t.fuzz, [0..) {
        const tn = p.ty;
        if (tn == null) continue; // 报过了
        const ty = resolve_type(b.ctx(), tn);
        if (is_err(ty)) continue;
        const cap = p.pattern;
        const last = hir.Value{ .bool_ = k + 1 == t.fuzz.len };
        const v = call_std(b, "std.diag.fuzz", "take", &.{ .{ .ty = ty }, last }, &.{}, b.at(cap.span));
        const l = mem.create(a, hir.Local);
        l.* = .{ .name = cap.name, .ty, .span = b.at(cap.span) };
        body.stmts.push(a, var_stmt(b, cap.span, l, v));
        if (cap.name != "_") b.names.push(a, .{ .name = cap.name, .local = l });
    }
}

// 表测试的头 for c in cases：cases 是数组或者指向数组的指针（组数编译期就知道，build.md 第 3 节），
// 捕获同 for 的（|c|、|*c|、解构）；返回组数
fn table_case(b: *Body, func: *hir.Function, tb: *ast.Node, body: *hir.Block) u32 {
    const f = tb.data.for_loop;
    if (f.operands.len != 1 or f.captures.len != 1 or f.operands[0].data == .range) {
        rep(
            b, "S002", tb.span,
            $"a table test takes one array of cases and one capture: 'test \"…\" for c in cases {{ … }}'"
        );
        for *cap in f.captures { declare_failed(b, cap); }
        return 0;
    }
    var xs = check(b, f.operands[0], null);
    var t = xs.ty;
    if (t.data == .pointer and !t.data.pointer.many and t.data.pointer.elem.data == .array) {
        xs = mk_at(b, t.data.pointer.elem, xs.span, .{ .deref = xs });
        t = t.data.pointer.elem;
    }
    if (t.data != .array) {
        if (!is_err(t))
            rep(
                b, "S002", f.operands[0].span,
                $"a table test needs an array of cases (its length is known when compiling), found {tname(b, xs.ty)}"
            );
        for *cap in f.captures { declare_failed(b, cap); }
        return 0;
    }
    if (!is_place(xs)) {
        const tmp = hidden_local(b, "__cases", t, f.operands[0].span);
        body.stmts.push(b.al(), var_stmt(b, f.operands[0].span, tmp, xs));
        xs = local_ref(b, tmp, f.operands[0].span);
    }
    const cap = &f.captures[0];
    var v = mk(b, t.data.array.elem, cap.span, .{ .index = .{
        .base = xs,
        .index = local_ref(b, func.params[^1], cap.span),
        .checked = false
    } }); // 运行时只给 0..组数
    if (cap.by_ref and !cap.destructure) v = addr_of(b, v, cap.span);
    bind_capture(b, cap, v, body);
    return t.data.array.len as u32;
}

fn check_body(c: *Checker, func: *hir.Function) void {
    if (func.body != null) return;
    const errors = c.w.errors;
    const first_diag = c.w.diags.items.len;
    func.checking = true;
    var b = Body{
        .x = .{
            .c,
            .owner = func.owner,
            .env = func.env,
            .self_t = func.self_t,
            .iface = func.iface,
            .bounds = func.bounds
        },
        .func
    };
    b.push_scope();
    for p in func.params {
        if (p.name == "_") continue;
        if (b.find_local(p.name) != null) {
            c.err("S003", p.span, fmt.alloc_print(c.al(), $"parameter '{p.name}' is declared twice"));
        } else if (hide_symbol(c, p.name)) |s| {
            if (s.kind != .builtin_module) {
                c.err(
                    "S003", p.span,
                    fmt.alloc_print(
                        c.al(), $"parameter '{p.name}' shadows a declaration of this module; give it another name"
                    )
                );
                note_shadowed(c, s);
            }
        }
        b.names.push(c.al(), .{ .name = p.name, .local = p });
    }
    const f = func.decl;
    // noalias 说的是“这个参数指着的内存和别的参数不重叠”：只有指针、切片有指着的东西
    for dp in f.params {
        if (!dp.is_noalias) continue;
        for p in func.params {
            if (p.name != dp.name or p.ty.data == .pointer or p.ty.data == .slice) continue;
            c.err(
                "S025", b.at(dp.span),
                fmt.alloc_print(
                    c.al(),
                    $"'noalias' is for a pointer or slice parameter (what it points at doesn't overlap the other parameters), not {tname(&b, p.ty)}"
                )
            );
        }
    }
    // 泛型参数（$T）也不许和这个模块里的名字重名：fn f(args: $A) 里 A 盖住了模块的 A，后面 A.xxx 的报错会指到不相干的地方
    for dp in f.params {
        var tvars = RawList([]const u8){};
        defer tvars.deinit(c.al());
        infer_vars(dp.ty, &tvars, c.al());
        for tv in tvars.items {
            if (hide_symbol(c, tv)) |s| {
                if (s.kind != .builtin_module) {
                    c.err(
                        "S003", b.at(dp.span),
                        fmt.alloc_print(
                            c.al(), $"type parameter '${tv}' shadows a declaration of this module; give it another name"
                        )
                    );
                    note_shadowed(c, s);
                }
            }
        }
    }
    const body = f.body.!;
    const blk = new_block(&b, body.span);
    if (func.naked) naked_body(&b, func, body);
    push_stmts(&b, blk, body.data.block.stmts);
    func.body = blk;
    finish_body(&b, func, body.span, errors);
    if (b.ct_error_mark) |m| c.w.drop_since(m.diags, c.at(.{ .begin = f.name_span.begin, .end = body.span.end }));
    if (func.site.end > func.site.begin and c.w.diags.items.len > first_diag) {
        // 泛型的实例：先指到第一次调它的地方（用的人要看的），再指到实例造出来的地方
        if (func.owner != null) {
            if (c.w.first_call.get(func)) |at|
                c.w.note_since(first_diag, at, fmt.alloc_print(c.al(), $"in '{func.display}', called here"));
        }
        c.w.note_since(first_diag, func.site, fmt.alloc_print(c.al(), $"in the instance '{func.display}' made here"));
        note_made_chain(c.w, first_diag, func);
    }
    if (func.version_of != null) drop_repeats(c.w, first_diag); // 多版本：同一段体查几遍报的一样的错只留一个
    func.has_errors = c.w.errors > errors;
    func.checking = false;
}

// @naked 的函数（syntax.md 第 19.3 节）：没有栈帧，体里只能是 #asm 的语句（局部变量、调用、return 的值都要栈或者约定好的寄存器）；
// 返回 void 或者 noreturn（返回值由汇编放进寄存器）；走到末尾是 unreachable（汇编自己 bx lr / 跳走）。
// 参数只能是标量（整数、浮点、指针、bool）：按 C 的约定一个占一个寄存器，汇编照约定读（#asm 不能引用它们，builtins.bsl 查）
fn naked_body(b: *Body, func: *hir.Function, body: *ast.Node) void {
    const sig = func.ty.!.data.function;
    const ret = sig.ret;
    if (ret.data != .void_ and ret.data != .noreturn)
        rep(
            b, "S025", func.decl.name_span,
            $"a '@naked' function returns void or noreturn: its '#asm' puts the result in the registers itself"
        );
    for p, i in sig.params, [0..) {
        const ok = switch (p.data) {
            .int, .float, .bool_, .pointer => true,
            .optional => |o| o.data == .pointer, // 可空的指针也是一个指针
            else => false,
        };
        if (!ok)
            rep(
                b, "S025", func.decl.params[i].span,
                $"a '@naked' function's parameters are integers, floats, bools or pointers: one register each under the C calling convention, found {tname(b, p)}"
            );
    }
    const stmts: []*ast.Node = if (body.data == .block) body.data.block.stmts else &.{body};
    for s in stmts {
        if (s.data == .builtin_call and s.data.builtin_call.name == "asm") continue;
        rep(
            b, "S025", s.span,
            $"a '@naked' function's body is only '#asm(…)' statements (it has no stack frame for locals, calls or a return value)"
        );
        return;
    }
}

// deinit 什么也不做的（包着切片的迭代器：里头那个没有要放的）：放不放一样，不催
fn idle_release(w: *World, ty: *Type) bool {
    const f = method_of(w, ty, "deinit") ?? return false;
    return does_nothing(w, f, 4);
}

fn does_nothing(w: *World, f: *hir.Function, depth: u32) bool {
    if (depth == 0 or !ensure_body(w, f)) return false;
    return f.body.!.stmts.items.all(|x| => idles(w, x, depth));
}

// 这条语句什么也不做：空的块、条件编译期就是假的 if、调的函数也什么都不做
fn idles(w: *World, s: *const hir.Stmt, depth: u32) bool {
    return switch (s.data) {
        .expr => |e| if (e.data is .call c) does_nothing(w, c.callee, depth - 1) else is_constant(e),
        .block => |b| b.stmts.items.all(|x| => idles(w, x, depth)),
        .if_ => |i| if (i.cond.data is .bool_ on) (if (on) idles(w, i.then, depth)
            else if (i.otherwise) |o| idles(w, o, depth) else true) else false,
        else => false
    };
}

// 函数体查完：!void 走到末尾补上没错的 return，别的走得到末尾时报错；没用到的局部变量
pub fn finish_body(b: *Body, func: *hir.Function, body_span: ast.Span, errors: u32) void {
    const blk = func.body.!;
    const ret = func.ty.!.data.function.ret;
    const void_err = ret.data == .error_union and ret.data.error_union.payload.data == .void_;
    const end = ast.Span{ .begin = if (body_span.end > 0) body_span.end - 1 else body_span.end, .end = body_span.end };
    const whole = hir.Stmt{ .span = b.at(end), .data = .{ .block = blk } };
    if (void_err and !terminates(&whole)) {
        blk.stmts.push(b.al(), st(b, end, .{ .return_ = .{ .value = mk(b, ret, end, .{ .err_wrap_ok = null }) } }));
    }
    if (b.x.c.w.broken_within(b.at(body_span))) return; // 有一句没读进来：到不到得了末尾、用没用到都说不准
    const reaches = !terminates(&whole);
    if (!func.naked and ret.data != .void_ and !is_err(ret) and !void_err and reaches and !b.tail_said) { // 裸函数由汇编返回
        if (ret.data == .noreturn) {
            rep(b, "S014", end, $"a noreturn function must not reach its end");
        } else if (tail_choice(func)) |last| { // 最后是个每支都给值的 switch、if（Rust 的 match）
            rep(
                b, "S014", .{ .begin = last.begin, .end = last.begin + #min(last.end - last.begin, 6) },
                $"'{func.decl.name}' returns {tname(b, ret)}: the result is given with 'return' (a value on the last line isn't returned on its own)"
            );
            const text = n_text(b, last);
            const closed = b.x.c.w.prog.units.items[b.at(last).unit].text[b.at(last).end..].trim_start()
                .starts_with(";");
            fix(b, "write 'return'", last, fmt.alloc_print(b.al(), $"return {text}{if (closed) "" else ";"}"));
        } else {
            rep(
                b, "S014", end,
                $"'{func.decl.name}' returns {tname(b, ret)} but this path reaches the end without 'return'"
            );
        }
    }
    if (b.x.c.w.errors > errors) return; // 有错的函数不报没用到的（出错的表达式里用到的没记上）
    if (is_err(ret) or (ret.data == .error_union and is_err(ret.data.error_union.payload))) return; // 返回类型就出了错：体里也查不全
    if (!func.naked) for p in func.params { unused(b, p, "parameter "); } // 裸函数的参数由汇编照约定读
    for l in b.locals.items {
        unused(b, l, "");
        if (l.later) |x| { if (l.let_go or l.copied) warn(b, x.code, x.at, $"{x.text}"); }
        big_local(b, l);
    }
    warn_release_hints(b);
    var told = false; // 分配器是参数收来的：它要是个区的，怎么写就不用还（一个函数说一次）
    for l in b.owned.items {
        if (!l.used or l.released or regions.in_region(b, l) or idle_release(b.x.c.w, l.ty)) continue;
        const handed = method_of(b.x.c.w, l.ty, "to_owned_slice") != null; // 列表：里面的东西交得出去
        b.x.c.warn(
            "S106", l.span,
            fmt.alloc_print(
                b.al(),
                $"'{l.name}' has a 'deinit' but is never released: call '{l.name}.deinit(…)' on every exit, or hand it over{if (handed) fmt.alloc_print(b.al(), $" ('{l.name}.to_owned_slice()' hands over what's in it)") else ""}"
            )
        );
        if (!told) if (l.fed_field) |field| { // 分配器在结构体的字段里
            const at = b.at(field);
            told = true;
            b.x.c.note(
                at,
                "when what's in this field is always an arena's allocator, say so, '@arena' in front of it: what's made from it goes all at once, with nothing to call"
            );
            if (!b.x.c.span_text(at).starts_with("@"))
                b.x.c.guess("mark the field '@arena'", .{ ..at, .end = at.begin }, "@arena ");
        };
        if (!told) for p in func.params {
            if (p != l.fed_param) continue; // 收两个分配器的：说它用的那个
            told = true;
            b.x.c.note(
                p.span,
                fmt.alloc_print(
                    b.al(),
                    $"when '{p.name}' is always an arena's, say so, '@arena {p.name}: …' (or take the arena itself, 'arena: *mem.Arena'): what's made from it goes all at once, with nothing to call"
                )
            );
            // 是不是区的只有写的人知道：猜的
            if (!b.x.c.span_text(p.span).starts_with("@"))
                b.x.c.guess("mark the parameter '@arena'", .{ ..p.span, .end = p.span.begin }, "@arena ");
            break;
        }
    }
}

// var buf: [100_000_000]u64 = undefined;：整个放在栈上，一进这个函数就把栈用完（只在编译期跑的函数不管）
fn big_local(b: *Body, l: *hir.Local) void {
    const most: u64 = 1 << 20;
    if (is_err(l.ty) or (if (b.func) |f| f.comptime_only else true)) return;
    const size = types.type_size(&b.tt().layout, l.ty);
    if (size < most) return;
    const shown = if (size >> 30 != 0) fmt.alloc_print(b.al(), $"{size as f64 / (1 << 30) as f64:.1} GB")
        else fmt.alloc_print(b.al(), $"{size as f64 / (1 << 20) as f64:.1} MB");
    const elem = if (l.ty.data is .array x) x else null;
    const how = if (elem) |x| fmt.alloc_print(b.al(), $"'mem.alloc(a, {tname(b, x.elem)}, {x.len})'")
        else fmt.alloc_print(b.al(), $"'mem.create(a, {tname(b, l.ty)})'");
    b.x.c.warn(
        "S122", l.span,
        fmt.alloc_print(
            b.al(),
            $"'{l.name}' puts {shown} on the stack, and a stack holds a few MB at most: allocate it ({how}), or make it a 'var' of the module"
        )
    );
}

fn unused(b: *Body, l: *hir.Local, what: []const u8) void {
    if (l.used or l.hidden or l.name.len == 0 or l.name[0] == '_' or is_err(l.ty)) return;
    if (l.written) return warn_only_written(b, l);
    if (l.is_param and l.name == "self") return; // 接口要的方法不一定看得着自己：名字改不了，不提醒
    b.x.c.warn(
        "S103", l.span,
        fmt.alloc_print(
            b.al(),
            $"{what}'{l.name}' is never used (write '_ = {l.name};', or name it '_{l.name}' if that's on purpose)"
        )
    );
    // 名字在位置的开头（参数 x: T）或结尾（捕获 |*x|）
    const text = b.x.c.span_text(l.span);
    const at: ?u32 = if (text.starts_with(l.name)) l.span.begin
        else if (text.ends_with(l.name)) l.span.end - l.name.len as u32
        else null;
    if (at != null)
        b.x.c.fix(
            fmt.alloc_print(b.al(), $"rename it to '_{l.name}'"),
            .{ .unit = l.span.unit, .begin = at, .end = at },
            "_"
        );
}

// const / var 声明的局部；占位实例（和它带出来的实例）里推不出类型的登记成暂定的（hir.Local.guessed、CodeIndex.tentative）
fn declare_var(b: *Body, v: *ast.VarDecl, ty: *Type) *hir.Local {
    const guessed = is_err(ty) and (b.x.c.w.guessing or in_placeholder(b));
    const was_t = if (guessed) code_index.set_tentative(b.x.c, true) else false;
    const l = declare_local(b, v.name, v.name_span, ty, !v.is_const);
    if (guessed) _ = code_index.set_tentative(b.x.c, was_t);
    l.guessed = guessed;
    return l;
}

// 在 LSP 给没人用的泛型造的占位实例里（code_index.bsl 的 placeholder_fn）：类型参数是猜的
pub fn in_placeholder(b: *const Body) bool {
    const f = b.func ?? return false;
    return f.symbol.index_of(types.placeholder_mark) != null;
}

pub fn declare_local(b: *Body, name: []const u8, span: ast.Span, ty: *Type, is_mut: bool) *hir.Local {
    const l = mem.create(b.al(), hir.Local);
    l.* = .{ .name, .ty, .span = b.at(span), .is_mut, .depth = b.depth };
    if (name == "_") return l;
    // 局部的类型别名（const X = #Int(…);）着类型色，同它用到的地方
    code_index.index_decl(b.x.c, b.at(span), name, if (ty.data == .meta) .type else .local, is_mut);
    if (ty.data == .meta) check_name(b.x.c, name, b.at(span), "type", true)
    else check_name(b.x.c, name, b.at(span), "variable", false); // 局部的类型别名照类型起名
    b.locals.push(b.al(), l);
    if (b.find_local(name)) |prev| {
        rep(b, "S003", span, $"'{name}' shadows another local; give it another name");
        b.x.c.note(prev.span, "the other one is here");
    } else if (hide_symbol(b.x.c, name)) |s| {
        if (s.kind != .builtin_module) {
            rep(b, "S003", span, $"'{name}' shadows a declaration of this module; give it another name");
            note_shadowed(b.x.c, s);
        }
    }
    b.names.push(b.al(), .{ .name, .local = l });
    return l;
}

// 被盖住的是模块里的哪个：指到它的声明（import 进来的指到那条 import）
fn note_shadowed(c: *Checker, s: *const Symbol) void {
    if (s.span.unit == no_unit) return;
    c.note(
        s.span,
        if (s.is_import) "the module's name is imported here"
        else if (s.kind == .fn_) "the module's function is declared here"
        else if (s.kind == .type) "the module's type is declared here"
        else "the module's declaration is here"
    );
}

// ---------------------------------------------------------------- 语句

// 一串语句：走不到的（return / break / continue / unreachable 后面的）警告一次（S104），照样查。
// 编译期就知道条件的 if / switch 走到的那支走不下去（if (#type_kind(T) != .int) return 1;）时，后面的在这个实例 / 平台上不查也不生成
// （同 Zig；别的实例、平台上走得到，所以也不报 S104）：同不查的那支，里面用到的名字记成用过、给 LSP 试着查一遍
pub fn push_stmts(b: *Body, blk: *hir.Block, stmts: []*ast.Node) void {
    b.depth += 1;
    defer leave_block(b, blk);
    var dead = false;
    var broken = false; // 上一条里有错：条件认不出来的 while 看着像出不去，后面的别说走不到
    for s, k in stmts, [0..) {
        if (!dead and blk.stmts.items.len != 0 and diverges(blk.stmts.items[^1])) {
            const said = s.data == .unreachable_lit; // 自己写着走不到的，不用再说
            if (!broken and !said) warn(b, "S104", s.span, $"this code is never reached");
            dead = true;
        }
        const errors = b.x.c.w.errors;
        const h = stmt(b, s) ?? continue;
        broken = b.x.c.w.errors != errors;
        blk.stmts.push(b.al(), h);
        // 编译期展开的循环（for f in #fields(T) { if (…) return …; }）某一轮走掉了：也是只在这个实例上
        if (k + 1 < stmts.len and (!diverges(h) or s.data == .for_loop) and diverges_here(h)) {
            skip_stmts(b, stmts[k + 1 ..]);
            note_release_hints(b, stmts[0 .. k + 1]);
            return;
        }
    }
    note_release_hints(b, stmts); // 块里声明的变量还在作用域里
    note_released_twice(b, stmts);
}

// 带捕获的一支、循环的体：捕获是里层的变量，不带花括号的也一样（生成的代码里它们在自己的块里，出了块栈槽就交还）
pub fn open_capture(b: *Body) void {
    b.push_scope();
    b.depth += 1;
}

pub fn close_capture(b: *Body, blk: *hir.Block) void {
    leave_block(b, blk);
    b.pop_scope();
}

// 出了一层 { }：里面的局部变量、临时值的存储没了；外层还存着它们地址的变量记成悬空。
// 块里已经 return 了的，后面读不到；break / continue 走掉的，循环里声明的变量也到头了，只有循环外面的还读得到
fn leave_block(b: *Body, blk: *hir.Block) void {
    b.depth -= 1;
    if (b.borrows.items.len == 0) return;
    var most = b.depth;
    for s in blk.stmts.items {
        if (terminates(s)) {
            b.borrows.items = b.borrows.items[0..keep_borrows(b)];
            return;
        }
        if (diverges(s) and b.loops.items.len != 0) most = #min(most, b.loops.items[^1].outside);
    }
    var kept: usize = 0;
    for br in b.borrows.items {
        if (br.of.depth <= b.depth) {
            b.borrows.items[kept] = br;
            kept += 1;
        } else if (br.holder.depth <= most) { // 拿着地址的那个还在
            br.holder.stale = br.of;
            br.holder.stale_field = br.field;
            br.holder.stale_at = br.at;
            br.holder.stale_named = br.named;
        }
    }
    b.borrows.items = b.borrows.items[0..kept];
}

// 只留下指着的还在的那些，给出留了几条
fn keep_borrows(b: *Body) usize {
    var kept: usize = 0;
    for br in b.borrows.items {
        if (br.of.depth > b.depth) continue;
        b.borrows.items[kept] = br;
        kept += 1;
    }
    return kept;
}

// 赋值 lhs = rhs：rhs 是里层块的局部变量、&.{ … } 的临时值的地址，lhs 是外层 { } 声明的变量（或者它的字段）时记下，
// 出了那个块它就悬空（safety.md 第 2 节）。这个位置重新存了值，原来记的就不算了
fn note_borrow(b: *Body, lhs: *hir.Expr, rhs: *hir.Expr, at: ast.Span) void {
    // 切片的元素（xs[i]、for *r in xs 的 r.*）记在拿着切片的那个变量上；别的经指针到的地方不跟
    const holder = place_local(lhs) ?? held_by(lhs) ?? return;
    const field: i32 = if (lhs.data == .local) -1
        else if (lhs.data == .field and lhs.data.field.base.data == .local) lhs.data.field.index as i32
        else if (lhs.data is .index i and i.base.data is .field f and f.base.data == .local) f.index as i32 // list.items[i]
        else -2;
    var kept: usize = 0;
    for br in b.borrows.items {
        if (br.holder == holder and (field == -1 or br.field == field)) continue;
        b.borrows.items[kept] = br;
        kept += 1;
    }
    b.borrows.items = b.borrows.items[0..kept];
    if (holder.stale != null and (field == -1 or holder.stale_field == field)) holder.stale = null;
    if (b.paste != null or b.ct_block_depth > 0) return;
    const of = escaping_local(rhs) ?? return;
    if (of.is_param or of == holder or of.depth <= holder.depth) return;
    b.borrows.push(b.al(), .{
        .holder, .of, .field, .at = b.at(at), .named = if (of.hidden) inner_name(b, b.at(at), holder.depth) else null
    });
}

// 这段代码里写到的、声明得比第 depth 层深的变量（q = q.where(|e| => e.on >= d) 的 d）
fn inner_name(b: *Body, at: Span, depth: u32) ?*const hir.Local {
    const text = b.x.c.span_text(at);
    for x in b.names.items {
        if (x.local.hidden or x.local.depth <= depth or x.name.len == 0) continue;
        if (find_word(text, x.name, 0) != null) return x.local;
    }
    return null;
}

const temp_note = "('&.{ … }' with runtime values and '&T{ … }' live until the '}' of the block they are written in)";

/// 读到了 l，它里面还存着已经结束的块里的地址：报一次（同别的 S031，查完所有函数体才报，只在编译期跑的函数不报）
pub fn report_stale(b: *Body, l: *hir.Local, at: ast.Span) void {
    const of = l.stale ?? return;
    l.stale = null;
    const w = b.x.c.w;
    const func = b.func ?? return;
    if (b.paste != null or b.ct_block_depth > 0 or in_type_fn(b) or w.escapes_reported) return;
    const temp = of.hidden and (of.name == "__lit" or of.name == "__elems");
    const inner = if (temp) l.stale_named else null;
    const what = if (inner) |x| fmt.alloc_print(
        w.a, $"'{l.name}' still points into '{x.name}', a variable of a block that has ended"
    )
        else if (temp) fmt.alloc_print(
            w.a, $"'{l.name}' still points at a temporary of a block that has ended {temp_note}"
        )
        else if (of.hidden) fmt.alloc_print(
            w.a, $"'{l.name}' still holds a lambda whose context was on the stack of a block that has ended"
        )
        else fmt.alloc_print(w.a, $"'{l.name}' still points into '{of.name}', a variable of a block that has ended");
    w.escapes.push(w.a, .{
        .func,
        .key = "block",
        .at = b.at(at),
        .decl = l.stale_at,
        .message = fmt.alloc_print(
            w.a,
            $"{what}: its storage is gone; {if (inner) |x| fmt.alloc_print(w.a, $"declare '{x.name}'") else if (of.hidden and !temp) "declare what it captures" else "declare the value"} in the outer block, next to '{l.name}'{if (inner == null and of.hidden and !temp and b.loops.items.len == 0) " (one per turn when it was made in a loop), or pass it as an argument" else ""}"
        ),
        .name = l.name,
        .note = "the address was stored here"
    });
}

// 编译期就知道走不到、不查的代码（编译期的 if 没走的那支、走到的那支走不下去以后的语句、编译期的 switch 没走到的分支）：
// 里面用到的名字记成用过，给 LSP 试着查一遍（着色、跳转）
pub fn skip_node(b: *Body, n: *ast.Node) void {
    mark_used_in(b, n);
    shadow_check(b, n);
}

// 一串语句包成一个块一起（前面声明的后面用得到）
fn skip_stmts(b: *Body, stmts: []*ast.Node) void {
    const n = mem.create(b.al(), ast.Node);
    n.* = .{ .span = .{ .begin = stmts[0].span.begin, .end = stmts[^1].span.end }, .data = .{ .block = .{ .stmts } } };
    skip_node(b, n);
}

pub fn block(b: *Body, n: *ast.Node, stmts: []*ast.Node) *hir.Block {
    const blk = new_block(b, n.span);
    b.push_scope();
    push_stmts(b, blk, stmts);
    b.pop_scope();
    return blk;
}

// ---------------------------------------------------------------- 分支的提示（#branch_hint，syntax.md 第 11 节）

// 分支体的第一句是 #branch_hint(.likely / .unlikely / .cold / .unpredictable)：认下这句（查体时不再报放错了地方），给出提示。
// 实参不对的在查那句时报（builtins.bsl），这里当没有
pub fn branch_hint(b: *Body, body: ?*ast.Node) hir.Hint {
    const n = body ?? return .none;
    if (n.data != .block or n.data.block.stmts.len == 0) return .none;
    const first = n.data.block.stmts[0];
    if (first.data != .builtin_call or !(first.data.builtin_call.name == "branch_hint")) return .none;
    b.branch_hints.push(b.al(), first);
    return hint_named(first.data.builtin_call.args);
}

pub fn hint_named(args: []*ast.Node) hir.Hint {
    if (args.len != 1 or args[0].data != .enum_lit) return .none;
    const s = args[0].data.enum_lit;
    if (s == "likely") return .likely;
    if (s == "unlikely") return .unlikely;
    if (s == "cold") return .cold;
    if (s == "unpredictable") return .unpredictable;
    return .none;
}

// cold 的一边走到的概率：同检查失败的分支（1 : 2^20 - 1，emit.bsl）；unlikely 是 llvm.expect 的 1 : 2000
const cold_odds: f64 = 1.0 - 1.0 / 1048576.0;

// 两边的提示换算到条件上：unpredictable 包成 #unpredictable（生成时跳转标 !unpredictable），别的是 llvm.expect（cold 带概率）
pub fn hinted(b: *Body, cond: *hir.Expr, then_hint: hir.Hint, else_hint: hir.Hint, at: ast.Span) *hir.Expr {
    if (then_hint == .none and else_hint == .none) return cond;
    const tt = b.tt();
    if (then_hint == .unpredictable or else_hint == .unpredictable)
        return intrinsic(b, tt.bool_t, at, .unpredictable, &.{cond});
    const up = then_hint == .likely or else_hint == .unlikely or else_hint == .cold; // 条件多半成立
    const down = then_hint == .unlikely or then_hint == .cold or else_hint == .likely;
    if (up and down) {
        rep(b, "S002", at, $"the branch hints of the two sides say opposite things");
        return cond;
    }
    const want = mk(b, tt.bool_t, at, .{ .bool_ = up });
    if (then_hint != .cold and else_hint != .cold) return intrinsic(b, tt.bool_t, at, .expect, &.{ cond, want });
    return intrinsic(b, tt.bool_t, at, .expect, &.{ cond, want, mk(b, tt.f64_t(), at, .{ .float = cold_odds }) });
}

// if / while 的体：块，或者一条语句（放进自己的作用域）
pub fn branch(b: *Body, n: *ast.Node) *hir.Stmt {
    if (n.data == .block) return st(b, n.span, .{ .block = block(b, n, n.data.block.stmts) });
    b.push_scope();
    const s = stmt(b, n);
    b.pop_scope();
    return s ?? st(b, n.span, .{ .block = new_block(b, n.span) });
}

pub fn stmt(b: *Body, n: *ast.Node) ?*hir.Stmt {
    if (b.masks.items.len > 0) { // #where 的块里：只收给向量的赋值、局部常量和套着的 #where
        const ok = n.data == .assign
            or n.data == .var_decl
            or (n.data == .builtin_call and n.data.builtin_call.name == "where");
        if (!ok) {
            rep(
                b, "S002", n.span,
                $"inside '#where' go assignments to vectors, local constants and another '#where' (every lane runs; control flow would leave some lanes behind)"
            );
            return null;
        }
    }
    switch (n.data) {
        .builtin_call => |bc| if (bc.name == branch_mark) return text_branch(b, bc.args[0]),
        else => {},
    }
    switch (n.data) {
        .var_decl => |v| return local_var(b, n, v),
        .assign => |a| return assign(b, n, a),
        .block => |blk| {
            const inside = block(b, n, blk.stmts);
            b.facts.append_slice(b.al(), b.left.items); // 走完它才到后面：里面知道的接着算数
            return st(b, n.span, .{ .block = inside });
        },
        .defer_stmt => |d| return defer_stmt(b, n, d),
        .if_expr => |i| {
            if (i.capture != null or i.else_capture != null) return if_capture(b, n, i);
            const then_hint = branch_hint(b, i.then); // 先认下两边的 #branch_hint（编译期就知道走哪支时也要：查那支时不报）
            const else_hint = branch_hint(b, i.otherwise);
            const pre = new_block(b, n.span);
            var bound: []Scoped = &.{};
            const errors = b.x.c.w.errors;
            const cond = named_condition(b, i.cond, pre, &bound);
            const known = b.known_choice(cond, errors);
            if (known != null and bound.len == 0) { // 条件编译期就知道（f.type == i32、常量）：只查走得到的那支；包在 if (true) 里，后面的语句不算走不到（S104），
                // 走到的那支走不下去时后面的不查（push_stmts）
                const yes = known;
                const other: ?*ast.Node = if (yes) i.otherwise else i.then;
                if (other != null) skip_node(b, other); // 不查的那支（别的平台的代码）里用到的不算没用过
                const taken: ?*ast.Node = if (yes) i.then else i.otherwise;
                const s = if (taken != null) branch(b, taken) else null;
                if (taken != null) b.facts.append_slice(b.al(), b.left.items);
                const always = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true });
                return st(b, n.span, .{ .if_ = .{
                    .cond = always,
                    .then = s ?? st(b, n.span, .{ .block = new_block(b, n.span) }),
                    .otherwise = null
                } });
            }
            b.runtime_depth += 1; // 运行时才知道走哪支
            defer b.runtime_depth -= 1;
            const saved = b.facts.items.len;
            b.assume_choice(cond, true);
            const outside = b.names.items.len;
            b.names.append_slice(b.al(), bound);
            var mark = b.x.c.w.mark();
            const then = branch(b, i.then);
            note_unpruned(b, cond, false, mark);
            const yes = b.known_after(saved);
            b.names.items = b.names.items[0..outside];
            b.facts.items = b.facts.items[0..saved];
            b.assume_choice(cond, false);
            mark = b.x.c.w.mark();
            const otherwise: ?*hir.Stmt = if (i.otherwise) |o| branch(b, o) else null;
            note_unpruned(b, cond, true, mark);
            b.join_if(saved, then, yes, otherwise);
            const s = st(b, n.span, .{ .if_ = .{
                .cond = hinted(b, cond, then_hint, else_hint, i.cond.span),
                .then,
                .otherwise
            } });
            if (pre.stmts.items.len == 0) return s;
            pre.stmts.push(b.al(), s);
            return st(b, n.span, .{ .block = pre });
        },
        .while_loop => |w| {
            const k = enter_label(b, n, w.label);
            defer b.labels.items = b.labels.items[0..k];
            return while_loop(b, n, w);
        },
        .return_expr => |value| return return_stmt(b, n, value),
        .break_expr => |label| {
            label_use(b, n, label);
            const l = find_loop(b, label, n.span, true) ?? return null;
            l.used_break = true;
            return st(b, n.span, .{ .break_ = .{ .target = l.w } });
        },
        .continue_expr => |cn| {
            label_use(b, n, cn.label);
            const l = find_loop(b, cn.label, n.span, false) ?? return null;
            if (l.dispatch) |cur| { // continue :sw 值：带标签的 switch 再分派一次
                const v = cn.value;
                if (v == null) {
                    rep(
                        b, "S013", n.span,
                        $"'continue :{cn.label}' takes the value to switch on next: 'continue :{cn.label} .next'"
                    );
                    return null;
                }
                const blk = new_block(b, n.span);
                const to = expr(b, v, cur.ty);
                const known = hir.const_int(to);
                if (known == null) l.hops += 1;
                blk.stmts.push(b.al(), st(b, n.span, .{ .assign = .{ .lhs = local_ref(b, cur, n.span), .rhs = to } }));
                blk.stmts.push(b.al(), st(b, n.span, .{ .continue_ = .{ .target = l.w, .to = known } }));
                return st(b, n.span, .{ .block = blk });
            }
            if (cn.value) |v| {
                rep(
                    b, "S002", v.span,
                    $"only a labeled switch takes a value with 'continue' ('sw: switch (x) {{ … continue :sw y; }}')"
                );
                return null;
            }
            if (l.iter) |it| { // 反射循环：跳出这一遍
                l.used_cont = true;
                return st(b, n.span, .{ .break_ = .{ .target = it } });
            }
            if (l.cont) |cw| return st(b, n.span, .{ .continue_ = .{ .target = cw } }); // for (查询)：最里层的下一个
            return st(b, n.span, .{ .continue_ = .{ .target = l.w } });
        },
        .unreachable_lit => return st(b, n.span, .unreachable_),
        .for_loop => |f| {
            const k = enter_label(b, n, f.label);
            defer b.labels.items = b.labels.items[0..k];
            return for_loop(b, n, f);
        },
        .switch_expr => |sw| {
            const k = enter_label(b, n, sw.label);
            defer b.labels.items = b.labels.items[0..k];
            const s = switch_lower(b, n, sw, null, .{});
            b.facts.append_slice(b.al(), b.left.items); // 每一支都知道的（switch_lower 合好了留在它自己的作用域里）
            return s;
        },
        .comptime_expr => |value| {
            if (value.data == .block) {
                if (at_compile_time(b))
                    return st(b, n.span, .{ .block = block(b, value, value.data.block.stmts) }); // 已经在编译期跑了
                return comptime_block(b, value, n.span);
            }
            return expr_stmt(b, check(b, n, null), n.span); // comptime f(…);
        },
        .unsupported => |what| {
            b.x.c.unsupported(b.at(n.span), what);
            return null;
        },
        .error_node => return null,
        else => {
            if (n.data is .binary x and x.op == .lt)
                if (b.x.c.span_text(b.at(.{ .begin = x.op_span.begin, .end = x.op_span.begin + 2 })) == "<-") { // Go 的 ch <- v
                    rep(
                        b, "S002", n.span,
                        "a value is sent to a channel with 'try ch.send(v)' (and taken with 'ch.recv()')"
                    );
                    return st(b, n.span, .{ .expr = error_expr(b, n.span) });
                };
            return expr_stmt(b, check(b, n, null), n.span);
        },
    }
}

pub fn new_while(b: *Body) *hir.While {
    const w = mem.create(b.al(), hir.While);
    w.* = .{};
    return w;
}

fn find_loop(b: *Body, label: []const u8, span: ast.Span, is_break: bool) ?*Loop {
    const word = if (is_break) "break" else "continue";
    var i = b.loops.items.len;
    while (i > b.loop_floor) {
        i -= 1;
        const l = &b.loops.items[i];
        if (label.len == 0 and l.dispatch != null) continue; // 不带标签的只认循环
        if (label.len != 0 and l.label != label) continue;
        return l;
    }
    // 序列错了的循环只按占位的类型试查体，没登记在 loops 里：写着的标签不是“没有”
    const written = b.x.c.w.shadowing != 0 and b.labels.items.any(|d| => d.name == label);
    if (label.len == 0) rep(b, "S013", span, $"'{word}' outside a loop")
    else if (!written) rep(b, "S013", span, $"unknown label '{label}'");
    return null;
}

fn while_loop(b: *Body, n: *ast.Node, w: *ast.While) ?*hir.Stmt {
    b.forget_assigned(n); // 下一轮回到开头时可能已经赋过
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const s = new_while(b);
    loop_attrs(b, s, w.attrs, n.span);
    const named = w.capture == null and names_in(w.cond);
    if (w.capture != null or named) {
        // while (opt) |v| body：每一轮先算一次 opt，没有值就停
        b.loops.push(b.al(), .{ .label = w.label, .w = s, .outside = b.depth });
        const body = new_block(b, w.body.span);
        var payload: ?*hir.Expr = null;
        var bound: []Scoped = &.{};
        const subject: ?*hir.Expr = if (w.capture) |cap| (if (w.cond.data == .binary
            and w.cond.data.binary.op == .kw_is) is_binding(b, w.cond, cap, body, &payload)
            else capture_subject(b, check(b, w.cond, null), w.cond, cap, body, &payload))
            else named_condition(b, w.cond, body, &bound);
        if (subject != null) {
            const no = mk(b, b.tt().bool_t, n.span, .{ .unary = .{ .op = .not, .operand = subject } });
            body.stmts.push(
                b.al(),
                st(b, n.span, .{ .if_ = .{
                    .cond = no,
                    .then = st(b, n.span, .{ .break_ = .{ .target = s } }),
                    .otherwise = null
                } })
            );
        } else { // 条件报过错：不知道停不停得下来，当会停（不然后面的都成了“走不到”）
            body.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = s } }));
        }
        const inner = new_block(b, w.body.span);
        open_capture(b);
        if (w.capture) |cap| bind_capture(b, cap, payload, inner);
        b.names.append_slice(b.al(), bound);
        if (w.cont) |c| s.cont = stmt(b, c);
        if (w.body.data == .block) {
            push_stmts(b, inner, w.body.data.block.stmts);
        } else if (stmt(b, w.body)) |x| {
            inner.stmts.push(b.al(), x);
        }
        close_capture(b, inner);
        body.stmts.push(b.al(), st(b, w.body.span, .{ .block = inner }));
        s.body = st(b, w.body.span, .{ .block = body });
        b.loops.pop();
        return st(b, n.span, .{ .while_ = s });
    }
    var cond = expr(b, w.cond, b.tt().bool_t);
    if (cond.data == .bool_ and cond.data.bool_) {
        s.cond = null; // while (true)：一直转
    } else {
        s.cond = cond;
    }
    b.loops.push(b.al(), .{ .label = w.label, .w = s, .outside = b.depth });
    if (w.cont) |c| {
        b.push_scope();
        s.cont = stmt(b, c);
        b.pop_scope();
    }
    // 条件每一轮都重新判：体里到给它赋值之前都算判过（赋值处 forget_assigned 让它失效）；
    // 步进语句在体后面跑、体里可能已经赋过，所以它不算
    b.push_scope();
    b.assume_choice(cond, true);
    if (w.body.data == .block) s.body = branch(b, w.body) else {
        // 不带花括号的也是自己一层：这一轮的临时值（&.{ … }）到这一轮结束，下一轮盖在同一处
        const blk = new_block(b, w.body.span);
        open_capture(b);
        if (stmt(b, w.body)) |x| blk.stmts.push(b.al(), x);
        close_capture(b, blk);
        s.body = st(b, w.body.span, .{ .block = blk });
    }
    b.pop_scope();
    const only_when_false = !b.loops.items[^1].used_break;
    b.loops.pop();
    if (only_when_false) { // while (p == null) { p = next(); } 以后 p 不是空的
        const from = b.facts.items.len;
        b.left.clear();
        b.assume_choice(cond, false);
        b.keep_common(from, &.{b.known_after(from)});
    }
    return st(b, n.span, .{ .while_ = s });
}

// return; 明确选择 void。null 即使同样没有载荷，也必须写 return null。
pub fn empty_return(b: *Body, ret: *Type, at: ast.Span) ?*hir.Expr {
    if (ret.data == .error_union and ret.data.error_union.payload.data == .void_)
        return mk(b, ret, at, .{ .err_wrap_ok = null });
    if (ret.data == .union_ and ret.data.union_.choice) {
        if (ret.data.union_.variant_index("void")) |i|
            return mk(b, ret, at, .{ .union_init = .{ .variant = i as u32, .payload = null } });
    }
    return null;
}

// defer 语句 / errdefer 语句：体登记到现在的作用域，离开时倒着做。体里不能 return、yield，break / continue 只能对体里自己的循环
fn defer_stmt(b: *Body, n: *ast.Node, d: ast.Defer) ?*hir.Stmt {
    if (d.on_error and b.func != null and !can_fail(b.func.ty.!.data.function.ret))
        rep(b, "S002", n.span, $"'errdefer' only runs when the function returns an error, and this one can't");
    if (d.on_error and b.paste != null)
        rep(b, "S013", n.span, $"'errdefer' isn't possible inside a specialized function's pasted body");
    const floor = b.loop_floor;
    b.loop_floor = b.loops.items.len;
    b.defer_depth += 1;
    if (d.on_error) b.runtime_depth += 1; // 做不做运行时才知道
    if (!d.on_error) b.plain_defer_depth += 1;
    const keys_at = b.defer_keys.items.len;
    const body = branch(b, d.body);
    if (!d.on_error) {
        b.plain_defer_depth -= 1;
        // 体里恢复的地方登记到现在的作用域：离开它以前暂存的局部地址都会被换掉
        for k in b.defer_keys.items[keys_at..] { b.restores.push(b.al(), k); }
        b.defer_keys.items = b.defer_keys.items[0..keys_at];
    }
    if (d.on_error) b.runtime_depth -= 1;
    b.defer_depth -= 1;
    b.loop_floor = floor;
    b.live_defers += 1;
    if (d.on_error) b.live_errdefers += 1;
    return st(b, n.span, .{ .scope_exit = .{ .action = body, .on_error = d.on_error } });
}

fn can_fail(ret: *Type) bool {
    return ret.data == .error_union or is_err(ret);
}

// 函数以外的 return（全局常量的初值里 `f() catch { return; }`，编辑器里敲到一半常见）：报错，值照样查（LSP 的索引），不生成语句
fn return_outside(b: *Body, n: *ast.Node, value: ?*ast.Node) ?*hir.Stmt {
    rep(b, "S013", n.span, $"'return' is only allowed inside a function");
    if (value) |v| _ = expr(b, v, null);
    return null;
}

/// 试查 lambda 的语句块时碰到的 return（generic_calls.bsl 的 lambda_body_type）
pub const Returns = struct {
    first: ?*Type = null,
    null_: bool = false,
    fails: bool = false, // 有 try、return error.名字：结果是 !T
    ends: bool = false // 体的末尾走不到：每条路都返回了
};

fn note_return(b: *Body, r: *Returns, value: ?*ast.Node) void {
    const v = value ?? { r.first = r.first ?? b.tt().void_t; return; };
    if (v.data == .null_lit) { r.null_ = true; return; }
    if (v.data == .error_lit) { r.fails = true; return; }
    const t = check(b, v, r.first).ty; // 后面的字面量照第一个的类型落
    if (t.data == .error_set) { r.fails = true; return; } // catch |e| return e
    if (is_err(t) or t.is_untyped() or t.data == .noreturn) return;
    const old = r.first ?? { r.first = t; return; };
    if (peer_type(b, old, t)) |both| r.first = both;
}

fn return_stmt(b: *Body, n: *ast.Node, value: ?*ast.Node) ?*hir.Stmt {
    if (b.defer_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a 'defer' block");
    if (b.ct_block_depth > 0) rep(b, "S013", n.span, $"'return' can't leave a 'comptime {{ … }}' block");
    if (b.paste) |pf| return paste_return(b, pf, n, value); // fn 里的 return：跳出贴进来的代码
    const func = b.func ?? return return_outside(b, n, value);
    if (b.returns) |r| {
        note_return(b, r, value);
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    const ret = func.ty.!.data.function.ret;
    const v = value;
    if (v == null) {
        if (empty_return(b, ret, n.span)) |ok| return st(b, n.span, .{ .return_ = .{ .value = ok } });
        if (ret.data != .void_ and !is_err(ret))
            rep(b, "S002", n.span, $"'{func.display}' returns {tname(b, ret)}; 'return' needs a value");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (is_err(ret) and branches_literal(v)) { // 返回类型没认出来（报过了）：两支字面量落不到哪去，不跟着报
        skip_expr(b, v);
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (ret.data == .void_) { // return f();（f 也是 void，同 Zig、C++）：先算它再返回
        const e = expr(b, v, null);
        if (!is_err(e.ty) and e.ty.data != .void_ and e.ty.data != .noreturn) {
            const main = func.display == "main"; // C 的 return 0;
            rep(
                b, "S002", v.span,
                $"'{func.display}' returns void; remove the value{if (main) " (to give an exit code: 'pub fn main() u8')" else ""}"
            );
            // 猜的改法：把值去掉（值里有调用的，要不要留成单独一句由人看）
            const after = n.span.begin + 6;
            if (v.span.begin >= after and b.x.c.span_text(b.at(.{ .begin = n.span.begin, .end = after })) == "return")
                if (main and n_text(b, v.span) == "0") b.x.c.fix(
                    "remove the value",
                    b.at(.{ .begin = after, .end = v.span.end }),
                    ""
                )
                else b.x.c.guess("remove the value", b.at(.{ .begin = after, .end = v.span.end }), "");
            return st(b, n.span, .{ .return_ = .{ .value = null } });
        }
        const blk = new_block(b, n.span);
        blk.stmts.push(b.al(), st(b, v.span, .{ .expr = e }));
        blk.stmts.push(b.al(), st(b, n.span, .{ .return_ = .{ .value = null } }));
        return st(b, n.span, .{ .block = blk });
    }
    if (v.data == .null_lit and ret.data == .error_union and ret.data.error_union.payload.data == .void_) { // Go 的 return nil
        rep(b, "S002", v.span, $"'{func.display}' gives nothing back when it works: write 'return;'");
        fix(b, "write 'return;'", .{ .begin = n.span.begin, .end = v.span.end }, "return");
        return st(b, n.span, .{ .return_ = .{ .value = null } });
    }
    if (v.data == .builtin_call and v.data.builtin_call.name == "tail")
        return tail_return(b, n, v, v.data.builtin_call);
    if (ret.data == .error_union and v.data != .error_lit and picks_error(v)) {
        if (stmt(b, returns_inside(b, v))) |s| return s;
    }
    return make_return(b, n.span, expr(b, v, ret));
}

// if / switch 的哪一支直接写着 error.x
fn picks_error(n: *const ast.Node) bool {
    switch (n.data) {
        .error_lit => return true,
        .if_expr => |i| return i.otherwise != null and (picks_error(i.then) or picks_error(i.otherwise)),
        .switch_expr => |s| {
            for p in s.prongs { if (p.body) |x| if (picks_error(x)) return true; }
            return false;
        },
        else => return false,
    }
}

// return switch (code) { 1 => error.a, else => error.b }：换成每一支自己 return——错误是在那一支里新出的，来路从那一行记起，
// 附着的话（bs_error_about）跟着换。合成一个值再返回就看不出是新的还是转交的（2026-12-28：驱动里这样写的，说明停在上一次的）
fn returns_inside(b: *Body, v: *const ast.Node) *ast.Node {
    const al = b.al();
    const back = |x: *ast.Node| => {
        const r = mem.create(al, ast.Node);
        r.* = .{ .span = x.span, .data = .{ .return_expr = x } };
        return r;
    };
    const n = mem.create(al, ast.Node);
    n.* = v.*;
    switch (v.data) {
        .if_expr => |i| {
            n.data.if_expr.then = back(i.then);
            n.data.if_expr.otherwise = back(i.otherwise.!);
        },
        .switch_expr => |s| {
            const prongs = mem.dupe(al, ast.Prong, s.prongs);
            for *p in prongs { if (p.body) |x| if (x.data != .block and x.data != .return_expr) p.body = back(x); }
            n.data.switch_expr.prongs = prongs;
        },
        else => {},
    }
    return n;
}

// return #tail f(x)：一定是尾调用（LLVM 的 musttail）：被调的收一样的参数、返回一样的类型；
// 放在内存里传的、经 Fn 调的、C 函数不行
fn tail_return(b: *Body, n: *ast.Node, bn: *ast.Node, bc: ast.BuiltinCall) *hir.Stmt {
    const span = n.span;
    if (bc.args.len != 1 or bc.args[0].data != .call) {
        rep(b, "S010", bn.span, $"'#tail' takes a call: 'return #tail f(x);'");
        return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
    }
    const func = b.func.!;
    if (b.live_defers > 0) return tail_fail(b, bn, span, "can't bypass a 'defer'; use an ordinary return");
    for loop in b.loops.items {
        if (loop.owns_iterator) return tail_fail(b, bn, span, "can't bypass iterator cleanup; use an ordinary return");
    }
    const me_t = func.ty.!;
    const me = me_t.data.function;
    const e = check(b, bc.args[0], me.ret);
    if (is_err(e.ty)) return st(b, span, .{ .return_ = .{ .value = e } });
    const is_call = e.data == .call;
    const is_cv = e.data == .call_value;
    if (is_cv and e.data.call_value.closure)
        return tail_fail(
            b, bn, span,
            "can't go through an 'Fn' value: calling it passes its context first, so it never matches this function's parameters (use a '*fn', e.g. a dispatch table of '*fn')"
        );
    if ((!is_call and !is_cv) or (is_call and e.data.call.callee.is_extern))
        return tail_fail(
            b, bn, span, "calls a basalt function directly or through a '*fn' (not a C function or an interface method)"
        );
    // powerpc64le（ELFv2）：只有共用一个 TOC 的直接调用（同一个模块里的函数）变得成跳转——经 *fn 的、别的模块里的，调完要恢复调用方的 TOC（r2），
    // LLVM 做不了 musttail 会在生成时整个崩掉；在这里就报（2026-12-14）
    if (!b.x.c.w.opts.target.musttail()) {
        rep(
            b, "S033", bn.span,
            $"'#tail' isn't possible on {b.x.c.w.opts.target.arch_name()}: LLVM doesn't do guaranteed tail calls there"
        );
        return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
    }
    if (b.x.c.w.opts.target.arch == .powerpc64le) {
        const why: ?[]const u8 = if (is_cv and !b.x.c.w.opts.target.indirect_musttail()) "through a '*fn'"
            else if (is_call
                and hir.emit_unit(e.data.call.callee) != hir.emit_unit(func)) "to a function in another module"
            else null;
        if (why != null) {
            rep(
                b, "S033", bn.span,
                $"'#tail' {why} isn't possible on powerpc64le: the caller has to restore its TOC (r2) after such a call, so it can't become a jump"
            );
            return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
        }
    }
    const it_t = if (is_call) e.data.call.callee.ty.! else e.data.call_value.lowered;
    const it = it_t.data.function;
    var same = it.ret == me.ret and it.params.len == me.params.len;
    if (same) {
        for p, i in me.params, [0..) { same = same and it.params[i] == p; }
    }
    if (!same)
        return tail_fail(
            b, bn, span,
            fmt.alloc_print(
                b.al(),
                $"needs the callee to take and return the same types as '{func.display}' ({tname(b, me_t)}), found {tname(b, it_t)}"
            )
        );
    for p in me.params {
        if (in_memory(p))
            return tail_fail(
                b, bn, span,
                fmt.alloc_print(
                    b.al(), $"can't pass {tname(b, p)}: it goes by address into the caller's frame; pass a pointer"
                )
            );
    }
    if (in_memory(me.ret))
        return tail_fail(
            b, bn, span,
            fmt.alloc_print(b.al(), $"can't return {tname(b, me.ret)}: it goes through the caller's memory")
        );
    if (is_cv) { // 经 *fn：C 的约定，只认两边传法一样的标量
        for p in me.params {
            if (!c_plain(p))
                return tail_fail(
                    b, bn, span,
                    fmt.alloc_print(
                        b.al(),
                        $"through a '*fn' can only pass scalars that C passes the same way (32- or 64-bit integers, floats, pointers, enums over those), found {tname(b, p)}"
                    )
                );
        }
        if (!c_plain(me.ret))
            return tail_fail(
                b, bn, span,
                fmt.alloc_print(
                    b.al(),
                    $"through a '*fn' can only return a scalar that C returns the same way, found {tname(b, me.ret)}"
                )
            );
    }
    if (b.paste != null) return tail_fail(b, bn, span, "doesn't apply inside a specialized function's pasted body");
    if (is_cv) e.data.call_value.tail = true else e.data.call.tail = true;
    return st(b, span, .{ .return_ = .{ .value = e } });
}

fn tail_fail(b: *Body, bn: *ast.Node, span: ast.Span, why: []const u8) *hir.Stmt {
    rep(b, "S011", bn.span, $"'#tail' {why}");
    return st(b, span, .{ .return_ = .{ .value = error_expr(b, bn.span) } });
}

// 放在内存里传的：结构体（packed struct 是整数）、数组、联合、里面不是标量的 ?T / !T
fn in_memory(t: *Type) bool {
    return switch (t.data) {
        .struct_ => |s| s.backing == null,
        .array, .union_ => true,
        .optional => |e| e.data != .pointer and (e.data == .struct_ or e.data == .array or e.data == .union_),
        .error_union => |u| u.payload.data == .struct_ or u.payload.data == .array or u.payload.data == .union_,
        else => false,
    };
}

// C 和 basalt 传法一样的标量
fn c_plain(t0: *Type) bool {
    var t = t0;
    if (t.data == .void_ or t.is_float() or t.data == .pointer) return true;
    if (t.data == .optional) return t.data.optional.data == .pointer;
    if (t.data == .enum_) t = t.data.enum_.tag.!;
    return t.is_int() and (t.data.int.bits == 32 or t.data.int.bits == 64);
}

// 交出去的错误是现造的（常量、函数算出来的：return os_error(code)）开启新路径，是存着的（catch |err| 的 err、变量）接着记。
// 错误处理分支中的重新映射沿用被处理错误的来源（make_return 看 catch_depth）。
fn trace_origin(v: *hir.Expr) ?bool {
    if (v.data == .err_wrap_err) {
        var code = v.data.err_wrap_err;
        while (code.data == .cast) code = code.data.cast.value;
        return switch (code.data) {
            .local, .global, .field, .index, .deref, .payload, .err_value, .err_code => false,
            else => true,
        };
    }
    return null;
}

// v 是 !noreturn 的调用换成这里的 !T（coerce）：给那个调用
fn only_failure(v: *hir.Expr) ?*hir.Expr {
    if (v.data != .err_wrap_err or v.data.err_wrap_err.data != .err_code) return null;
    const from = v.data.err_wrap_err.data.err_code;
    const u = from.ty.data;
    return if (u == .error_union and u.error_union.payload.data == .noreturn) from else null;
}

pub fn make_return(b: *Body, span: ast.Span, v: *hir.Expr) *hir.Stmt {
    check_escape(b, v, span, null);
    if (only_failure(v)) |call| { // return self.fail(…)：先调（它自己记它的），再接上这一行
        const blk = new_block(b, span);
        if (gives_error(call)) blk.stmts.push(b.al(), st(b, span, .{ .err_trace = b.catch_depth == 0 }));
        const saved = hidden_local(b, "__returned", call.ty, span);
        blk.stmts.push(b.al(), var_stmt(b, span, saved, call));
        blk.stmts.push(b.al(), st(b, span, .{ .err_trace = false }));
        const code = mk(b, b.tt().any_error(), span, .{ .err_code = local_ref(b, saved, span) });
        const back = mk(b, v.ty, span, .{ .err_wrap_err = code });
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = back, .errors = .yes } }));
        return st(b, span, .{ .block = blk });
    }
    if (trace_origin(v)) |begin| {
        const blk = new_block(b, span);
        blk.stmts.push(b.al(), st(b, span, .{ .err_trace = begin and b.catch_depth == 0 }));
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = v, .errors = .yes } }));
        return st(b, span, .{ .block = blk });
    }
    // 直接转交调用或已保存的结果时，先求值，再检查实际标签。成功和 null 都不记录。
    const forwards = v.data != .err_wrap_ok and v.data != .undef and v.ty.data == .error_union;
    if (forwards) {
        const blk = new_block(b, span);
        const saved = hidden_local(b, "__returned", v.ty, span);
        blk.stmts.push(b.al(), var_stmt(b, span, saved, v));
        const ref = local_ref(b, saved, span);
        const failed = failure_test(b, ref);
        const append = st(b, span, .{ .err_trace = false });
        blk.stmts.push(b.al(), st(b, span, .{ .if_ = .{ .cond = failed, .then = append, .otherwise = null } }));
        const errors: hir.ErrExit = if (b.live_defers > 0) .{ .when = failure_test(b, ref) } else .no;
        blk.stmts.push(b.al(), st(b, span, .{ .return_ = .{ .value = ref, .errors } }));
        return st(b, span, .{ .block = blk });
    }
    return st(b, span, .{ .return_ = .{ .value = v } });
}

// 函数体最后一句是 switch 或者带 else 的 if、每一支都只是一个值（不是块、赋值、跳走）：它在哪；不是的给 null
fn tail_choice(func: *hir.Function) ?ast.Span {
    const body = func.decl.body ?? return null;
    const sig = func.ty ?? return null;
    if (sig.data.function.ret.data in .{ .void_, .noreturn }) return null;
    if (body.data != .block or body.data.block.stmts.len == 0) return null;
    const last = body.data.block.stmts[^1];
    const plain: Fn(?*ast.Node) bool = |x| => x != null
        and x.data not in .{ .block, .assign, .return_expr, .switch_expr, .if_expr };
    switch (last.data) {
        .switch_expr => |s| { for pr in s.prongs { if (!plain(pr.body)) return null; } },
        .if_expr => |i| { if (!plain(i.then) or !plain(i.otherwise)) return null; },
        else => return null
    }
    return last.span;
}

// 这个没用到的值是最后那句 switch 的一支：到末尾时一起说（要写 return），不一支支报
fn in_tail_choice(b: *Body, span: ast.Span) bool {
    const func = b.func ?? return false;
    const last = tail_choice(func) ?? return false;
    return last.begin <= span.begin and span.end <= last.end;
}

// 函数体最后一句是个没用到的值、类型和返回类型对得上（别的语言里最后一个值就是返回值）：说要写 return，带改法
fn tail_value(b: *Body, e: *hir.Expr, span: ast.Span) bool {
    const func = b.func ?? return false;
    const body = func.decl.body ?? return false;
    const sig = func.ty ?? return false;
    const ret = sig.data.function.ret;
    if (ret.data == .void_ or ret.data == .noreturn or is_err(ret)) return false;
    const inner = switch (ret.data) {
        .error_union => |u| u.payload,
        .optional => |o| o,
        else => ret,
    };
    if (e.ty != ret and e.ty != inner and !e.ty.is_untyped()) return false;
    if (body.data != .block or body.data.block.stmts.len == 0) return false;
    if (body.data.block.stmts[^1].span.begin != span.begin) return false;
    rep(
        b, "S014", span,
        $"'{func.decl.name}' returns {tname(b, ret)}: the result is given with 'return' (a value on the last line isn't returned on its own)"
    );
    fix(b, "write 'return'", .{ .begin = span.begin, .end = span.begin }, "return ");
    b.tail_said = true;
    return true;
}

// 有自己解锁的那种写法时带上：lock_raw()
fn by_hand(b: *Body, callee: *const hir.Function) []const u8 {
    const raw = fmt.alloc_print(b.al(), $"{callee.decl.name}_raw");
    if (method_of(b.x.c.w, callee.owner ?? return "", raw) == null) return "";
    return fmt.alloc_print(b.al(), $" (unlocking it yourself goes with '{raw}()')");
}

// m.lock(); … m.unlock();（别的语言的写法）：不要守卫、自己解锁的是 lock_raw
fn by_hand_fix(b: *Body, callee: *const hir.Function, span: ast.Span) void {
    const name = callee.decl.name;
    const raw = fmt.alloc_print(b.al(), $"{name}_raw");
    const owner = callee.owner ?? return;
    if (method_of(b.x.c.w, owner, raw) == null) return;
    const at = b.at(span);
    const i = b.x.c.span_text(at).last_index_of(fmt.alloc_print(b.al(), $".{name}(")) ?? return;
    const from = at.begin + i as u32 + 1;
    b.x.c.fix(
        fmt.alloc_print(b.al(), $"change to '{raw}' (unlock it by hand)"),
        .{ .unit = at.unit, .begin = from, .end = from + name.len as u32 }, raw
    );
}

// try f(…)、f(…) catch return …：先把 f 的结果存进隐藏的变量再取值；f 标了 @discardable 的，取出来的值也可以不接
fn tried_discardable(e: *const hir.Expr) bool {
    if (e.data != .stmt_expr) return false;
    const body = e.data.stmt_expr.body.stmts.items;
    if (body.len == 0 or body[0].data != .var_ or !body[0].data.var_.local.hidden) return false;
    const made = body[0].data.var_.init ?? return false;
    return made.data == .call and made.data.call.callee.discardable;
}

// “, 'var x = m.lock(); defer x.deinit();'”：短的把整句写出来
fn kept_as(b: *Body, span: ast.Span) []const u8 {
    const text = b.x.c.span_text(b.at(span));
    if (text.len == 0 or text.len > 60 or text.contains("\n")) return "";
    return fmt.alloc_print(b.al(), $", 'var x = {text}; defer x.deinit();'");
}

// 可能出的错没人管。这个函数自己也会出错的先说 try：是交出去还是当场处理，写的人才知道，改法是猜的
fn ignored_error(b: *Body, span: ast.Span, what: []const u8) void {
    const up = b.plain_defer_depth == 0 and (if (b.func) |f| can_fail(f.ty.!.data.function.ret) else false);
    const first = if (up) "hand it on with 'try' in front, or " else "";
    rep(b, "S002", span, $"{what}: {first}handle it with 'catch' or 'if ... else |err|'");
    if (up) b.x.c.guess("write 'try' in front", b.at(.{ .begin = span.begin, .end = span.begin }), "try ");
}

fn expr_stmt(b: *Body, e: *hir.Expr, span: ast.Span) *hir.Stmt {
    switch (e.ty.data) {
        .error_union => ignored_error(b, span, "the error of this call is ignored"),
        .void_, .noreturn, .error_ => {},
        else => {
            if (tail_value(b, e, span) or in_tail_choice(b, span)) {
            } else if (e.data == .call) {
                const callee = e.data.call.callee;
                if (resource_type(e.ty)) {
                    warn(
                        b, "S113", span,
                        $"'{callee.display}' returns a {tname(b, e.ty)}, which has a 'deinit'; ignoring it leaks it: bind it with 'var' and call 'deinit' when done{kept_as(b, span)}{by_hand(b, callee)}"
                    );
                    by_hand_fix(b, callee, span);
                } else if (!callee.discardable) {
                    warn(
                        b, "S101", span,
                        $"the return value of '{callee.display}' ({tname(b, e.ty)}) is not used; write '_ = …' to discard it"
                    );
                    fix(b, "discard the value with '_ = '", .{ .begin = span.begin, .end = span.begin }, "_ = ");
                }
            } else if (!tried_discardable(e)) {
                rep(b, "S002", span, $"the value ({tname(b, e.ty)}) is not used; write '_ = …' to discard it");
                fix(b, "discard the value with '_ = '", .{ .begin = span.begin, .end = span.begin }, "_ = ");
            }
        },
    }
    return st(b, span, .{ .expr = e });
}

pub fn resource_type(t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.methods.contains("deinit");
}

// var jobs = [Job{ … }, Job{ … }]：别的语言的数组，语法错已经报了、照元组读进来的。每项类型一样的当数组接着查，
// 后面的 jobs[0]、for j in jobs 不跟着报一串
fn bracket_list(b: *Body, span: ast.Span, t: *Type) ?*Type {
    if (t.data != .struct_ or t.data.struct_.shape != .tuple or t.data.struct_.fields.items.len == 0) return null;
    if (!b.x.c.span_text(b.at(span)).starts_with("[")) return null;
    const one = t.data.struct_.fields.items[0].ty;
    for f in t.data.struct_.fields.items { if (f.ty != one) return null; }
    return b.tt().array(one, t.data.struct_.fields.items.len);
}

fn local_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.pattern != null) return destructure_var(b, n, v);
    if (v.is_comptime and !at_compile_time(b)) return comptime_local(b, n, v); // 类型函数、comptime { … } 里就是普通的变量（都在编译期跑）
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    // const walk: Fn(*Node) void = |n| => { … walk(kid) … };：写了类型的先有名字，里面能自己调自己（捕获是取地址，调的时候早就赋好了）
    const itself = v.value != null and v.value.data == .lambda;
    const early: ?*hir.Local = if (itself and t != null and t.data == .closure) declare_var(b, v, t) else null;
    if (itself and early == null) b.naming = v.name;
    defer b.naming = "";
    var init: ?*hir.Expr = null;
    var later: ?*const hir.LaterWarning = null;
    if (v.value) |written| {
        const value = if (!v.is_const and t == null) growing_query(b, written) ?? written else written;
        if (value.data == .undefined_lit) {
            if (t == null) rep(b, "S006", value.span, $"'undefined' needs a type: write 'var x: T = undefined;'");
        } else if (v.is_const and t == null and is_type_decl_node(value)) {
            // const Local = struct { … };：函数里声明的类型，同局部的类型别名（不生成变量，当类型、当值用都是它）
            const f = b.func;
            // 增量重查的：名字和上一版的分开（实例按名字认，不然 List(Arch) 会拿到上一版的 Arch 的）
            const again = if (b.x.c.w.edits == 0) "" else fmt.alloc_print(b.al(), $"'{b.x.c.w.edits}");
            const symbol = if (f != null) fmt.alloc_print(b.al(), $"{f.symbol}.{v.name}{again}") else v.name;
            const lt = local_type(with_consts(b, value), value, v.name, symbol, v.name_span, b.x.owner, null, v.attrs);
            const l = declare_local(b, v.name, v.name_span, b.tt().meta_t, false);
            b.ct_values.put(b.al(), l, type_value(b, lt, value.span));
            return st(b, n.span, .{ .block = new_block(b, n.span) });
        } else {
            if (t == null and branches_literal(value) and !n_text(b, value.span).contains("'")) {
                // const k = if (on) 1.0 else 0.45;：说到底是这个名字要写类型
                const ty: []const u8 = if (n_text(b, value.span).contains(".")) "f64" else "i32";
                const word: []const u8 = if (v.is_const) "const" else "var";
                rep(
                    b, "S006", value.span,
                    $"both branches are literals, so '{v.name}' needs a type: '{word} {v.name}: {ty} = …'"
                );
                const at = b.at(.{ .begin = v.name_span.end, .end = v.name_span.end });
                const new = fmt.alloc_print(b.al(), $": {ty}");
                b.x.c.guess(fmt.alloc_print(b.al(), $"write '{v.name}{new}'"), at, new);
                declare_local(b, v.name, v.name_span, b.tt().error_t, false).used = true;
                return null;
            }
            const outer = b.binding;
            b.binding = true;
            const e = if (is_tuple_alias(b.x.c, v)) type_value(b, resolve_type(b.ctx(), value), value.span)
                else expr(b, value, t);
            b.binding = outer;
            later = b.later;
            b.later = null;
            init = e;
            if (v.is_const) note_local_view(b, v.name_span, value);
            if (t == null) {
                var it = e.ty;
                if (it.is_untyped() and v.is_const) { // const n = 4;：不生成变量，用到的地方直接是这个常量
                    if (e.data == .int or e.data == .rat) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, e);
                        return st(b, n.span, .{ .block = new_block(b, n.span) });
                    }
                }
                // const W = #Int(.unsigned, 2 * #bits(T));：局部的类型别名，同上不生成变量，当类型、当值用都是这个类型（自己定的，十进制的实现要）
                if (it.data == .meta and v.is_const and !in_type_fn(b)) {
                    const k = ct_known(e);
                    if (k.data == .type_value) {
                        const l = declare_local(b, v.name, v.name_span, it, false);
                        b.ct_values.put(b.al(), l, k);
                        return st(b, n.span, .{ .block = new_block(b, n.span) });
                    }
                }
                if (it.is_untyped()) {
                    const real = it.data == .untyped_float; // w - 30：w 是没写类型的小数常量，写 i32 就错了
                    if (v.is_const) {
                        rep(
                            b, "S006", value.span,
                            $"this constant isn't known when compiling, so it needs a type: 'const {v.name}: {if (real) "f64" else "i32"} = …'"
                        );
                    } else {
                        // 小数写 f64（别的语言里也是它）；整数看后面拿它当不当下标：当的写 usize，不然写 i32 是猜的
                        const index = value.data == .int_lit and used_as_index(b, v.name, v.name_span.end);
                        const kind = if (real) "f64" else if (index) "usize" else "i32";
                        const what = if (value.data == .int_lit or value.data == .float_lit) "literal" else "constant";
                        rep(
                            b, "S006", value.span,
                            $"this {what} has no type to land on; write it: 'var {v.name}: {kind} = …'{if (index) " (it's used as an index)" else ""}"
                        );
                        if ((value.data == .int_lit or real) and v.name_span.end > v.name_span.begin) {
                            const ty = fmt.alloc_print(b.al(), $": {kind}");
                            const title = fmt.alloc_print(b.al(), $"write '{v.name}{ty}'");
                            const at = b.at(.{ .begin = v.name_span.end, .end = v.name_span.end });
                            if (real or index or only_counts(b, v.name, v.name_span.end))
                                b.x.c.fix(title, at, ty)
                            else b.x.c.guess(title, at, ty);
                        }
                    }
                    it = b.tt().error_t;
                }
                if (bracket_list(b, value.span, it)) |array| {
                    it = array;
                    init = mk(b, array, value.span, .undef);
                }
                t = it;
            }
        }
    } else if (v.name.len != 0) { // 名字都没读出来的（const defer = …）：语法错已经报了
        rep(b, "S019", v.name_span, $"a local needs an initial value (write '= undefined' to leave it uninitialized)");
        if (v.ty) |x|
            b.x.c.guess("write '= undefined'", b.at(.{ .begin = x.span.end, .end = x.span.end }), " = undefined");
    }
    var ty = t ?? b.tt().error_t;
    // 泛型的实例里 const r = f(); 碰上不给东西的 f：留着（同 Zig），后面的 if (R == void)、return r 照样对
    if (ty.data == .noreturn or (ty.data == .void_ and b.x.env == null)) {
        const gives = if (v.value) |x| (if (x.data is .call c and ty.data == .void_) n_text(b, c.callee.span) else "")
            else "";
        const how = if (gives.len == 0 or gives.len > 40) ""
            else fmt.alloc_print(b.al(), $": '{gives}' gives nothing back, call it on a line of its own");
        rep(b, "S002", v.name_span, $"a variable can't have type {tname(b, ty)}{how}");
        ty = b.tt().error_t;
    }
    // 类型函数、comptime { … }、签名里只有编译期类型的函数（只在编译期调）整块在编译期跑：只在编译期有的值也能放进变量
    const at_ct = at_compile_time(b);
    if (ty.data == .enum_literal and !at_ct) { // 没写类型的 .名字：原来是 S006（要有可落的类型）
        rep(b, "S006", v.name_span, $"'{v.name}' needs a type for its enum literal: 'const {v.name}: E = .name;'");
        ty = b.tt().error_t;
    } else if (types.comptime_only(ty) and !at_ct) { // 类型、#fields 的项：编译期跑的代码以外不能存进变量
        rep(
            b, "S019", v.name_span,
            $"'{v.name}' would hold {tname(b, ty)}, which only exists at compile time: use it where it's written (e.g. 'for f in #fields(T)')"
        );
        ty = b.tt().error_t;
    }
    const l = early ?? declare_var(b, v, ty);
    l.later = later;
    if (!v.is_const and ty.data in .{ .struct_, .array }) if (init) |e| {
        if (is_place(e)) l.copy_of = e;
    };
    // LSP 的行内提示：推出来的类型。初值上一眼看得出类型的不提（Size{ … }、x as T、List(i32).init(a)、文本和 bool 的字面量）
    if (v.ty == null and !(v.value != null and shows_type(b, v.value, ty)))
        code_index.index_hint(b.x.c, b.at(v.name_span), ty);
    for a in v.attrs {
        if (a.name == "align") l.align = attr_align(b.x, a) else other_attr(b.x.c, a, "a local variable");
    }
    if (resource_type(ty)) {
        if (copied_from(init)) |from| { // 复制了别处的资源：还归原来的地方管，这里放了就放了两次
            warn(
                b, "S112", v.name_span,
                $"'{v.name}' is a copy of a {tname(b, ty)} that still belongs to {from}: don't release it here (it would be released twice); look at it through a pointer ('&…'), clone it to own a copy, or take it out of there with 'mem.replace(&{n_text(b, v.value.!.span)}, .{{}})'"
            );
        } else if (!from_param(init)) { // const x = r ?? return;（r 是形参）：换个名字看，归谁由形参说了算
            b.owned.push(b.al(), l); // S106 要看它释放了没有
            if (init) |e| regions.note_init(b, l, e);
        }
    } else if (v.is_const and init != null and ty.data == .interface_) l.arena = regions.from_arena(b, init);
    if (v.is_const and init != null) { // const plan = comptime …、const b = 1 << k（k 是 反射循环 的下标）：编译期也能读
        const k = ct_value(b, init); // 常量和由它们不调函数算出来的折成常量；算不了的原样（运行时才知道）
        if (is_constant(k)) b.const_inits.put(b.al(), l, k);
        if (v.value) |value| l.comptime_init = value.data == .comptime_expr and is_constant(k);
    }
    if (init) |e| { // const p = &x; return p;（S031）
        l.points_to = escaping_local(e);
        l.element_of = element_holder(e);
    }
    return st(b, n.span, .{ .var_ = .{ .local = l, .init } });
}

// 泛型里 if (is_words(T)) { … }：is_words 是运行时才调的，这一支对每个 T 都要查。条件其实现在就能算、算出来走不到这一支，而里面
// 报了错的：说写成 comptime 就不查它了。taken：条件是什么的时候这一支走不到
fn note_unpruned(b: *Body, cond: *hir.Expr, never: bool, mark: World.Mark) void {
    const w = b.x.c.w;
    if (b.x.env == null or w.errors == mark.errors) return;
    const k = ct_eval(b, cond, cond.span, true) ?? return;
    if (k.data != .bool_ or k.data.bool_ != never) return;
    const text = b.x.c.span_text(cond.span);
    w.note_since(
        mark.diags, cond.span,
        fmt.alloc_print(
            b.al(),
            $"'{text}' is asked at run time, so what's under it is checked for every type: 'if (comptime {text})' leaves out what isn't for this one"
        )
    );
}

pub fn compound_op(k: Tok) ?hir.BinOp {
    return switch (k) {
        .plus_eq => .add,
        .minus_eq => .sub,
        .star_eq => .mul,
        .slash_eq => .div,
        .percent_eq => .rem,
        .plus_percent_eq => .add_wrap,
        .minus_percent_eq => .sub_wrap,
        .star_percent_eq => .mul_wrap,
        .plus_pipe_eq => .add_sat,
        .minus_pipe_eq => .sub_sat,
        .star_pipe_eq => .mul_sat,
        .shl_pipe_eq => .shl_sat,
        .amp_eq => .band,
        .pipe_eq => .bor,
        .caret_eq => .bxor,
        .shl_eq => .shl,
        .shr_eq => .shr,
        else => null,
    };
}

// 一眼看得出不是 null 的值：赋给判过空的变量以后它还是非空
fn surely_present(n: *const ast.Node) bool {
    if (n.data == .int_lit or n.data == .float_lit or n.data == .string_lit or n.data == .istring) return true;
    if (n.data != .binary) return false;
    const op = n.data.binary.op;
    return op != .question2 and op != .kw_catch;
}

fn assigned_names(a: mem.Allocator, n: *ast.Node, out: *RawList([]const u8)) void {
    ast.visit(a, n, |x| => {
        if (x.data is .assign s) {
            if (s.op == .eq and !surely_present(s.rhs) and (s.lhs.data == .ident or s.lhs.data == .anon_init))
                idents_in(a, s.lhs, out);
        }
    });
}

// 赋值写到的一处：p.next.val = … 是 p 和 next、val；b.* = … 只有 b
const Place = struct {
    root: []const u8,
    names: []const []const u8 = &.{},

    // 写它会不会换掉 path 这条路径上的哪一段：它的名字依次都在 path 里（p.next 换掉 p.next、p.next.b；p.val 和 p.next.val 换不掉 p.next）
    fn reaches(self: Place, path: []const []const u8) bool {
        var at: usize = 0;
        for name in path { if (at < self.names.len and self.names[at] == name) at += 1; }
        return at == self.names.len;
    }
};

// n 里各个赋值（= 和复合的都算）写到哪
fn assigned_places(@arena a: mem.Allocator, n: *ast.Node, out: *RawList(Place)) void {
    ast.visit(a, n, |x| => { if (x.data is .assign s) place_of(a, s.lhs, out); });
}

fn place_of(@arena a: mem.Allocator, lhs: *ast.Node, out: *RawList(Place)) void {
    var names: RawList([]const u8) = .{};
    var at = lhs;
    while (true) {
        switch (at.data) {
            .ident => |root| {
                names.items.reverse();
                out.push(a, .{ .root, .names = names.items });
                return;
            },
            .field => |f| {
                names.push(a, f.name);
                at = f.base;
            },
            .deref, .unwrap_error => |p| at = p,
            .index, .slice, .call => return, // xs[i].f = …、get(p).f = …：判过的路径里没有下标和调用，写不到（别名的取的时候会查）
            .anon_init => |items| { // .{ a.x, b } = …
                for it in items { place_of(a, it.value, out); }
                return;
            },
            else => { // 别的写法分不清写到哪：出现的名字底下的都算
                var roots: RawList([]const u8) = .{};
                idents_in(a, at, &roots);
                for root in roots.items { out.push(a, .{ .root }); }
                return;
            },
        }
    }
}

fn idents_in(a: mem.Allocator, n: *ast.Node, out: *RawList([]const u8)) void {
    ast.visit(a, n, |x| => { if (x.data is .ident name) out.push(a, name); });
}

fn assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    if (a.lhs.data == .anon_init and a.op == .eq) return destructure_assign(b, n, a);
    if (ct_var_of(b, a.lhs)) |cv| return comptime_assign(b, n, a, cv);
    if (a.lhs.data == .ident and a.lhs.data.ident == "_" and a.op == .eq) {
        b.dropping = a.rhs;
        var e = check(b, a.rhs, null);
        b.dropping = null;
        if (e.ty.data == .error_union) {
            ignored_error(b, a.rhs.span, fmt.alloc_print(b.al(), $"cannot discard {tname(b, e.ty)} with '_ ='"));
        }
        if (resource_type(e.ty) and copied_from(e) == null) {
            warn(
                b, "S113", a.rhs.span,
                $"this {tname(b, e.ty)} has a 'deinit', and '_ =' drops it without releasing it (a leak): bind it with 'var' and call 'deinit' when done"
            );
        }
        if (e.ty.is_untyped()) e = mk(b, b.tt().void_t, a.rhs.span, .undef); // 丢掉一个字面量：什么都不用算
        return st(b, n.span, .{ .expr = e });
    }
    // 整个赋值要的是变量本身（判过空也不缩小）；复合赋值改的是载荷
    const quiet = b.quiet_stale;
    if (a.op == .eq) b.quiet_stale = true; // 往悬空的变量里存新的值不算读它（复合赋值是先读的：照常报）
    const lhs = check_target(b, a.lhs, a.op == .eq);
    if (a.op == .eq) warn_set_to_itself(b, a);
    b.quiet_stale = quiet;
    // 写的地方是经悬空的指针、切片到的（p.* = 1、ids[0] = 1）：同读它
    if (!quiet) {
        if (reached_through(lhs)) |t| {
            const hit = t.field == -1 or t.l.stale_field == -1 or (t.field >= 0 and t.field == t.l.stale_field);
            if (t.l.stale != null and hit) report_stale(b, t.l, a.lhs.span);
        }
    }
    if (b.bit_fields.get(lhs)) |bf| return bit_assign(b, n, a, bf); // f.level = 3、m.alt = true
    if (!is_err(lhs.ty)) {
        if (!is_place(lhs)) {
            // const k = 5; k = 6;：没落地的常量读出来就是那个数，不是变量——照“给 const 赋值”说
            var said = false;
            if (a.lhs.data == .ident) {
                if (b.find_local(a.lhs.data.ident)) |l| {
                    // const total = 0; … total += x：照 x 的类型声明成变量
                    const by = if (l.ty.is_untyped()) check(b, a.rhs, null).ty else null;
                    const known = if (by) |t| (if (t.is_int() or t.is_float()) t else null) else null;
                    said = declared_const(b, l, a.lhs.span, known);
                    if (said and by != null) return null;
                }
            }
            // m.get_or_put(a, k, 0) += 1：调用给的是指着那个值的指针，要改的是它指着的
            const to = if (lhs.ty.data is .pointer p and !p.many and !p.is_const) lhs.data == .call
                or lhs.data == .stmt_expr
                else false;
            if (!said and to) {
                const text = b.x.c.span_text(b.at(a.lhs.span));
                rep(
                    b, "S009", a.lhs.span,
                    $"this gives a pointer to the value: write '{text}.*' to change what it points at"
                );
                b.x.c.fix("write '.*'", b.at(.{ .begin = a.lhs.span.end, .end = a.lhs.span.end }), ".*");
                _ = check(b, a.rhs, lhs.ty.data.pointer.elem);
                return null;
            }
            // xs[1..4] = true：一段一起改是 fill（一个值）、mem.copy（另一段）
            if (!said and a.lhs.data == .slice and lhs.ty.data == .slice) {
                const text = b.x.c.span_text(b.at(a.lhs.span));
                const value = b.x.c.span_text(b.at(a.rhs.span));
                const list = a.rhs.data is .anon_init xs and (xs.len != 1 or lhs.ty.data.slice.elem.data != .struct_);
                const one = check(
                    b, a.rhs, if (list) b.tt().array(lhs.ty.data.slice.elem, a.rhs.data.anon_init.len as u64) else null
                );
                if (is_err(one.ty)) return null;
                if (list or one.ty.data == .slice or one.ty.data == .array) {
                    const from = if (list) fmt.alloc_print(b.al(), $"&{value}") else value;
                    const new = fmt.alloc_print(b.al(), $"mem.copy({text}, {from})");
                    rep(b, "S009", a.lhs.span, $"part of an array is copied over: '{new}'");
                    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), b.at(a.lhs.span.to(a.rhs.span)), new);
                    return null;
                }
                rep(b, "S009", a.lhs.span, $"to set a whole part at once write '{text}.fill({value})'");
                b.x.c.fix(
                    fmt.alloc_print(b.al(), $"write '{text}.fill({value})'"), b.at(a.lhs.span.to(a.rhs.span)),
                    fmt.alloc_print(b.al(), $"{text}.fill({value})")
                );
                return null;
            }
            if (!said) rep(b, "S009", a.lhs.span, $"{not_a_place(lhs)}");
        } else if (!is_mutable(lhs)) {
            // for *p in xs { p = …; }：p 指着那一项，写的是 p.*
            if (lhs.data == .local and lhs.ty.data == .pointer and loop_item(b.x.c, lhs.data.local.span)) {
                const text = b.x.c.span_text(b.at(a.lhs.span));
                rep(b, "S009", a.lhs.span, $"'{text}' points at the loop's item: write '{text}.* = …' to change it");
                b.x.c.fix("write '.*'", b.at(.{ .begin = a.lhs.span.end, .end = a.lhs.span.end }), ".*");
                _ = check(b, a.rhs, lhs.ty.data.pointer.elem);
                return null;
            }
            constant_target(b, lhs, a.lhs.span);
        }
    }
    // 左边报过错：右边要靠它定类型的（.{ … }、.名字、各支是字面量的 switch）别再报一条“没有类型”
    if (is_err(lhs.ty) and a.rhs.data in .{ .switch_expr, .if_expr, .anon_init, .enum_lit, .lambda }) {
        shadow_expr(b, a.rhs);
        return null;
    }
    if (b.masks.items.len > 0 and !is_err(lhs.ty)) return masked_assign(b, n, a, lhs);
    if (a.op == .eq) {
        const rhs = expr(b, a.rhs, lhs.ty);
        b.forget_assigned(n);
        check_escape(b, rhs, a.rhs.span, lhs); // 存进全局、经指针参数能到的地方（别的地方 escape_key 是空的，不管）
        if (lhs.data == .local) { // 最后一次赋值指着谁
            lhs.data.local.points_to = escaping_local(rhs);
            lhs.data.local.points_field = -1;
        } else if (place_local(lhs)) |l| {
            // 存进局部变量自己的一格（b.items = &xs、arr[0] = &x）：之后把这个变量整个带出函数，里面的地址就悬空了。
            // 同一个字段后来换成别的（堆上的一份）就不算了；更里面的格子分不清哪一格，记上就不清
            const which: i32 = if (lhs.data == .field
                and lhs.data.field.base.data == .local) lhs.data.field.index as i32
                else -2;
            if (escaping_local(rhs)) |p| {
                // 指着的在更里层的块里：出了那个块再读就报了（stale 那条），这里不重复记
                if (p != l and p.depth <= l.depth) {
                    l.points_to = p;
                    l.points_field = which;
                }
            } else if (l.points_to != null and which >= 0 and which == l.points_field) {
                l.points_to = null;
            }
        }
        note_borrow(b, lhs, rhs, a.rhs.span);
        if (rhs.data == .opt_wrap) b.assume_stored(lhs);
        return st(b, n.span, .{ .assign = .{ .lhs, .rhs } });
    }
    if (lhs.ty.named() != null) {
        const tok = tok_text(a.op);
        const in_place = fmt.alloc_print(b.al(), $"operator{tok}");
        const bin_name = fmt.alloc_print(b.al(), $"operator{tok[0 .. ^1]}");
        if (op_type(lhs.ty, &.{ in_place, bin_name })) |t| return op_assign(b, n, a, lhs, t); // a += b：operator+= 或者 a = a + b
    }
    if (lhs.ty.data == .vector) { // v += w、v *= 2.0：同 v = v + w（标量广播）；矩阵乘矩阵要写 m = m * n
        const vop = compound_op(a.op).!; // 解析器只给这几种复合赋值
        const bin = vector_binary(b, vop, lhs, check(b, a.rhs, lhs.ty), n.span, n.span);
        if (bin.data != .binary) {
            if (!is_err(bin.ty))
                rep(b, "S002", n.span, $"'*=' on a matrix only scales it; write 'm = m * n' for a matrix product");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op = vop, .lhs, .rhs = bin.data.binary.rhs } });
    }
    const op = compound_op(a.op).!;
    if (op == .add and lhs.ty.data == .slice and !types.is_string(lhs.ty)) { // xs += x、xs += [x]：别的语言里往列表里加
        shadow_expr(b, a.rhs);
        rep(
            b, "S002", n.span,
            $"a slice has a fixed length, so '+=' can't add to it: a list that grows is 'List(T)' ('var xs = List(T).init(a);', then 'xs.push(x)' or 'xs.append_slice(more)'; import std.core.collections.{{List}})"
        );
        return null;
    }
    if (lhs.ty.is_decimal() or lhs.ty.is_fixed()) return number_assign(b, n, a, lhs, op);
    if (flags_enum(lhs.ty)) { // x |= .ctrl：位标志只有 | & ^
        if (op != .bor and op != .band and op != .bxor) {
            rep(b, "S002", n.span, $"'{tok_text(a.op)}' doesn't apply to flags (use |= &= ^=)");
            return null;
        }
        return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs = expr(b, a.rhs, lhs.ty) } });
    }
    var rhs: *hir.Expr = undefined;
    if (lhs.ty.data == .pointer and lhs.ty.data.pointer.many and (op == .add or op == .sub)) {
        rhs = pointer_offset(b, a.rhs);
    } else if (op == .shl or op == .shr or op == .shl_sat) {
        rhs = shift_amount(b, check(b, a.rhs, null), lhs.ty, op == .shl_sat);
    } else {
        rhs = expr(b, a.rhs, lhs.ty);
        if (!arith_ok(b, op, lhs.ty, n.span)) return null;
        note_add(b, lhs, rhs);
    }
    return st(b, n.span, .{ .compound_assign = .{ .op, .lhs, .rhs } });
}

// 能不能赋值、取地址：局部变量、全局变量、字段、元素、解引用、联合的载荷、可选的值（可以为空的指针的不是）
// 不能赋值的是什么：常见的几种说出为什么、该怎么写
fn not_a_place(e: *hir.Expr) []const u8 {
    switch (e.data) {
        .len => |base| return if (base.ty.data == .array) "an array's 'len' is fixed, it can't be assigned"
            else "a slice's 'len' can't be assigned: take a shorter slice, e.g. 's = s[0..n]'",
        .cast => |c| {
            if (c.kind == .slice_ptr) return "a slice's 'ptr' can't be assigned: make a new slice";
        },
        else => {},
    }
    var root = e; // x.f.g、x[i].f：最里面的那个值
    while (true) {
        root = switch (root.data) {
            .field => |f| f.base,
            .index => |ix| ix.base,
            .opt_value => |o| o.opt, // xs.last().!.n += 1
            .err_value => |v| v,
            else => break,
        };
    }
    if (e.data == .call and e.data.call.callee.decl.name == "operator[]")
        return "can't assign to this: its 'operator[]' gives a value; one that gives a pointer ('fn operator[](self: *Self, …) *T') can be assigned through (keep the one with 'self: *const Self' for reading)";
    if (root != e and root.data == .call) {
        if (root.data.call.callee.decl.name == "last")
            return "can't assign into the value 'last()' returned (it's a copy, the change would be lost): the element itself is 'xs.items[^1]' ('xs[^1]' of a slice)";
        return "can't assign into the value a call returned (it's a temporary, the change would be lost): store it in a 'var' first";
    }
    return "can't assign to this: only variables, fields and elements can be assigned";
}

pub fn is_place(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global, .deref => true,
        .field => |f| is_place(f.base) or f.base.ty.data == .pointer,
        .payload => |p| is_place(p.base),
        // 可以为空的指针（?*T）里面的值和它自己在同一个位置上；可以为空的函数指针不算（没人要它的地址）
        .opt_value => |o| o.opt.ty.data.optional.data != .function and is_place(o.opt),
        .err_value => |eu| is_place(eu),
        .index => |ix| !types.elems_inline(ix.base.ty) or is_place(ix.base),
        .stmt_expr => |x| if (x.value) |v| through_pointer(v) else false, // f()[^1]：基底先存进隐藏变量，元素照样有地址
        else => false,
    };
}

// 经指针、切片够到的（不是临时值自己的一部分）
fn through_pointer(e: *hir.Expr) bool {
    return switch (e.data) {
        .deref => true,
        .index => |ix| !types.elems_inline(ix.base.ty) or through_pointer(ix.base),
        .field => |f| f.base.ty.data == .pointer or through_pointer(f.base),
        else => false,
    };
}

// 写不了的地方：是这个函数里一个 const 的局部变量（或者它的字段、元素）时说出名字，带上“声明处的 const 换成 var”的改法；
// 参数说出是参数；别的（经只读的指针、切片，捕获）照旧
// at 处的名字是不是 for 的项（for x, i in …）：往前只隔着别的项的名字、逗号、*，就是这一行开头的 for
pub fn loop_item(c: *const Checker, at: Span) bool {
    if (at.unit >= c.w.prog.units.items.len) return false;
    const text = c.w.prog.units.items[at.unit].text;
    var i = #min(at.begin as usize, text.len);
    while (i > 0) {
        const ch = text[i - 1];
        const word = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
        if (!(word or ch == ' ' or ch == ',' or ch == '*')) break;
        i -= 1;
    }
    const before = text[i..at.begin].trim();
    return before == "for" or before.starts_with("for ");
}

/// l 是捕获、解构拿出来的一份拷贝，改它改不到原来那份：报（so 是前半句）、带上“名字前面加 *”的猜的改法。不是的是 false
pub fn copied_out(b: *Body, l: *const hir.Local, at: ast.Span, so: []const u8) bool {
    const c = b.x.c;
    if (l.is_mut or l.is_param or l.hidden or l.span.unit >= c.w.prog.units.items.len) return false;
    const text = c.w.prog.units.items[l.span.unit].text;
    const line = text[(if (text[0..l.span.begin].last_index_of("\n")) |k| k + 1 else 0)..l.span.begin].trim_end();
    const captured = line.ends_with("|") or (line.ends_with(",") and line.count("|") % 2 == 1);
    const taken = line.ends_with("=") and line.last_index_of(".{") != null; // for .{ .value = s } in m：拆出来的
    if (!captured and !taken) return false;
    const how = if (captured)
        fmt.alloc_print(
            b.al(),
            $"the capture took out: capture a pointer, '|*{l.name}|' (from a map: 'm.get_ptr(k)' instead of 'm.get(k)')"
        )
        else fmt.alloc_print(
            b.al(), $"the pattern took out: take a pointer, '{line[line.last_index_of(".").!..]} *{l.name}'"
        );
    rep(b, "S009", at, $"{so} '{l.name}' is a copy {how}");
    c.guess(
        fmt.alloc_print(b.al(), $"write '*{l.name}'"),
        .{ .unit = l.span.unit, .begin = l.span.begin, .end = l.span.begin }, "*"
    );
    return true;
}

// 这个位置最外面是哪个变量：todo.items[0].done 的 todo（经过指针、切片的不算：改的不是它自己）
pub fn root_of(lhs: *hir.Expr) *hir.Expr {
    var root = lhs;
    while (true) {
        root = switch (root.data) {
            .field => |f| if (f.base.ty.data == .pointer) break else f.base,
            .payload => |p| p.base,
            .opt_value => |o| o.opt,
            .err_value => |eu| eu,
            .index => |ix| if (ix.base.ty.data == .array) ix.base else break,
            else => break,
        };
    }
    return root;
}

// 刚报的那条带上改法（猜的：也可能是要改调用方的）：参数改叫 n_in，体的开头 var n = n_in;
fn copy_param(b: *Body, l: *const hir.Local) void {
    const func = b.func ?? return;
    const body = func.decl.body ?? return;
    if (l.span.begin >= body.span.begin or l.span.unit != b.x.c.unit) return; // lambda 的
    const at = b.at(body.span);
    const text = b.x.c.w.prog.units.items[at.unit].text;
    if (text[at.begin] != '{') return;
    const line = if (text[0..at.begin].last_index_of("\n")) |i| i + 1 else 0;
    var indent: usize = 0;
    while (text[line + indent] == ' ') indent += 1;
    const pad = "                                "[0..#min(indent + 4, 32)];
    b.x.c.guess_all(fmt.alloc_print(b.al(), $"copy it: 'var {l.name} = {l.name}_in;'"), &.{
        .{ .span = l.span, .text = fmt.alloc_print(b.al(), $"{l.name}_in") },
        .{
            .span = .{ .unit = at.unit, .begin = at.begin + 1, .end = at.begin + 1 },
            .text = fmt.alloc_print(b.al(), $"\n{pad}var {l.name} = {l.name}_in;")
        }
    });
}

fn constant_target(b: *Body, lhs: *hir.Expr, span: ast.Span) void {
    const root = root_of(lhs);
    if (root.data == .local and !root.data.local.is_mut and !root.data.local.hidden) {
        const l = root.data.local;
        const c = b.x.c;
        if (l.is_param) {
            rep(
                b, "S009", span,
                $"'{l.name}' is a parameter and can't be changed: copy it into a 'var', or take a '*T' to change the caller's value"
            );
            return copy_param(b, l);
        }
        if (loop_item(c, l.span)) // for x in xs { x = 1; }：x 是那一项的拷贝
            return rep(
                b, "S009", span,
                $"'{l.name}' is the loop's item (a copy) and can't be changed: to change the elements loop over pointers, 'for *{l.name} in …', and write '{l.name}.* = …'"
            );
        if (copied_out(b, l, span, "this can't be changed:")) return;
        if (declared_const(b, l, span, null)) return;
    }
    if (root.data == .global and !root.data.global.is_mut) { // 模块里的 const：同上，名字说出来
        const g = root.data.global;
        const at = Span{ .unit = g.unit, .begin = g.span.begin, .end = g.span.end };
        if (const_keyword(b.x.c, at, g.name)) |keyword| {
            rep(b, "S009", span, $"'{g.name}' is declared 'const': declare it with 'var' to change it");
            return b.x.c.guess(fmt.alloc_print(b.al(), $"declare '{g.name}' with 'var'"), keyword, "var");
        }
    }
    rep(b, "S009", span, $"can't assign through a constant (declare it with 'var', or use a *T pointer)");
}

// 初值的写法里是不是已经看得出 t 这个类型：类型的字面量、as、字面量的文本 / 字符 / bool，
// 类型名上调的函数正好返回这个类型（T.init(…)、T.zero()；前面带 try 的也算）
fn shows_type(b: *Body, value: *ast.Node, t: *Type) bool {
    switch (value.data) {
        .typed_init, .as_expr, .string_lit, .istring, .char_lit, .bool_lit => return true,
        .try_expr => |inner| return shows_type(b, inner, t),
        .call => |c| {
            if (c.callee.data != .field) return false;
            return b.x.c.span_text(b.at(c.callee.data.field.base.span)) == tname(b, t);
        },
        else => return false,
    }
}

// 名字前面写的 const 在哪：声明就是 “const 名字” 这个样子的才有（解构、捕获出来的没有）
pub fn const_keyword(c: *Checker, name_at: Span, name: []const u8) ?Span {
    if (name_at.begin < 6 or c.span_text(name_at) != name) return null;
    const keyword = Span{ .unit = name_at.unit, .begin = name_at.begin - 6, .end = name_at.begin - 1 };
    return if (c.span_text(keyword) == "const") keyword else null;
}

/// l 是 const 声明的：带上换成 var 的改法
pub fn var_fix(b: *Body, l: *const hir.Local) void {
    if (l.is_mut or l.is_param or l.hidden) return;
    const keyword = const_keyword(b.x.c, l.span, l.name) ?? return;
    b.x.c.fix(fmt.alloc_print(b.al(), $"declare '{l.name}' with 'var'"), keyword, "var");
}

// 给 const 的局部变量赋值：报出来、带上把 const 换成 var 的改法。不是这种声明的返回 false（别的说法由调用的地方报）。
// by：赋的是什么类型的数，没定类型的常量照它声明；不知道是 null
fn declared_const(b: *Body, l: *hir.Local, span: ast.Span, by: ?*Type) bool {
    if (l.is_mut or l.is_param or l.hidden) return false;
    const keyword = const_keyword(b.x.c, l.span, l.name) ?? return false;
    rep(b, "S009", span, $"'{l.name}' is declared 'const': declare it with 'var' to change it");
    const title = fmt.alloc_print(b.al(), $"declare '{l.name}' with 'var'");
    if (!l.ty.is_untyped()) {
        b.x.c.fix(title, keyword, "var");
    } else if (b.ct_values.get(l)) |v| {
        // const k = 5;：变量得有类型——同 S006 的猜法，整数写 i32、小数写 f64
        const ty = if (by) |t| fmt.alloc_print(b.al(), $": {tname(b, t)}")
            else if (v.data == .rat) ": f64"
            else ": i32";
        const after = Span{ .unit = l.span.unit, .begin = l.span.end, .end = l.span.end };
        const edits = [2]Edit{ .{ .span = keyword, .text = "var" }, .{ .span = after, .text = ty } };
        if (by != null) b.x.c.w.fix(title, &edits) else b.x.c.guess_all(title, &edits);
    }
    return true;
}

pub fn is_mutable(e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| l.is_mut,
        .global => |g| g.is_mut,
        .deref => |p| !p.ty.data.pointer.is_const,
        .field => |f| if (f.base.ty.data == .pointer) !f.base.ty.data.pointer.is_const else is_mutable(f.base),
        .payload => |p| is_mutable(p.base),
        .opt_value => |o| is_mutable(o.opt),
        .err_value => |eu| is_mutable(eu),
        .index => |ix| switch (ix.base.ty.data) {
            .slice => |s| !s.is_const,
            .pointer => |p| !p.is_const,
            .gpu_buffer => |g| g.writable, // gpu.Buffer(T) 只读、gpu.RwBuffer(T) 能写
            else => is_mutable(ix.base),
        },
        .stmt_expr => |x| if (x.value) |v| is_mutable(v) else false,
        else => false,
    };
}

// 走得到下一句吗（S104）：break / continue 也算走不下去
pub fn diverges(s: *const hir.Stmt) bool {
    return diverges_in(s, false);
}

// 只在这个实例 / 平台上走不下去的也算：编译期就知道条件的 if、switch（查的时候换成了 if (true) { 走到的那支 }）走到的那支走不下去
fn diverges_here(s: *const hir.Stmt) bool {
    return diverges_in(s, true);
}

fn diverges_in(s: *const hir.Stmt, here: bool) bool {
    switch (s.data) {
        .break_, .continue_ => return true,
        .block => |blk| {
            for x in blk.stmts.items {
                if (diverges_in(x, here)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.otherwise == null)
                return here and i.cond.data == .bool_ and i.cond.data.bool_ and diverges_in(i.then, here);
            return diverges_in(i.then, here) and diverges_in(i.otherwise, here);
        },
        .switch_ => |w| {
            for c in w.cases {
                if (!diverges_in(c.body.!, here)) return false;
            }
            return w.otherwise == null or diverges_in(w.otherwise, here);
        },
        // const t = 编译期是空的 ?? continue：查的时候只剩右边（optionals 的 coalesce）
        .var_ => |v| return here and v.init != null and gone_in(v.init),
        .expr => |e| return terminates(s) or (here and gone_in(e)),
        else => return terminates(s),
    }
}

fn gone_in(e: *const hir.Expr) bool {
    if (e.data is .stmt_expr x) { for s in x.body.stmts.items { if (diverges_in(s, true)) return true; } }
    return false;
}

// 函数一定走不到末尾：return、unreachable、调 noreturn、两边都走不到末尾的 if、一直转又不 break 的 while
pub fn terminates(s: *const hir.Stmt) bool {
    switch (s.data) {
        .return_, .unreachable_ => return true,
        .block => |blk| {
            for x in blk.stmts.items {
                if (terminates(x)) return true;
            }
            return false;
        },
        .if_ => |i| {
            if (i.cond.data == .bool_ and i.cond.data.bool_) return terminates(i.then);
            return i.otherwise != null and terminates(i.then) and terminates(i.otherwise);
        },
        .while_ => |w| {
            if (w.once) return terminates(w.body.!) and !has_break(w.body.!, w);
            return w.cond == null and !has_break(w.body.!, w);
        },
        .expr => |e| return e.ty.data == .noreturn,
        .var_ => |v| { // const x = 编译期是空的 ?? return
            if (v.init == null or v.init.data != .stmt_expr) return false;
            for x in v.init.data.stmt_expr.body.stmts.items { if (terminates(x)) return true; }
            return false;
        },
        .switch_ => |w| { // 没有 else 时穷尽过（检查过）：每个分支都走不到末尾就走不到
            for c in w.cases {
                if (!terminates(c.body.!)) return false;
            }
            return w.otherwise == null or terminates(w.otherwise);
        },
        else => return false,
    }
}

// s 里有没有跳出 target 的 break：也可能在表达式里（s += (next() ?? break)、if ((f() catch break) > 2)），那时在某一支的语句块里
fn has_break(s: *const hir.Stmt, target: *const hir.While) bool {
    if (s.data is .break_ br) return br.target == target;
    var found = false;
    hir.each_part(s, |e| => {
        found = found or has_break_in(e, target);
    }, |x| => {
        found = found or has_break(x, target);
    });
    return found;
}

fn has_break_in(e: *hir.Expr, target: *const hir.While) bool {
    if (e.data is .stmt_expr x) {
        for s in x.body.stmts.items {
            if (has_break(s, target)) return true;
        }
    }
    var found = false;
    hir.each_child(e, |c| => {
        found = found or has_break_in(c, target);
    });
    return found;
}

// ---------------------------------------------------------------- 资源（safety.md 第 3 节）：有 deinit 的局部变量要放，或者整个交出去

// 值是不是从别处复制来的（还归那里管）：字段、元素、*p、联合的载荷、全局变量；别的局部变量（var b = a;）多半是交给 b，不算
fn copied_from(e0: ?*hir.Expr) ?[]const u8 {
    var e = e0;
    while (e) |x| {
        switch (x.data) {
            .cast => |c| e = c.value,
            .opt_value => |o| e = o.opt,
            .field => return "the struct it's a field of",
            .index => return "the array or slice it's an element of",
            .deref => return "the place the pointer points to",
            .payload => return "the union it came out of",
            .global => return "the global variable",
            else => return null,
        }
    }
    return null;
}

// 值是形参（或者从可空的形参里取出来的）
fn from_param(e0: ?*hir.Expr) bool {
    var e = e0 ?? return false;
    var pre: ?*hir.Block = null; // r ?? return 展开成的那几句：r 先存进一个隐藏变量
    while (true) {
        switch (e.data) {
            .cast => |c| e = c.value,
            .opt_value => |o| e = o.opt,
            .if_expr => |x| e = x.then, // 有值就是左边的，没有值就走了（或者换成别的）
            .stmt_expr => |x| {
                pre = x.body;
                e = x.value ?? return false;
            },
            .local => |l| {
                if (l.is_param) return true;
                e = kept_in(pre ?? return false, l) ?? return false;
                pre = null;
            },
            else => return false,
        }
    }
}

// blk 里声明的 l 的初值
fn kept_in(blk: *hir.Block, l: *hir.Local) ?*hir.Expr {
    for s in blk.stmts.items { if (s.data is .var_ v and v.local == l) return v.init; }
    return null;
}

const ReleaseHint = struct { local: *hir.Local, decl: *ast.VarDecl, call: *ast.Node };

// x.deinit(…)（不带回调）：给出那个调用
fn deinit_call(n: *ast.Node, name: []const u8) ?*ast.Node {
    if (n.data != .call) return null;
    const c = n.data.call;
    if (c.callee.data != .field) return null;
    const f = c.callee.data.field;
    if (f.name != "deinit" or f.base.data != .ident or f.base.data.ident != name) return null;
    return n;
}

// stmts 里有没有 `defer name.deinit(…)`（或 defer 块里直接调它）；errdefer 只管出错的出口，不算
fn deferred_release(stmts: []*ast.Node, name: []const u8) bool {
    for s in stmts {
        if (s.data != .defer_stmt or s.data.defer_stmt.on_error) continue;
        const body = s.data.defer_stmt.body;
        if (deinit_call(body, name) != null) return true;
        if (body.data == .block) {
            for x in body.data.block.stmts {
                if (deinit_call(x, name) != null) return true;
            }
        }
    }
    return false;
}

// n 里有没有放 name 之前就提前离开的 return（会跳过后面手动的 deinit）：块里先放了的、后面的出口不算；不进 lambda 的体
fn skips_release(b: *Body, n: *ast.Node, name: []const u8) bool {
    switch (n.data) {
        .lambda => return false,
        .return_expr => |v| return v == null or !hands_over(b, v, name), // return .{ .data = out.to_owned_slice(a) }：交出去了
        .try_expr => return true,
        .block => |blk| {
            for s in blk.stmts {
                if (deinit_call(s, name) != null) return false;
                if (s.data in .{ .var_decl, .assign } and hands_over(b, s, name)) return false; // const data = out.to_owned_slice(a);
                if (skips_release(b, s, name)) return true;
            }
            return false;
        },
        else => {},
    }
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(b.al());
    ast.children(b.al(), n, &kids);
    for k in kids.items {
        if (skips_release(b, k, name)) return true;
    }
    return false;
}

// n 里写着 name.to_owned_slice(…)：里面的东西交出去了，它自己没什么要放的
fn hands_over(b: *Body, n: *ast.Node, name: []const u8) bool {
    if (n.data is .call c) if (c.callee.data is .field f) {
        if (f.base.data == .ident and f.base.data.ident == name and f.name.starts_with("to_owned")) return true;
    };
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(b.al());
    ast.children(b.al(), n, &kids);
    for k in kids.items { if (hands_over(b, k, name)) return true; }
    return false;
}

// 同一作用域中的显式释放，检查前面的出口和紧随其后的错误转交。
fn note_release_hints(b: *Body, stmts: []*ast.Node) void {
    for s, i in stmts, [0..) {
        if (s.data != .var_decl) continue;
        const v = s.data.var_decl;
        if (v.pattern != null or v.is_comptime or v.name.len == 0 or v.name == "_") continue;
        const l = b.find_local(v.name) ?? continue;
        if (!resource_type(l.ty)) continue;
        // 已经 defer 了它的 deinit：哪条出口都会放；中途手动放了再重新 init 的是换一份新的，不算跳过
        if (deferred_release(stmts[i + 1 ..], v.name)) continue;
        for sj, j in stmts[i + 1 ..], [i + 1 ..) {
            const call = deinit_call(sj, v.name) ?? continue;
            if (j + 1 < stmts.len and stmts[j + 1].data == .return_expr) {
                if (stmts[j + 1].data.return_expr) |value| {
                    if (value.data == .ident and value.data.ident == v.name) {
                        rep(
                            b, "S022", value.span,
                            $"'{v.name}' has already been released; return the live resource or release it without returning it"
                        );
                        b.x.c.note(b.at(call.span), "released here");
                    }
                }
            }
            for x in stmts[i + 1 .. j] {
                if (!skips_release(b, x, v.name)) continue;
                b.hints.push(b.al(), .{ .local = l, .decl = v, .call });
                break;
            }
            break;
        }
    }
}

fn warn_release_hints(b: *Body) void {
    for h in b.hints.items {
        if (h.local.copied) continue;
        const call = n_text(b, h.call.span);
        warn(
            b, "S110", h.decl.name_span,
            $"a 'return' between '{h.decl.name}' and its '{call}' skips the release (a leak): release it with 'defer' right after the declaration"
        );
    }
}

// ---------------------------------------------------------------- comptime var、comptime { … }

// 类型函数以外的 comptime var / comptime const：只在编译期有，值记在 ct_values（读到的地方直接是常量），不生成；
// 改它的地方在检查时就算（comptime_assign）。类型、#fields 的项这些只在编译期有的值也能放
fn comptime_local(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    var t: ?*Type = if (v.ty) |tn| resolve_type(b.ctx(), tn) else null;
    var init: ?*hir.Expr = null;
    if (v.value) |value| {
        if (value.data == .undefined_lit) {
            if (t) |tv| {
                init = mk(b, tv, value.span, .undef);
            } else {
                rep(b, "S006", value.span, $"'undefined' needs a type: write 'comptime var x: T = undefined;'");
            }
        } else {
            const e = expr(b, value, t);
            init = e;
            if (t == null) {
                t = e.ty;
                if (e.ty.is_untyped()) {
                    rep(
                        b, "S006", value.span,
                        $"this literal has no type to land on; write it: 'comptime var {v.name}: usize = …'"
                    );
                    t = b.tt().error_t;
                }
            }
        }
    } else {
        rep(b, "S019", v.name_span, $"a comptime var needs an initial value (write '= undefined' to fill it in later)");
    }
    const ty = t ?? b.tt().error_t;
    const l = declare_var(b, v, ty);
    var c: ?*hir.Expr = null;
    if (init != null and !is_err(ty) and !is_err(init.ty))
        c = if (is_constant(init)) init else ct_eval(b, init, b.at(v.value.!.span), false);
    b.ct_values.put(b.al(), l, c ?? error_expr(b, n.span)); // 算不了：读到的地方不再连带报错
    if (l.is_mut) b.ct_vars.put(b.al(), l, b.runtime_depth);
    return st(b, n.span, .{ .block = new_block(b, n.span) });
}

// 改的是 comptime var（x = …、x += …、x.f = …、x[i] = …）：outer 是 lambda 外面的（在 lambda 里改是错）
const CtVar = struct { local: *hir.Local, outer: bool };

fn ct_var_of(b: *Body, lhs: *ast.Node) ?CtVar {
    var x = lhs;
    while (true) {
        switch (x.data) {
            .field => |f| x = f.base,
            .index => |ix| x = ix.base,
            .ident => |name| {
                if (b.find_local(name)) |l|
                    return if (b.ct_vars.contains(l) and b.ct_values.contains(l)) CtVar{ .local = l, .outer = false }
                        else null;
                var p = b.parent;
                while (p) |o| {
                    if (o.find_local(name)) |l|
                        return if (o.ct_vars.contains(l)) CtVar{ .local = l, .outer = true } else null;
                    p = o.parent;
                }
                return null;
            },
            else => return null,
        }
    }
}

// 改 comptime var：照常查这句（x 当普通的局部变量），和 x 现在的值一起交给解释器跑，结果记回去。
// 运行时的循环 / 分支 / lambda 里改是错：跑几次、走不走运行时才知道（反射循环、编译期就知道的 if 不算）
fn comptime_assign(b: *Body, n: *ast.Node, a: ast.Assign, cv: CtVar) ?*hir.Stmt {
    const l = cv.local;
    const empty = st(b, n.span, .{ .block = new_block(b, n.span) });
    if (cv.outer or b.runtime_depth > b.ct_vars.get(l).!) {
        rep(
            b, "S028", n.span,
            $"'{l.name}' is a comptime var: it changes only where the code runs at compile time, not inside a runtime loop, branch or lambda (use a compile-time sequence, an 'if' known at compile time, or a 'comptime {{ … }}' block)"
        );
        return empty;
    }
    const w = b.x.c.w;
    const old = b.ct_values.remove(l).!;
    const depth = b.ct_vars.remove(l).!;
    const errs = w.errors;
    b.ct_block_depth += 1; // 右边也是编译期跑的：s = s ++ f.name、s = $"{s}, {f.name}"
    const s = assign(b, n, a);
    b.ct_block_depth -= 1;
    b.ct_vars.put(b.al(), l, depth);
    var now: ?*hir.Expr = null;
    if (w.errors == errs and !is_err(old.ty)) {
        const pre = new_block(b, n.span);
        pre.stmts.push(b.al(), var_stmt(b, n.span, l, old));
        if (s != null) pre.stmts.push(b.al(), s);
        now = ct_eval(b, stmt_expr(b, l.ty, n.span, pre, local_ref(b, l, n.span)), b.at(n.span), false);
    }
    b.ct_values.put(b.al(), l, now ?? old);
    return empty;
}

const CtVal = struct { local: *hir.Local, value: *hir.Expr };

// comptime { … }（函数里）：块里的代码全在编译期跑（循环、分支在这里也是编译期跑），不生成代码。看得见的 comptime var
// 在块里是普通的变量：求值时先按现在的值声明，跑完把新值记回去；读运行时的局部变量是错（S028）；return / 外面的 break 不能跳出
fn comptime_block(b: *Body, blk_n: *ast.Node, at: ast.Span) *hir.Stmt {
    const w = b.x.c.w;
    const tt = b.tt();
    var vars = List(CtVal).init(b.al());
    defer vars.deinit();
    var it = b.ct_vars.iter();
    while (it.next()) |e| {
        const v = b.ct_values.get(e.key) ?? continue;
        if (b.find_local(e.key.name) == e.key) vars.push(.{ .local = e.key, .value = v });
    }
    for x in vars.items { b.ct_values.remove(x.local); }
    const floor = b.loop_floor; // 块里的 break / continue 只找块里的循环
    b.loop_floor = b.loops.items.len;
    b.ct_block_depth += 1;
    const errs = w.errors;
    const body = block(b, blk_n, blk_n.data.block.stmts);
    b.ct_block_depth -= 1;
    b.loop_floor = floor;
    var ok = w.errors == errs;
    for x in vars.items { ok = ok and !is_err(x.value.ty); }
    var r: ?*hir.Expr = null;
    if (ok) {
        const pre = new_block(b, at);
        var ts = List(*Type).init(b.al());
        var outs = List(*hir.Expr).init(b.al());
        for x in vars.items {
            pre.stmts.push(b.al(), var_stmt(b, at, x.local, x.value));
            ts.push(x.local.ty);
            outs.push(local_ref(b, x.local, at));
        }
        pre.stmts.push(b.al(), st(b, at, .{ .block = body }));
        const e = if (vars.items.len == 0) stmt_expr(b, tt.void_t, at, pre, mk(b, tt.void_t, at, .undef))
            else stmt_expr(
                b,
                tt.tuple(ts.items),
                at,
                pre,
                mk(b, tt.tuple(ts.items), at, .{ .struct_init = outs.to_owned_slice() })
            );
        r = ct_eval(b, e, b.at(at), false);
        ts.deinit();
    }
    for x, i in vars.items, [0..) {
        var v = x.value;
        if (r != null and r.data == .struct_init and i < r.data.struct_init.len) v = r.data.struct_init[i];
        b.ct_values.put(b.al(), x.local, v);
    }
    return st(b, at, .{ .block = new_block(b, at) });
}

// 顶层的 comptime { … }：一个编译期跑一次的函数（不生成；断言布局、查编译期算的表对不对用），模块的函数体都查完以后跑
// 实例套实例（泛型函数里又造了别的实例、调了泛型类型实例的方法）：造它的函数也是实例时一层层往外附注，直到用的人自己的代码；最多 8 层
pub fn note_made_chain(w: *World, first_diag: usize, func: *hir.Function) void {
    var f = func.made_in;
    var depth: u32 = 0;
    while (f) |g| : (depth += 1) {
        if (depth >= 8) break;
        // 泛型类型实例的方法：第一次调它的地方（它的 site 是类型实例造出来的地方）；泛型函数的实例：造它的地方
        const at = w.first_call.get(g) ?? (if (g.site.end > g.site.begin) g.site else break);
        w.note_since(first_diag, at, fmt.alloc_print(w.a, $"in '{g.display}', used here"));
        f = g.made_in;
    }
}

// comptime { … } 块：查一遍、在编译期跑一次。x 是它所在的地方（顶层的是模块；类型里的带着类型和泛型实例的绑定），
// site 是类型实例造出来的地方（块里报的错附注指过去：泛型的实参写错了，用的人要看那里）
pub fn run_comptime_block(x: Ctx, n: *ast.Node, symbol: []const u8, site: ?Span) void {
    const blk_n = n.data.comptime_expr;
    if (blk_n.data != .block) return;
    const c = x.c;
    const a = c.al();
    const tt = c.w.types;
    const decl = mem.create(a, ast.FnDecl);
    decl.* = .{ .name = "comptime block", .name_span = n.span, .body = blk_n };
    const func = mem.create(a, hir.Function);
    func.* = .{
        .decl,
        .display = "comptime block",
        .symbol,
        .unit = c.unit,
        .ty = tt.function(&.{}, tt.void_t),
        .comptime_only = true
    };
    c.w.functions.push(c.w.a, func);
    const errors = c.w.errors;
    const first_diag = c.w.diags.items.len;
    defer { if (site != null) {
        if (c.w.diags.items.len > first_diag)
            c.w.note_since(
                first_diag, site, fmt.alloc_print(a, $"in the instance '{types.type_name(a, x.owner.!)}' made here")
            );
    } }
    var b = Body{ .x, .func, .ct_block_depth = 1 };
    b.push_scope();
    const body = new_block(&b, blk_n.span);
    push_stmts(&b, body, blk_n.data.block.stmts);
    func.body = body;
    finish_body(&b, func, blk_n.span, errors);
    if (c.w.errors != errors) return;
    _ = ct_eval(&b, stmt_expr(&b, tt.void_t, n.span, body, mk(&b, tt.void_t, n.span, .undef)), c.at(n.span), false);
}

// ---------------------------------------------------------------- 捕获

// if (opt) |v| / while (opt) |v| 的条件：可选算一次存进隐藏变量（|*v| 时要原来的位置）；返回“有值”，payload 是捕获拿到的东西
// x is T name：x 是 ?T 时同 |name| 捕获（T 要是它的载荷类型）；是联合时先把 x 存下、比标签，name 是那一支的载荷
pub fn is_binding(b: *Body, cond: *ast.Node, c: *ast.Capture, pre: *hir.Block, payload: *?*hir.Expr) ?*hir.Expr {
    const bin = cond.data.binary;
    const value = before_narrowing(check_optional(b, bin.lhs));
    if (value.ty.data == .optional and bin.rhs.data == .enum_lit and tagged_union(value.ty.data.optional)) {
        // ?U：v is .名字 x，没有值的不是
        const ty = value.ty.data.optional;
        var at: u32 = 0;
        const which = tagged_variant(b, ty, bin.rhs, &at) ?? return null;
        const u = ty.data.union_;
        if (u.variants.items[at].payload.data == .void_) {
            rep(b, "S002", c.span, $"'.{bin.rhs.data.enum_lit}' carries no value to bind");
            return null;
        }
        const whole = capture_from(b, value, c, pre, bin.lhs.span);
        const inner = mk(b, ty, bin.lhs.span, .{ .opt_value = .{ .opt = whole, .checked = false } });
        payload.* = held(b, u, at, inner, c);
        const tag = mk(b, u.tag.!, bin.lhs.span, .{ .tag_of = inner });
        return mk(b, b.tt().bool_t, cond.span, .{ .logical = .{
            .is_and = true,
            .lhs = has_value(b, whole, cond.span),
            .rhs = mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } })
        } });
    }
    if (value.ty.data == .optional) {
        const want = resolve_type(b.ctx(), bin.rhs);
        if (want != value.ty.data.optional and !is_err(want))
            rep(
                b, "S002", bin.rhs.span,
                $"this is {tname(b, value.ty)}: 'is' can only ask for {tname(b, value.ty.data.optional)}"
            );
        return capture_subject(b, value, bin.lhs, c, pre, payload);
    }
    if (value.ty.data == .union_
            and !value.ty.data.union_.choice
            and value.ty.data.union_.tag != null
            and bin.rhs.data == .enum_lit) {
        // union(enum)：v is .名字 x，x 是那个变体带的值
        var at: u32 = 0;
        const which = tagged_variant(b, value.ty, bin.rhs, &at) ?? return null;
        const u = value.ty.data.union_;
        if (u.variants.items[at].payload.data == .void_) {
            rep(b, "S002", c.span, $"'.{bin.rhs.data.enum_lit}' carries no value to bind");
            return null;
        }
        const whole = capture_from(b, value, c, pre, bin.lhs.span);
        payload.* = held(b, u, at, whole, c);
        const tag = mk(b, u.tag.!, bin.lhs.span, .{ .tag_of = whole });
        return mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } });
    }
    if (value.ty.data != .union_ or !value.ty.data.union_.choice) {
        if (!is_err(value.ty))
            rep(b, "S002", cond.span, $"'is' needs a union or an optional, found {tname(b, value.ty)}");
        return null;
    }
    const u = value.ty.data.union_;
    const i = choice_index(b, u, bin.rhs) ?? return null;
    const whole = capture_from(b, value, c, pre, bin.lhs.span);
    payload.* = held(b, u, i as u32, whole, c);
    const tag_t = u.tag.!;
    const tag = mk(b, tag_t, bin.lhs.span, .{ .tag_of = whole });
    const which = mk(b, tag_t, bin.rhs.span, .{ .int = i as i512 });
    return mk(b, b.tt().bool_t, cond.span, .{ .compare = .{ .op = .eq, .lhs = tag, .rhs = which } });
}

// 捕获从哪里拿：|x| 先拷一份，|*x| 就在原来的位置上（算出来的放进临时变量，指着它的指针只读）
fn capture_from(b: *Body, value: *hir.Expr, c: *const ast.Capture, pre: *hir.Block, span: ast.Span) *hir.Expr {
    if (c.by_ref) return steady(b, value, pre, "__is");
    const tmp = hidden_local(b, "__is", value.ty, span);
    pre.stmts.push(b.al(), var_stmt(b, span, tmp, value));
    return local_ref(b, tmp, span);
}

// 联合 whole 的第 at 支带着的：|x| 是值，|*x| 是它的地址
fn held(b: *Body, u: *types.UnionInfo, at: u32, whole: *hir.Expr, c: *const ast.Capture) *hir.Expr {
    const v = mk(b, u.variants.items[at].payload, c.span, .{ .payload = .{
        .base = whole,
        .variant = at,
        .checked = false
    } });
    return if (c.by_ref) addr_of(b, v, c.span) else v;
}

// x == .name
fn variant_test(cond: *const ast.Node) ?ast.Binary {
    const t = if (cond.data is .binary x) x else return null;
    return if (t.op == .eq_eq and t.rhs.data == .enum_lit) t else null;
}

// f.default，f 是 #fields(T) 的一项：给 f 的写法；不是这种是 null
fn field_default_of(b: *Body, cond: *const ast.Node) ?[]const u8 {
    const n = if (cond.data is .comptime_expr x) x else cond;
    const f = if (n.data is .field x) x else return null;
    if (f.name != "default" or f.base.data is not .ident) return null;
    const l = b.find_local(f.base.data.ident) ?? return null;
    return if (types.comptime_only(l.ty)) b.x.c.span_text(b.at(f.base.span)) else null;
}

fn capture_subject(
    b: *Body, o0: *hir.Expr, cond: *ast.Node, c: *ast.Capture, pre: *hir.Block, payload: *?*hir.Expr
) ?*hir.Expr {
    payload.* = null;
    var o = o0;
    const tt = b.tt();
    if (o.ty.data != .optional) {
        if (is_err(o.ty)) {
        } else if (variant_test(cond)) |test| { // if (s == .finished) |bytes|（Zig、Rust 的样子）
            const lhs = b.x.c.span_text(b.at(test.lhs.span));
            const name = if (c.name.len != 0) c.name else "x";
            const new = fmt.alloc_print(b.al(), $"{lhs} is .{test.rhs.data.enum_lit} {name}");
            rep(b, "S002", cond.span, $"what a variant holds is taken with 'is': 'if ({new}) …'");
        } else if (field_default_of(b, cond)) |base| { // if (f.default) |d|：没写默认值的 .default 不是 null
            rep(
                b, "S002", cond.span,
                $"'{base}.default' is the value itself, not an optional: ask first, 'if (comptime #has_default(T, {base}.name)) … {base}.default …'"
            );
        } else if (cond.data is .binary x and x.op == .kw_and) { // if (a is .x v and f(v)) |w|：and 给的是 bool
            const shown = if (c.name.len != 0) c.name else "x";
            rep(
                b, "S002", cond.span,
                $"'|{shown}|' takes the value of the whole condition, and an 'and' gives a bool: put one 'if' in the other, 'if ({n_text(b, x.lhs.span)}) if ({n_text(b, x.rhs.span)}) |{shown}| …'"
            );
        } else rep(b, "S002", cond.span, $"a capture '|x|' needs an optional here, found {tname(b, o.ty)}");
        return null;
    }
    const elem = o.ty.data.optional;
    if (c.by_ref) {
        if (elem.data == .pointer) {
            rep(b, "S002", c.span, $"the value of {tname(b, o.ty)} is already a pointer: write '|x|'");
            if (b.x.c.text_before(b.at(c.span), "*")) |star| b.x.c.fix("drop the '*'", star, "");
            return null;
        }
        o = steady(b, o, pre, "__optional");
        const v = mk(b, elem, c.span, .{ .opt_value = .{ .opt = o, .checked = false } });
        payload.* = addr_of(b, v, c.span);
        return mk(b, tt.bool_t, cond.span, .{ .opt_has = o });
    }
    const tmp = hidden_local(b, "__opt", o.ty, cond.span);
    pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o));
    payload.* = mk(b, elem, c.span, .{ .opt_value = .{ .opt = local_ref(b, tmp, cond.span), .checked = false } });
    return mk(b, tt.bool_t, cond.span, .{ .opt_has = local_ref(b, tmp, cond.span) });
}

// 正在查的是泛型的一个实例（或者它里面的 lambda）：类型是用的人给的，写它的人不知道会不会是 void
fn in_instance(b: *const Body) bool {
    var p: ?*const Body = b;
    while (p) |x| {
        if (x.func) |f| {
            if (f.site.end > f.site.begin) return true;
            var t = f.owner;
            while (t) |of| { // 泛型类型的方法，套在里面的类型也算
                const nd = of.named() ?? break;
                if (nd.env != null) return true;
                t = nd.outer;
            }
        }
        p = x.parent;
    }
    return false;
}

// if (x) |v| A else |e| B 的条件：x 是可选（|v| 是值），或者错误联合（|v| 是值、else |e| 是错误）；返回“走 then”的条件
pub fn cond_capture(
    b: *Body, cond: *ast.Node, c: ?*ast.Capture, else_c: ?*ast.Capture, pre: *hir.Block, payload: *?*hir.Expr,
    err: *?*hir.Expr
) ?*hir.Expr {
    payload.* = null;
    err.* = null;
    const tt = b.tt();
    if (c != null and cond.data == .binary and cond.data.binary.op == .kw_is)
        return is_binding(b, cond, c, pre, payload);
    const o = check_optional(b, cond);
    if (o.ty.data is .error_union eu) {
        if (else_c == null)
            rep(b, "S002", cond.span, $"an 'if' on an error union needs 'else |e|' (or handle it with 'catch')");
        // |*x| 指着原来的那份（放在变量里的）；算出来的先放进临时的，指针只读（同可选的 |*v|）
        var r: *hir.Expr = undefined;
        if (c != null and c.by_ref) {
            r = steady(b, o, pre, "__res");
        } else {
            const tmp = hidden_local(b, "__res", o.ty, cond.span);
            pre.stmts.push(b.al(), var_stmt(b, cond.span, tmp, o));
            r = local_ref(b, tmp, cond.span);
        }
        if (c != null) {
            if (eu.payload.data == .void_) {
                // 泛型里 T 正好是 void（重试一件不给值的事）：v 就是个 void，照样能存、能返回
                if (in_instance(b) and !c.destructure and !c.by_ref) payload.* = mk(b, tt.void_t, c.span, .undef)
                else if (!c.destructure and c.name != "_")
                    rep(b, "S002", c.span, $"{tname(b, o.ty)} carries no value to capture");
            } else if (c.by_ref and eu.payload.data == .pointer) {
                rep(b, "S002", c.span, $"the value of {tname(b, o.ty)} is already a pointer: write '|x|'");
                if (b.x.c.text_before(b.at(c.span), "*")) |star| b.x.c.fix("drop the '*'", star, "");
            } else {
                const v = mk(b, eu.payload, c.span, .{ .err_value = r });
                payload.* = if (c.by_ref) addr_of(b, v, c.span) else v;
            }
        }
        err.* = mk(b, tt.any_error(), cond.span, .{ .err_code = r });
        const is_e = mk(b, tt.bool_t, cond.span, .{ .err_is_err = r });
        return mk(b, tt.bool_t, cond.span, .{ .unary = .{ .op = .not, .operand = is_e } });
    }
    if (else_c != null) {
        if (!is_err(o.ty)) rep(b, "S002", else_c.span, $"'else |e|' needs an error union, found {tname(b, o.ty)}");
    }
    const cap = c ?? return if (o.ty.data == .bool_) o else null;
    return capture_subject(b, o, cond, cap, pre, payload);
}

// 捕获登记成当前作用域的局部变量（出错时照样登记，类型是出过错的）；拆开的是解构那一步
pub fn bind_capture(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block) void {
    bind_pattern(b, c, payload, into, false);
}

// mut：var 的解构，拆出来的变量能改
fn bind_pattern(b: *Body, c: *ast.Capture, payload: ?*hir.Expr, into: *hir.Block, mut: bool) void {
    if (c.destructure) {
        destructure(b, c, payload, into, mut);
        return;
    }
    if (c.name == "_") return;
    const ok = payload != null and !is_err(payload.ty);
    const l = declare_local(b, c.name, c.span, if (ok) payload.!.ty else b.tt().error_t, mut);
    l.used = c.quiet;
    if (ok) {
        l.element_of = element_holder(payload.!);
        into.stmts.push(b.al(), var_stmt(b, c.span, l, payload));
    }
}

// 模式里的名字都登记成出过错的（报过错以后，体里用到它们不接着报）
fn declare_failed(b: *Body, c: *ast.Capture) void {
    const et = b.tt().error_t;
    if (!c.destructure) {
        if (c.name != "_" and c.name.len != 0) _ = declare_local(b, c.name, c.span, et, false);
        return;
    }
    for f in c.fields {
        if (f.sub) |sub| declare_failed(b, sub) else _ = declare_local(b, f.name, f.span, et, false);
    }
}

// 按位置拆的有几个：元组、长度写在类型里的数组；别的是 null
fn positions(t: *Type) ?usize {
    return switch (t.data) {
        .array => |x| x.len as usize,
        .struct_ => |x| if (x.shape == .tuple) x.fields.items.len else null,
        else => null,
    };
}

// base（结构体、元组、数组）的第 i 个
fn part_of(b: *Body, base: *hir.Expr, i: usize, span: ast.Span) *hir.Expr {
    if (base.ty.data == .array) {
        const at = mk(b, b.tt().usize_t(), span, .{ .int = i as i512 });
        return mk(b, base.ty.data.array.elem, span, .{ .index = .{ .base, .index = at, .checked = false } });
    }
    return mk(b, base.ty.data.struct_.fields.items[i].ty, span, .{ .field = .{ .base, .index = i as u32 } });
}

// 指着结构体、数组的：拆它指的那个
fn pointed(b: *Body, v: *hir.Expr) *hir.Expr {
    if (v.ty.data != .pointer or v.ty.data.pointer.many) return v;
    const to = v.ty.data.pointer.elem;
    return if (to.data == .struct_ or to.data == .array) mk_at(b, to, v.span, .{ .deref = v }) else v;
}

// 结构体要按字段名拆：照它真的字段写一遍（s.split_once(…) 拆成 .{ .head = key, .tail = value }）
fn field_pattern(b: *Body, t: *Type, c: *const ast.Capture) []const u8 {
    const a = b.al();
    var text: []const u8 = "";
    const fs = t.data.struct_.fields.items;
    for f, i in c.fields, [0..) {
        if (i >= fs.len) break;
        const bound = if (f.sub) |s| s.name else f.name;
        const as_it_is = bound.len == 0 or bound == "_" or bound == fs[i].name;
        const one = if (as_it_is) fs[i].name else fmt.alloc_print(a, $"{fs[i].name} = {bound}");
        text = fmt.alloc_print(a, $"{text}{if (i == 0) "" else ", "}.{one}");
    }
    return fmt.alloc_print(a, $".{{ {text} }}");
}

// .{ .x, .y = w, .z = .{ … } }：值先存进隐藏变量（只算一次），再按字段一个个绑；经指针的也能拆
// .{ a, b }（元组、数组）：按位置一个个绑，个数要对上，_ 不要那一个；mut：var 的解构，拆出来的变量能改
pub fn destructure(b: *Body, c: *ast.Capture, v: ?*hir.Expr, into: *hir.Block, mut: bool) void {
    if (c.by_ref) rep(b, "S002", c.span, $"'*' can't take a destructuring '.{{ … }}'; take '|*x|' and use 'x.field'");
    if (v == null or is_err(v.ty) or c.by_ref) {
        declare_failed(b, c);
        return;
    }
    var base = pointed(b, v);
    const t = base.ty;
    const is_struct = t.data == .struct_;
    if (c.positional) {
        var named = false;
        for f in c.fields { named = named or f.name.len != 0; }
        if (named) {
            rep(
                b, "S002", c.span, $"a pattern names every field ('.{{ .x, .y }}') or none ('.{{ a, b }}' for a tuple)"
            );
            declare_failed(b, c);
            return;
        }
        const n = positions(t) ?? {
            const own = if (is_struct) field_pattern(b, t, c) else "";
            const hint = if (is_struct) fmt.alloc_print(b.al(), $": name the fields, '{own}'") else "";
            rep(b, "S002", c.span, $"'.{{ a, b }}' destructures a tuple or an array, found {tname(b, t)}{hint}");
            const src = n_text(b, c.span);
            if (is_struct
                    and src.starts_with(".{")
                    and src.ends_with("}")
                    and c.fields.len == t.data.struct_.fields.items.len)
                fix(b, "name the fields", c.span, own);
            declare_failed(b, c);
            return;
        };
        if (c.fields.len != n) {
            rep(b, "S002", c.span, $"{tname(b, t)} has {n} elements, the pattern has {c.fields.len}");
            declare_failed(b, c);
            return;
        }
    } else if (!is_struct) {
        rep(
            b, "S002", c.span,
            $"only a struct can be destructured, found {tname(b, t)} ('.{{ .field }}' takes a struct's fields)"
        );
        declare_failed(b, c);
        return;
    }
    base = steady(b, base, into, "__pat"); // 每个字段各用一次
    for f, k in c.fields, [0..) {
        var i = k;
        if (!c.positional) {
            const found_i = t.data.struct_.field_index(f.name);
            if (found_i == null) {
                spelling.no_field(b, f.span, $"{tname(b, t)} has no field \'{f.name}'", t, f.name);
                if (f.sub) |sub| declare_failed(b, sub) else _ = declare_local(b, f.name, f.span, b.tt().error_t, mut);
                continue;
            }
            i = found_i;
        }
        // .value = *s、.{ *a, b }：指着那个字段、元素的指针，同捕获的 |*x|（存进临时变量的只能看）
        const part = part_of(b, base, i, f.span);
        const by_ref = f.sub != null and f.sub.by_ref and !f.sub.destructure;
        const fv = if (by_ref and !is_err(part.ty)) addr_of(b, part, f.span) else part;
        if (!c.positional) member_use(b, f.span, t, f.name, f.sub == null); // .x：字段，也是绑的同名变量
        if (f.sub) |sub| {
            bind_pattern(b, sub, fv, into, mut);
        } else {
            const l = declare_local(b, f.name, f.span, fv.ty, mut);
            code_index.index_hint(b.x.c, b.at(f.span), fv.ty);
            into.stmts.push(b.al(), var_stmt(b, f.span, l, fv));
        }
    }
}

// const .{ .x, .y } = p; / var .{ a, b } = pair;：右边算一次（不是变量时先存起来），拆出来的变量登记在这一层（syntax.md 第 3 节）
fn destructure_var(b: *Body, n: *ast.Node, v: *ast.VarDecl) ?*hir.Stmt {
    if (v.ty) |tn| rep(b, "S002", tn.span, $"a destructuring declaration takes its types from the value; drop ': T'");
    for a in v.attrs { rep(b, "S025", a.span, $"'@{a.name}' doesn't apply to a destructuring declaration"); }
    var rhs: ?*hir.Expr = if (v.value) |x| expr(b, x, null) else null;
    if (rhs != null and rhs.ty.is_untyped()) {
        rep(b, "S006", v.value.!.span, $"this literal has no type to destructure");
        rhs = null;
    }
    const out = new_block(b, n.span);
    out.flat = true;
    destructure(b, v.pattern.!, rhs, out, !v.is_const);
    return st(b, n.span, .{ .block = out });
}

// .{ x, y } = .{ … } 的右边该是什么：左边几个的类型排成的元组；有 _、类型没认出来的不管（右边自己定）
fn wanted_tuple(b: *Body, pat: []const ast.InitItem, rhs: *ast.Node, spots: []const ?*hir.Expr) ?*Type {
    if (rhs.data != .anon_init or rhs.data.anon_init.len != pat.len) return null;
    var wants: RawList(*Type) = .{};
    defer wants.deinit(b.al());
    for it, spot, given in pat, spots, rhs.data.anon_init {
        const s = spot ?? return null;
        if (is_err(s.ty) or it.name.len != 0 or given.name.len != 0 or given.spread) return null;
        wants.push(b.al(), s.ty);
    }
    return b.tt().tuple(wants.items);
}

// .{ a, b } = .{ b, a }; / .{ .lo, .hi } = bounds(xs);：右边先整个算出来放进隐藏变量，再逐个赋给已有的变量（syntax.md 第 3 节）
fn destructure_assign(b: *Body, n: *ast.Node, a: ast.Assign) ?*hir.Stmt {
    const pat = a.lhs.data.anon_init;
    // 左边的先查：右边是 .{ … } 时照它们的类型查（.{ p, n } = .{ null, 3 }）
    var spots: RawList(?*hir.Expr) = .{};
    defer spots.deinit(b.al());
    for it in pat {
        const skip = it.value.data == .enum_lit or (it.value.data == .ident and it.value.data.ident == "_");
        spots.push(b.al(), if (skip) null else check_target(b, it.value, true));
    }
    var rhs = check(b, a.rhs, wanted_tuple(b, pat, a.rhs, spots.items));
    b.forget_assigned(n);
    if (is_err(rhs.ty)) return null;
    rhs = pointed(b, rhs);
    const t = rhs.ty;
    var positional = false;
    for it in pat { positional = positional or (it.name.len == 0 and it.value.data != .enum_lit); }
    const count = if (positional) positions(t) else null;
    if (if (positional) count == null else t.data != .struct_) {
        const what = if (positional) "'.{ a, b } = …' destructures a tuple or an array"
            else "'.{ .x, .y } = …' destructures a struct";
        rep(b, "S002", a.lhs.span, $"{what}, found {tname(b, t)}");
        return null;
    }
    if (count) |k| if (pat.len != k) {
        rep(b, "S002", a.lhs.span, $"{tname(b, t)} has {k} elements, the pattern has {pat.len}");
        return null;
    };
    const blk = new_block(b, n.span);
    const tmp = hidden_local(b, "__rhs", t, a.rhs.span);
    blk.stmts.push(b.al(), var_stmt(b, a.rhs.span, tmp, rhs));
    for it, k in pat, [0..) {
        const target = it.value;
        var i = k;
        if (!positional) { // .lo（赋给同名的变量）、.lo = x
            const name = if (it.name.len == 0) target.data.enum_lit else it.name;
            const found_i2 = t.data.struct_.field_index(name);
            if (found_i2 == null) {
                spelling.no_field(b, target.span, $"{tname(b, t)} has no field \'{name}'", t, name);
                continue;
            }
            i = found_i2;
            if (it.name.len == 0) {
                const l = b.find_local(name);
                if (l == null) {
                    rep(b, "S001", target.span, $"unknown variable '{name}' to assign field '{name}' to");
                    continue;
                }
                l.written = true;
                if (!l.is_mut) rep(b, "S009", target.span, $"can't assign to '{name}': declare it with 'var'");
                const fv = part_of(b, local_ref(b, tmp, a.rhs.span), i, target.span);
                blk.stmts.push(
                    b.al(),
                    st(b, target.span, .{ .assign = .{
                        .lhs = local_ref(b, l, target.span),
                        .rhs = coerce(b, fv, l.ty)
                    } })
                );
                continue;
            }
        }
        const lhs = spots.items[k] ?? continue;
        if (is_err(lhs.ty)) continue;
        if (!is_place(lhs) or !is_mutable(lhs)) {
            rep(
                b, "S009", target.span, $"can't assign to this: only variables declared with 'var', fields and elements"
            );
            continue;
        }
        const fv = part_of(b, local_ref(b, tmp, a.rhs.span), i, target.span);
        blk.stmts.push(b.al(), st(b, target.span, .{ .assign = .{ .lhs, .rhs = coerce(b, fv, lhs.ty) } }));
    }
    return st(b, n.span, .{ .block = blk });
}

pub fn capture_body(b: *Body, body: *ast.Node, c: *ast.Capture, payload: ?*hir.Expr) *hir.Block {
    const blk = new_block(b, body.span);
    open_capture(b);
    bind_capture(b, c, payload, blk);
    if (body.data == .block) {
        push_stmts(b, blk, body.data.block.stmts);
    } else if (stmt(b, body)) |s| {
        blk.stmts.push(b.al(), s);
    }
    close_capture(b, blk);
    return blk;
}

// if (comptime x) |v| A else B：x 有没有编译期就知道（反射找到的那个字段、那个属性）
pub const KnownOptional = struct { value: ?*hir.Expr, elem: *Type }; // value：有的话是它（常量）

pub fn known_optional(b: *Body, i: ast.If) ?KnownOptional {
    const cap = i.capture ?? return null;
    if (i.else_capture != null or cap.by_ref or i.cond.data != .comptime_expr) return null;
    const w = b.x.c.w;
    const mark = w.mark();
    const a = check(b, i.cond, null);
    if (a.ty.data is .optional elem) {
        const at = b.at(i.cond.span);
        const has = if (is_constant(a)) ct_eval(b, mk(b, b.tt().bool_t, i.cond.span, .{ .opt_has = a }), at, true)
            else null;
        if (has) |k| if (k.data is .bool_ yes) {
            if (!yes) return .{ .value = null, .elem };
            const v = mk(b, elem, i.cond.span, .{ .opt_value = .{ .opt = a, .checked = false } });
            if (ct_eval(b, v, at, true)) |x| return .{ .value = x, .elem };
        };
    }
    w.rewind(mark);
    return null;
}

/// 捕获一个编译期的值：名字也是编译期就知道的（#field(v, r.name)）
pub fn bind_known(b: *Body, c: *ast.Capture, v: *hir.Expr, into: *hir.Block) void {
    bind_capture(b, c, v, into);
    if (c.destructure or c.name == "_") return;
    if (b.find_local(c.name)) |l| b.const_inits.put(b.al(), l, v);
}

// 只查走得到的那支，包在 if (true) 里（同条件编译期就知道的 if）
fn if_known(b: *Body, n: *ast.Node, i: ast.If, k: KnownOptional) *hir.Stmt {
    var taken: ?*hir.Stmt = null;
    if (k.value) |v| {
        if (i.otherwise) |o| skip_node(b, o);
        const blk = new_block(b, i.then.span);
        open_capture(b);
        bind_known(b, i.capture.!, v, blk);
        if (i.then.data is .block x) push_stmts(b, blk, x.stmts)
        else if (stmt(b, i.then)) |s| blk.stmts.push(b.al(), s);
        close_capture(b, blk);
        taken = st(b, i.then.span, .{ .block = blk });
    } else {
        var caps = [_]ast.Capture{i.capture.!.*};
        const cap_types = [_]?*Type{k.elem};
        mark_used_in(b, i.then); // 不走的那支：里面的名字照样算用过、能着色
        shadow(b, i.then, true, caps[0..], cap_types[0..]);
        if (i.otherwise) |o| taken = branch(b, o);
    }
    return st(b, n.span, .{ .if_ = .{
        .cond = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true }),
        .then = taken ?? st(b, n.span, .{ .block = new_block(b, n.span) }),
        .otherwise = null
    } });
}

// if (x) |v| A else |e| B（语句）
fn if_capture(b: *Body, n: *ast.Node, i: ast.If) *hir.Stmt {
    if (known_optional(b, i)) |k| return if_known(b, n, i, k);
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const tt = b.tt();
    const outer = new_block(b, n.span);
    var payload: ?*hir.Expr = null;
    var err: ?*hir.Expr = null;
    const has = cond_capture(b, i.cond, i.capture, i.else_capture, outer, &payload, &err);
    const then_hint = branch_hint(b, i.then);
    const else_hint = branch_hint(b, i.otherwise);
    const saved = b.facts.items.len;
    const then = if (i.capture) |cap| st(b, i.then.span, .{ .block = capture_body(b, i.then, cap, payload) })
        else branch(b, i.then);
    const yes = b.known_after(saved);
    var otherwise: ?*hir.Stmt = null;
    if (i.otherwise) |o| {
        otherwise = if (i.else_capture) |ec| st(b, o.span, .{ .block = capture_body(b, o, ec, err) }) else branch(b, o);
    }
    b.join_if(saved, then, yes, otherwise);
    const cond = if (has != null) hinted(b, has, then_hint, else_hint, i.cond.span)
        else mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond, .then, .otherwise } }));
    return st(b, n.span, .{ .block = outer });
}

// ---------------------------------------------------------------- 编译期的值、初值、默认值

// 编译期就知道的值（syntax.md 第 16 节）：字面量、它们组成的结构体 / 数组 / 可选、错误、类型、函数的地址
pub fn is_constant(e: *const hir.Expr) bool {
    return constant_like(e, false);
}

/// 全局的初值放得下的：编译期常量，加上链接时才定的地址（同 C 的地址常量）——
/// &全局变量、它的字段、常量下标的元素，#ptr_from_int(常量)。在函数里读这样的全局不折成它的值（is_constant 不认），照常从内存读
pub fn is_static_init(e: *const hir.Expr) bool {
    return constant_like(e, true);
}

fn constant_like(e: *const hir.Expr, addresses: bool) bool {
    return switch (e.data) {
        .int, .float, .rat, .float_bits, .bool_, .str, .undef, .type_value, .opt_none, .error_const, .fn_ref => true,
        .struct_init, .array_init => |xs| {
            for x in xs {
                if (!constant_like(x, addresses)) return false;
            }
            return true;
        },
        .union_init => |u| u.payload == null or constant_like(u.payload, addresses),
        .opt_wrap, .const_slice => |x| constant_like(x, addresses),
        .addr_of => |x| hir.static_place(x) and (addresses or of_constant(x)),
        // 读一个放着地址的常量全局（const ops = [_]Op{ op, … }）：把它的初值再放一份
        .global => |g| addresses and !g.is_mut and g.init != null and constant_like(g.init, true),
        .intrinsic => |it| addresses
            and it.op == .ptr_from_int
            and it.args.len == 1
            and hir.const_int(it.args[0]) != null,
        .cast => |c| switch (c.kind) {
            .int_resize => c.value.data == .int,
            .slice_ptr, .slice_to_const => c.value.data == .str
                or c.value.data == .const_slice and constant_like(c.value, addresses), // "…" 当 [*:0]const u8：字面量的地址链接时就定了；常量数组的地址（编译期算出的 *const T）同理
            .ptr_cast, .const_cast => c.value.data == .cast
                and c.value.data.cast.kind == .slice_ptr
                and is_constant(c.value)
                or c.value.data == .addr_of and constant_like(c.value, addresses)
                or c.value.data == .fn_ref // f as *fn () void
                or addresses
                and (c.value.data == .addr_of or c.value.data == .intrinsic or c.value.data == .cast)
                and constant_like(c.value, true),
            else => false,
        },
        else => false,
    };
}

// 全局常量的（字段、元素的）：地址指着的东西编译期就知道、也不会变，在函数里照样当常量用
fn of_constant(place: *const hir.Expr) bool {
    return switch (place.data) {
        .global => |g| !g.is_mut and g.init != null and !g.checking,
        .field => |f| of_constant(f.base),
        .index => |x| of_constant(x.base),
        else => false,
    };
}

// 表达式里有没有读初值还查到一半的全局（它的初值绕回来读它自己的值；只取地址的不算）
fn reads_checking(e: *hir.Expr) bool {
    if (e.data == .addr_of and hir.static_place(e.data.addr_of)) return false;
    if (e.data is .global g) return g.checking;
    var found = false;
    hir.each_child(e, |c| => {
        found = found or reads_checking(c);
    });
    return found;
}

// 表达式里有没有调函数（全局变量的初值要编译期跑函数得写 comptime）
pub fn calls_function(e: *hir.Expr) bool {
    if (e.data == .call or e.data == .call_value or e.data == .iface_call) return true;
    var found = false;
    hir.each_child(e, |c| => {
        found = found or calls_function(c);
    });
    return found;
}

// 读到的常量全局变量换成它的值（字段的默认值写常量的名字：state: u32 = unlocked）
pub fn ct_known(e: *hir.Expr) *hir.Expr {
    if (e.data is .global g) {
        if (!g.is_mut) {
            if (g.init) |init| {
                if (is_constant(init)) return init;
            }
        }
    }
    return e;
}

// 编译期求值（selfhost/front/sema/eval.bsl）：检查器帮的忙——调到的函数先查体、
// 外层的 const 局部变量的初值；quiet 时算不了不报（不写 comptime 也在编译期算的：全局常量的初值、数组的长度）
pub fn ct_eval(b: *Body, e: *hir.Expr, at: Span, quiet: bool) ?*hir.Expr {
    const w = b.x.c.w;
    const hooks = eval.Hooks{
        .ensure_body = |f| => ensure_body(w, f),
        .const_local = |l| => const_init(b, l),
    };
    return eval.run(w, hooks, e, at, quiet);
}

// 编译期调到的函数：还没查函数体的先查（在它所在的模块里；正在查的不再查）
pub fn ensure_body(w: *World, f: *hir.Function) bool {
    // 从“只要类型对象”的地方（?*const Patch(…)）绕进来查的函数体：里面要的类型照常解析全，不然类型函数里的 #fields 是空的
    const shallow = w.shallow_args;
    w.shallow_args = 0;
    defer w.shallow_args = shallow;
    if (f.body != null) return true;
    if (f.decl.body == null or f.is_extern or f.checking or f.ty == null) return false;
    check_body(&w.mods[f.unit], f);
    return f.body != null;
}

fn const_init(b: *Body, l: *hir.Local) ?*hir.Expr {
    var at: ?*Body = b;
    while (at) |x| : (at = x.parent) {
        if (x.const_inits.get(l)) |e| return e;
        if (x.ct_values.get(l)) |e| return e;
    }
    return null;
}

// 函数体里写的类型（n 是它的 struct { … }）能用的绑定：实例的绑定，加上里面提到的、编译期就知道的局部常量和局部类型
pub fn with_consts(b: *Body, n: *ast.Node) Ctx {
    var x = b.ctx();
    const text = x.c.src().text[n.span.begin..n.span.end];
    var env: ?*hir.Env = null;
    for s in b.names.items {
        if (!text.contains(s.name)) continue; // 源码里没提到的不抄
        const v = plain_value(const_init(b, s.local) ?? continue) ?? continue;
        if (env == null) env = own_env(b.al(), x.env);
        env.put(b.al(), s.name, v);
        s.local.used = true;
    }
    if (env != null) x.env = env;
    return x;
}

// 正在查的是类型函数（返回 type 的函数：整个在编译期跑）
pub fn in_type_fn(b: *const Body) bool {
    const f = b.func ?? return false;
    const t = f.ty ?? return false;
    return t.data.function.ret.data == .meta;
}

/// 正在查的这段代码只在编译期跑：comptime { … }、类型函数、签名里有只在编译期有的类型的函数（返回 type、#StructField……）。
/// 这里文字能随便拼、comptime var 就是普通的变量、#compile_error 跑到才报
pub fn at_compile_time(b: *const Body) bool {
    if (b.ct_block_depth != 0) return true;
    return if (b.func) |f| hir.compile_time_sig(f) else false;
}

// 当类型用的值（类型函数的结果、编译期就知道条件的 if 选的类型）：要检查时就知道
pub fn type_of_value(b: *Body, e: *hir.Expr, at: ast.Span) *Type {
    const k = ct_value(b, e);
    if (is_err(k.ty)) return b.tt().error_t;
    if (k.data == .type_value) return k.data.type_value;
    if (k.ty.data == .meta) {
        rep(
            b, "S019", at,
            $"this type must be known while checking (a 'type' variable of a type function can't be used as a type)"
        );
    } else {
        rep(b, "S018", at, $"a type was expected here, found a value of type {tname(b, k.ty)}");
    }
    return b.tt().error_t;
}

// 函数体以外写的、要查成值才知道的类型（const Owner = OwnerT();、const Slot = if (builtin.profile) On else Off;）
pub fn type_outside(x: Ctx, n: *ast.Node) *Type {
    var b = Body{ .x };
    const e = check(&b, n, null);
    return type_of_value(&b, e, n.span);
}

// 不写 comptime 也在编译期算的（全局常量的初值、数组的长度、默认值）：常量和它们不调函数算出来的折成常量；算不了给 null，不报错
pub fn fold(b: *Body, e: *hir.Expr, at: ast.Span) ?*hir.Expr {
    if (is_constant(e)) return e;
    if (is_err(e.ty) or calls_function(e)) return null;
    return ct_eval(b, e, b.at(at), true);
}

// 编译期就知道的值折成常量（常量、初值是常量的 const 局部变量、常量的全局、它们不调函数算出来的）；不知道的原样返回，不报错
pub fn ct_value(b: *Body, e: *hir.Expr) *hir.Expr {
    if (is_constant(e) or !ct_leaves(b, e)) return e;
    return ct_eval(b, e, e.span, true) ?? e;
}

// '++' 的一边：编译期就知道的切片切出来的一截也算出来（拼出来的是新的常量；别处不折它——切出来的要指着原来那份）
pub fn ct_joined(b: *Body, e: *hir.Expr) *hir.Expr {
    const s = if (e.data is .slice x) x else return ct_value(b, e);
    if (!ct_leaves(b, s.base) or !ct_leaves(b, s.lo)) return e;
    if (s.hi) |hi| if (!ct_leaves(b, hi)) return e;
    return ct_eval(b, e, e.span, true) ?? e;
}

fn ct_leaves(b: *Body, e: *hir.Expr) bool {
    switch (e.data) {
        .local => |l| return const_init(b, l) != null,
        .global => |g| return !g.is_mut and g.init != null and is_constant(g.init),
        .binary => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .compare => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .logical => |x| return ct_leaves(b, x.lhs) and ct_leaves(b, x.rhs),
        .unary => |x| return ct_leaves(b, x.operand),
        .cast => |x| return ct_leaves(b, x.value),
        .field => |x| return ct_leaves(b, x.base),
        .index => |x| return ct_leaves(b, x.base) and ct_leaves(b, x.index),
        .len, .opt_wrap => |x| return ct_leaves(b, x),
        .size_of => return true, // #size_of / #align_of：照生成时的布局算
        .struct_init, .array_init => |xs| { // .{ .x = -1e30, … }：字段都算得出就整个折掉
            for x in xs {
                if (!ct_leaves(b, x)) return false;
            }
            return true;
        },
        else => return is_constant(e),
    }
}

// 编译期就知道走不到、没有查的代码（if (builtin.os == .windows) 的另一支）：里面出现的名字对应的局部变量、本模块的声明记成用过
// （不然只在那支里用的参数、import 会报 S103 / S102）
// LSP（索引、补全开着）：不查的那支（别的平台的代码）也试着查一遍，只为它里面的名字的着色、跳转、悬停、补全。
// 报的错、要生成和要查体的函数、登记的局部变量都去掉；按运行时的分支查（里面改不了 comptime var，
// 不然会改掉真走的代码看到的值）
pub fn shadow_check(b: *Body, n: *ast.Node) void {
    shadow(b, n, true, &.{}, &.{});
}

pub fn shadow_expr(b: *Body, n: *ast.Node) void {
    shadow(b, n, false, &.{}, &.{});
}

// 反射循环 一遍都不转时的体：捕获登记成类型是错误的局部变量
pub fn shadow_loop(b: *Body, n: *ast.Node, caps: []ast.Capture) void {
    shadow(b, n, true, caps, &.{});
}

// 捕获的类型知道的（编译期展开一遍都不转的 for f in #fields(T)：f 是 #StructField）：照它声明，体里 f.name 这些照样登记
pub fn shadow_loop_typed(b: *Body, n: *ast.Node, caps: []ast.Capture, cap_types: []const ?*Type) void {
    shadow(b, n, true, caps, cap_types);
}

// 剪掉的分支当值试查，带着它该有的类型（const regs: Regs = if (编译期假) .{ .walk = .above } else …：字段名能登记）
pub fn shadow_typed(b: *Body, n: *ast.Node, expected: ?*Type) void {
    shadow_as(b, n, false, &.{}, &.{}, expected);
}

// cap_types：捕获的类型（下标对上 caps；没给的、null 的是错误类型）
pub fn shadow(b: *Body, n: *ast.Node, is_stmt: bool, caps: []ast.Capture, cap_types: []const ?*Type) void {
    shadow_as(b, n, is_stmt, caps, cap_types, null);
}

// expected：当值试查时期望的类型
fn shadow_as(
    b: *Body, n: *ast.Node, is_stmt: bool, caps: []ast.Capture, cap_types: []const ?*Type, expected: ?*Type
) void {
    const w = b.x.c.w;
    if (b.func) |f| f.pruned = true;
    if (w.opts.index == null and w.opts.probe == null and !w.opts.unused_generics) return;
    // 依赖包里的不管（同 instantiate_unused）：看它的文件时以那个文件当入口另查一份。std 的泛型每个实例都把剪掉的分支重查一遍很费
    if (b.x.c.src().lazy) return;
    // 这里记的索引是“试查的”（CodeIndex.trial）：泛型的另一个实例、编译期循环的另一转里这段可能真走到，那一次查出来的才对
    //（for f in #fields(T) { if (…f.type…) { const Item = ItemOf(f.type); … } }：头一个字段不走这支时 Item 试查出来是个变量，
    // 先登记了的话，后面真走到那一转的“是个类型”就记不上）
    const ix = w.opts.index;
    const was_trial = if (ix) |i| i.trial else false;
    if (ix) |i| i.trial = true;
    var trial = Trial.begin(w);
    const ct_mark = b.ct_error_mark; // 里面记的位置在去掉的诊断里：照原样恢复
    const locals = b.locals.items.len;
    w.shadowing += 1;
    defer {
        w.shadowing -= 1;
        b.ct_error_mark = ct_mark;
        b.locals.items = b.locals.items[0..locals];
        if (ix) |i| i.trial = was_trial;
    }
    b.runtime_depth += 1;
    b.push_scope();
    for *cap, k in caps, [0..) { // 捕获（for 的、catch |e| 的）先声明好
        const t: *Type = if (k < cap_types.len) cap_types[k] ?? b.tt().error_t else b.tt().error_t;
        if (!cap.destructure and cap.name != "_") _ = declare_local(b, cap.name, cap.span, t, false);
    }
    if (is_stmt) {
        const w0 = new_while(b); // 体里的 break / continue 有地方去
        w0.once = true;
        if (caps.len != 0) b.loops.push(b.al(), .{ .label = "", .w = w0, .iter = w0 });
        _ = branch(b, n);
        if (caps.len != 0) _ = b.loops.pop();
    } else {
        _ = check(b, n, expected);
    }
    b.pop_scope();
    guesses.keep_names(w, trial.mark.diags); // 走不到的那支里不认识的名字：换个平台才编到，照样是错
    trial.end(b.at(n.span));
    b.runtime_depth -= 1;
}

// 试查一段：报的错、写在里面的函数（lambda、局部类型的方法）查完都丢掉
const Trial = struct {
    w: *World,
    mark: World.Mark,
    functions: usize,
    queued: []usize, // 每个模块排着几个体

    fn begin(w: *World) Trial {
        const queued = mem.alloc(w.a, usize, w.mods.len);
        for *n, *m in queued, w.mods { n.* = m.bodies.items.len; }
        return .{ .w, .mark = w.mark(), .functions = w.functions.items.len, .queued };
    }

    // at：那一段在哪
    fn end(self: *Trial, at: Span) void {
        const w = self.w;
        w.rewind(self.mark);
        drop_trial(&w.functions, self.functions, at, false);
        for *m, i in w.mods, [0..) { drop_trial(&m.bodies, #max(self.queued[i], m.next_body), at, true); }
        mem.free(w.a, self.queued);
    }
};

// from 往后（到这个函数结束，至多几千个字）有没有拿 name 当下标：xs[name]、xs[name + 1]、xs[0..name]。只看字面，给提示用
fn used_as_index(b: *Body, name: []const u8, from: u32) bool {
    if (name.len == 0) return false; // var = 0：名字还没写，找空的字永远在原地
    const text = b.x.c.src().text;
    const end = #min(
        if (b.func) |f| (if (f.decl.body) |x| x.span.end as usize else text.len) else text.len,
        #min(from as usize + 6000, text.len)
    );
    var at = from as usize;
    while (text[at..end].index_of(name)) |i| {
        const lo = at + i;
        const hi = lo + name.len;
        at = hi;
        if (hi >= end or lo == 0) break;
        const open = text[lo - 1] == '[' or (lo >= 2 and text[lo - 2] == '.' and text[lo - 1] == '.');
        if (open and (text[hi] == ']' or text[hi] == ' ' or text[hi] == '.')) return true;
    }
    return false;
}

// from 往后 name 只是数数：加减字面量、和字面量比、写进文字里——写成 i32 不会和谁对不上。只看字面
fn only_counts(b: *Body, name: []const u8, from: u32) bool {
    if (name.len == 0) return false;
    const text = b.x.c.src().text;
    const f = b.func ?? return false;
    const end = (f.decl.body ?? return false).span.end as usize;
    var at = from as usize;
    while (at < end) {
        const lo = at + (text[at..end].index_of(name) ?? break);
        const hi = lo + name.len;
        at = hi;
        if (hi >= end or ascii.is_ident(text[lo - 1]) or ascii.is_ident(text[hi])) continue;
        if (text[lo - 1] == '.') continue; // 别的东西的同名字段
        const rest = text[hi..end].trim_start();
        const before = text[from as usize .. lo].trim_end();
        if (before.ends_with("{") and (rest.starts_with("}") or rest.starts_with(":"))) continue; // $"{n}"
        var tail: []const u8 = "";
        for op in [_][]const u8{ "+= ", "-= ", "== ", "!= ", "<= ", ">= ", "< ", "> ", "% ", "= " } {
            if (tail.len == 0) tail = rest.strip_prefix(op) ?? "";
        }
        if (tail.len == 0 or !ascii.is_digit(tail[0])) return false;
    }
    return true;
}

/// 拿 func 的一份影子、换上 decl（测试块是 test_block）的体试查一遍（补全放了探针的那份，glimpse.bsl）：func 不变
pub fn trial_body(c: *Checker, func: *const hir.Function, decl: *ast.FnDecl, test_block: ?*ast.TestDecl) void {
    const w = c.w;
    const f = mem.create(c.al(), hir.Function);
    f.* = func.*;
    f.decl = decl;
    f.body = null;
    f.uses = .{};
    f.test_decl = test_block;
    f.params = mem.alloc(c.al(), *hir.Local, func.params.len);
    for *to, p in f.params, func.params {
        to.* = mem.create(c.al(), hir.Local);
        to.*.* = p.as_param();
    }
    const at = if (test_block) |t| c.at((if (t.table) |tb| tb.span else t.body.!.span)) else c.at(decl.body.!.span);
    const switches = w.error_switches.items.len;
    const guessing = w.guessing;
    w.guessing = func.guessed;
    var trial = Trial.begin(w);
    if (test_block) |t| check_test(c, f, t) else check_body(c, f);
    trial.end(at);
    w.guessing = guessing;
    w.error_switches.items = w.error_switches.items[0..switches];
}

// 试查完 trial 那一段：里面写的函数（lambda、局部类型的方法）从 from 以后去掉。别处的留着——正经的声明恰好在试查里第一次解析到，
// 丢了以后再也不会查（没有着色、也不报错，还跟打开文件的先后有关）。泛型的实例也记在缓存里、之后真用到时拿到的是同一个：
// 排着的体（queue）先不查，标成等用到了再查（reach.bsl）
fn drop_trial(list: *RawList(*hir.Function), from: usize, trial: Span, queue: bool) void {
    var kept = #min(from, list.items.len);
    for f in list.items[kept..] {
        const at = f.decl.name_span;
        if (f.unit == trial.unit and at.begin >= trial.begin and at.end <= trial.end) continue;
        if (queue and (f.env != null or f.self_t != null)) {
            f.body_pending = true;
            continue;
        }
        list.items[kept] = f;
        kept += 1;
    }
    list.items = list.items[0..kept];
}

/// 悄悄看一眼 n 这个值是什么类型（报错的说法用）：不留诊断；查不出来、写法不简单的（里面有调用、lambda）是 null
pub fn glimpse_type(b: *Body, n: *ast.Node) ?*Type {
    var x = n;
    while (true) x = switch (x.data) {
        .field => |f| f.base,
        .index => |i| i.base,
        .slice => |s| s.base,
        .unary => |u| if (u.op == .amp) u.operand else return null,
        .ident, .string_lit => break,
        else => return null,
    };
    const ty = trial_type(b, n);
    return if (is_err(ty)) null else ty;
}

/// 悄悄查一遍 n 当值用行不行：不留诊断，也不留它排上的函数体
pub fn checks_clean(b: *Body, n: *ast.Node) bool {
    return !is_err(trial_type(b, n));
}

/// 悄悄查一遍 n，什么写法都行（调用也查）：给它的类型，查不过去是错误类型
pub fn trial_type(b: *Body, n: *ast.Node) *Type {
    var trial = Trial.begin(b.x.c.w);
    const ty = expr(b, n, null).ty;
    trial.end(b.at(n.span));
    return ty;
}

// 前面出了错、这一段表达式不查了：里面用到的变量照样算用过（不连带报“没用过”）；LSP 时照样试查一遍（里面的名字着色、能跳）
pub fn skip_expr(b: *Body, n: *ast.Node) void {
    mark_used_in(b, n);
    if (b.x.c.w.opts.index != null or b.x.c.w.opts.probe != null) shadow_expr(b, n);
}

pub fn mark_used_in(b: *Body, n: *ast.Node) void {
    // 两张表留在 World 上反复用：编译期走不到的分支多的代码里这里叫得很密，原来每次向系统要三张表、用完还掉，
    // 采样里占百分之二。先后的次序无所谓（只是标记）
    const w = b.x.c.w;
    const stack = &w.walk_stack;
    const kids = &w.walk_kids;
    stack.clear();
    stack.push(w.a, n);
    while (stack.pop()) |x| {
        if (x.data == .ident) {
            if (b.find_local(x.data.ident)) |l| {
                l.used = true;
            } else if (hide_symbol(b.x.c, x.data.ident)) |s| {
                s.used = true;
            }
        } else if (x.data is .enum_lit name) { // .{ .env }：同名的简写
            if (b.find_local(name)) |l| l.used = true;
        }
        kids.clear();
        ast.children(w.a, x, kids);
        stack.append_slice(w.a, kids.items);
    }
}

// 函数体以外的一段表达式（初值、默认值、长度……）：在 x 里查、落到 want 上；常量算出来的（n / 8、const m = n * 2）折成常量
pub fn check_outside(x: Ctx, n: *ast.Node, want: ?*Type) *hir.Expr {
    var b = Body{ .x };
    const e = expr(&b, n, want);
    return fold(&b, e, n.span) ?? e;
}

// 编译期的整数（数组的长度、枚举成员的值……）：算不了的是 null；failed 是报过错（不再连着报）
pub const ConstInt = struct { v: ?i512, failed: bool };

// 函数体里的编译期整数（类型里的长度）：局部常量也认（const n = 4; var buf: [n]u8）
pub fn const_int_in(b: *Body, n: *ast.Node, want: ?*Type) ConstInt {
    var e = expr(b, n, want);
    if (fold(b, e, n.span)) |f| e = f;
    var v = const_int(e);
    // 调了函数的（[pk_count(E)]#StructField、[holes(p) + 1]Part）：交给编译期的解释器算（同 Zig：数组长度本来就在编译期算，不用再写 comptime）
    if (v == null and !is_err(e.ty) and calls_function(e)) {
        if (ct_eval(b, e, b.at(n.span), true)) |k| v = const_int(k);
    }
    return .{ .v = v, .failed = is_err(e.ty) };
}

pub fn const_int_of(x: Ctx, n: *ast.Node, want: ?*Type) ConstInt {
    var b = Body{ .x };
    return const_int_in(&b, n, want);
}

// 全局变量的初值：有错的报，没定类型的常量（const page = 4096;）不生成变量；
// 别的常量算出来的（const m = n * 2）编译期直接算（check_outside 里折好了）
// 顶层的视图（const post_card = query.view(App, Post, |p| => .{ … })）：值不用算（视图只带着类型，是个空的结构体），
// 类型要照查询查出来——而查询翻出来的代码里有 lambda，得在函数里。放进一个不生成的函数里查：查到的类型给这个常量
fn view_global(x: Ctx, g: *hir.Global, v: *ast.VarDecl, val: *ast.Node) bool {
    if (val.data != .call or val.data.call.args.len == 0 or val.data.call.args[^1].data != .lambda) return false;
    const c = x.c;
    var probe = Body{ .x };
    if (!is_view_fn(&probe, val.data.call.callee)) return false;
    const decl = mem.create(c.al(), ast.FnDecl);
    decl.* = .{ .name = v.name, .name_span = v.name_span };
    const func = mem.create(c.al(), hir.Function);
    func.* = .{ .decl, .display = v.name, .symbol = fmt.alloc_print(c.al(), $"{g.symbol}.view"), .unit = c.unit };
    var b = Body{ .x, .func };
    b.push_scope();
    const e = expr(&b, val, null);
    g.ty = e.ty;
    if (!is_err(e.ty)) g.init = mk(&b, e.ty, val.span, .{ .struct_init = &.{} });
    return true;
}

pub fn global_init(x: Ctx, g: *hir.Global, v: *ast.VarDecl, val: *ast.Node, t0: ?*Type) void {
    if (t0 == null and v.is_const and view_global(x, g, v, val)) return;
    g.checking = true;
    defer g.checking = false;
    var e = check_outside(x, val, t0);
    var t = t0;
    const c = x.c;
    if (t == null) {
        var et = e.ty;
        if (et.is_untyped() and v.is_const and (e.data == .int or e.data == .rat)) {
            g.ty = et; // const page = 4096;：读到的地方直接是它的值
            g.init = e;
            return;
        }
        if (et.is_untyped()) {
            const kind = if (et.data == .untyped_float) "f64" else "i32";
            c.err("S006", c.at(val.span), if (v.is_const) fmt.alloc_print(
                c.al(),
                $"this constant isn't known when compiling, so it needs a type: 'const {v.name}: {kind} = …'"
            ) else fmt.alloc_print(
                c.al(), $"this literal has no type to land on; write it: 'var {v.name}: {kind} = …'"
            ));
            et = c.w.types.error_t;
        }
        t = et;
    }
    e = ct_known(e);
    if (!is_static_init(e) and !is_err(e.ty)) {
        var b = Body{ .x };
        e = folded_parts(&b, e, c.at(val.span));
    }
    if (!is_static_init(e) and !is_err(e.ty)) {
        if (reads_checking(e)) {
            c.err("S015", c.at(v.name_span), "this declaration depends on itself");
            t = c.w.types.error_t; // 绕着的另一头读到它不再报一遍
        } else if (calls_function(e)) {
            c.err(
                "S019", c.at(val.span),
                "a global's initial value is computed when compiling: to run a function then, write 'comptime f(…)'"
            );
            run_when_compiling(c, val, false); // 也可能是想在程序跑起来以后再算：猜的
        } else {
            c.err("S019", c.at(val.span), "a global's initial value must be a compile-time constant");
        }
    }
    g.ty = t;
    g.init = e;
}

// 一张表里有的字段是链接时才定的地址、有的要在编译期算（.size = #trunc(i32, #size_of(File)), .open = open）：整个算不了，一项项来
fn folded_parts(b: *Body, e: *hir.Expr, at: Span) *hir.Expr {
    if (is_static_init(e)) return e;
    switch (e.data) {
        .struct_init, .array_init => |xs| {
            const each = mem.alloc(b.al(), *hir.Expr, xs.len);
            for *to, x in each, xs { to.* = folded_parts(b, x, at); }
            return mk_at(
                b,
                e.ty,
                e.span,
                if (e.data == .struct_init) .{ .struct_init = each } else .{ .array_init = each }
            );
        },
        .opt_wrap => |x| return mk_at(b, e.ty, e.span, .{ .opt_wrap = folded_parts(b, x, at) }),
        .union_init => |u| {
            const payload = folded_parts(b, u.payload ?? return e, at);
            return mk_at(b, e.ty, e.span, .{ .union_init = .{ .variant = u.variant, .payload } });
        },
        else => return if (calls_function(e)) e else ct_eval(b, e, at, true) ?? e, // 要调函数的得写 comptime，看得出来
    }
}

// 上面那条的改法：整个值前面加上 comptime（猜的：调的函数不一定能在编译期跑）
fn run_when_compiling(c: *Checker, val: *const ast.Node, sure: bool) void {
    const at = c.at(val.span);
    const where = Span{ .unit = at.unit, .begin = at.begin, .end = at.begin };
    if (sure) c.fix("write 'comptime' in front", where, "comptime ")
    else c.guess("write 'comptime' in front", where, "comptime ");
}

// 字段的默认值：编译期常量（写常量的名字、常量算出来的也行：折成它的值）
pub fn field_default(x: Ctx, f: *types.StructField, val: *ast.Node) void {
    const e = ct_known(check_outside(x, val, f.ty));
    if (is_err(e.ty)) return;
    if (!is_constant(e)) {
        if (calls_function(e)) {
            var b = Body{ .x };
            if (ct_eval(&b, e, x.c.at(val.span), true) != null) { // done: Atomic(u32) = .init(0)
                x.c.err(
                    "S019", x.c.at(val.span),
                    "a field's default value is computed when compiling: to run a function then, write 'comptime f(…)'"
                );
                run_when_compiling(x.c, val, true);
            } else x.c.err( // started: Instant = Instant.now()
                "S019", x.c.at(val.span),
                "a field's default value is computed when compiling, and this can only run in the program: give it where the value is made"
            );
        } else {
            x.c.err("S019", x.c.at(val.span), "a field's default value must be a compile-time constant");
        }
        return;
    }
    f.default = e;
}

// 参数的默认值：在调用处补上，要是编译期常量（自己报过错的不再报）；#src() 这类每次调用不一样的给 null（在调用处补）
pub fn param_default(x: Ctx, t: ?*Type, val: *ast.Node) ?*hir.Expr {
    if (val.data == .builtin_call) return null;
    const before = x.c.w.errors;
    const e = ct_known(check_outside(x, val, t));
    if (x.c.w.errors == before and !is_err(e.ty) and !is_constant(e)) {
        var b = Body{ .x };
        const runs = calls_function(e) and ct_eval(&b, e, x.c.at(val.span), true) != null; // comptime less: … = natural(K)
        x.c.err(
            "S024", x.c.at(val.span),
            if (runs) "a default value is computed when compiling and filled in at each call: to run a function then, write 'comptime f(…)'"
            else "a default value must be a compile-time constant (it's filled in at each call)"
        );
        if (runs) run_when_compiling(x.c, val, true);
    }
    return e;
}
