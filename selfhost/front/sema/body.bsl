//*
函数体的检查：查一段代码时的状态 `Body`（所在的模块、类型、泛型绑定、函数、作用域、循环），一个函数、一条测试怎么查，
有 deinit 的局部变量放没放。语句在 statements.bsl、捕获和解构在 captures.bsl、编译期的值和初值在 constants.bsl，
switch 在 switches.bsl、for 在 for_loops.bsl，表达式在 exprs.bsl（算术 arithmetic.bsl、比较 comparison.bsl、取成员和下标 members.bsl）、
调用在 calls.bsl（调错了怎么说在 call_hints.bsl、泛型的在 generic_calls.bsl、lambda 和贴进来的在 lambdas.bsl），
接口和插值字符串在 ifaces.bsl，内建在 builtins.bsl（向量和矩阵的在 vectors.bsl、反射的在 reflect.bsl、测试断言在 expect.bsl）。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, HashMap, RawList};
import basalt.syntax.ast;
import .copies;
import .dangling;
import .hir;
import .types;
import .regions;
import .code_index;
import .guesses;
import .unset;
import .freed;
import .spilled;

// break 和 continue 的目标是循环或带标签的 switch。

const LabelDecl = struct { name: []const u8, at: Span };

// 带标签的循环、switch 的标签（节点开头的那个词）记进 labels，LSP 登记成声明；返回之前的个数（离开时退回去）
pub fn enter_label(b: *Body, n: *ast.Node, label: []const u8) usize {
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
pub fn label_use(b: *Body, n: *ast.Node, label: []const u8) void {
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

pub const Loop = struct {
    label: []const u8,
    w: *hir.While,
    owns_iterator: bool = false, // 离开循环前必须先释放临时迭代器。
    iter: ?*hir.While = null, // 反射循环 的这一遍：continue 跳出它
    dispatch: ?*hir.Local = null, // 带标签的 switch：continue :sw 值 写进它、再分派一次
    hops: u32 = 0, // 那个值跑起来才知道的有几处
    used_break: bool = false,
    from: u32 = 0xffff_ffff, // 从源码的哪里开始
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
    quiet: bool = false, // try #expect(x != null) 给的：能当非空用，写了 .! 也不说多余（S116）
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

const ScopeMark = struct {
    names: usize, facts: usize, defers: u32, errdefers: u32, leaving: usize, restores: usize, failures: usize
};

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
    words_of: ?*Type = null, // LSP：正查的这次泛型调用给了哪个结构体类型：后面实参里只是名字的 .x 多半是它的字段（exprs.field_word）
    words_by: ?*Type = null, // LSP：正查的字面量是哪个类型名下的（.Post = .{ .author = query.one(User, .{ .from = .user_id }) }：.user_id 是 Post 的）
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
    conditions: HashMap(*hir.Local, *hir.Expr) = .{}, // const there = x != null and …：判了什么
    const_inits: HashMap(*hir.Local, *hir.Expr) = .{}, // 初值是常量的 const 局部变量：编译期求值也能读
    fails_anyway: bool = false, // 在 #expect_error 要的那个式子里：故意给的错值不报（S035）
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
    call_want: struct { call: ?*ast.Node = null, ty: ?*Type = null } = .{}, // 这次调用的结果要落到什么类型上（generic_call 用）
    mix_at: ?*ast.Node = null, // 元组字面量的一格正好是这个 if / switch：几支合不成一种类型时是 A | B（peer_or_choice）
    only_hint: ?*ast.Node = null, // 传给这个 if 的“要的类型”只是前一支的类型（else if）：可以给别的
    query_at: ?ast.Span = null, // 正在查一条 SQL 查询翻出来的调用：整条查询写在哪
    defer_depth: u32 = 0, // 现在在几层 defer / errdefer 的体里（体里不能离开）
    live_defers: u32 = 0, // 现在的作用域里登记了的 defer / errdefer（return #tail 不能越过）
    live_errdefers: u32 = 0,
    lends_out: bool = false, // 记过经函数转一手存出去的（lent.handed_out）
    frees: bool = false, // 放过东西、让容器长过：查完要走一遍 freed.bsl
    leaving: RawList(hir.Leaving) = .{}, // 现在的作用域里的 defer 要放谁（given_back.bsl）
    failures: RawList(*hir.Local) = .{}, // 现在的作用域里 errdefer |e| 的：出错返回以前把错误写进去
    plain_defer_depth: u32 = 0, // 现在在几层 defer（不含 errdefer）的体里
    defer_keys: RawList([]const u8) = .{}, // 正在查的 defer 体给全局 / 调用方内存赋的非局部值（escape_key）
    restores: RawList([]const u8) = .{}, // 作用域里登记了的 defer 离开时会恢复的地方：先暂存局部地址、defer 恢复的不算逃逸（S031）
    depth: u32 = 0, // 现在在第几层 { } 里（push_stmts）
    borrows: RawList(Borrow) = .{}, // 外层的变量里存着里层块的局部变量 / 临时值的地址：那个块结束时记到变量上（Local.stale）
    kept: RawList(*hir.Kept) = .{}, // 经方法存进容器的局部地址（S130，dangling.bsl）
    passers: RawList(*hir.Local) = .{}, // 拿着过路的一段的变量（stale.bsl）
    overs: RawList(*hir.Local) = .{}, // 其中已经被盖掉的
    overwrites: RawList(hir.Overwritten) = .{}, // 存进循环外面的：循环查完了再说
    touched: RawList([]const u8) = .{}, // 循环里动过的地方
    area_resets: RawList(hir.AreaReset) = .{}, // 循环里收回过的区
    stepping: bool = false, // 正在查 while 的步进语句：它在体后面跑
    dead_stores: bool = false, // 有局部变量记着 dead_store
    quiet_stale: bool = false, // 正在查赋值的目标、取字段的左边：读到悬空的变量先不报（由它们自己判）
    wants: ?*Type = null, // 正在查的这个调用，外面要什么类型（少写了类型参数时照它补）
    watch: ?*Watch = null, // #expect 正查的比较（expect.watched）
    keep_optional: bool = false, // x.! / ?? / ?. / == null / 捕获的左边：要可空值本身，判过空也不缩小（check_optional）
    recast: bool = false, // f as *fn () void 正在查 f：类型不一样时给它自己的函数指针，由 as 换
    proved: RawList(ChoiceFact) = .{}, // 刚查完的 #expect 过了就成立的（optionals.try_expr 收下）
    skip_quiet: bool = false, // 问的是“.! 多不多余”：quiet 的不算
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
            .leaving = self.leaving.items.len,
            .restores = self.restores.items.len,
            .failures = self.failures.items.len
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
        self.leaving.truncate(mark.leaving);
        self.failures.items = self.failures.items[0..mark.failures];
        self.restores.items = self.restores.items[0..mark.restores];
    }

    /// 条件编译期就知道是真是假吗（知道的只查走得到的那支）。errors：查这个条件之前报了几个错——查它时报过错的不算：
    /// 出错的式子留下的占位值多半是 false，照它跳过一支，那支里的错就一条也不报了
    pub fn known_choice(self: *Body, cond: *hir.Expr, errors: u32) ?bool {
        if (self.x.c.w.errors != errors) return null;
        const k = ct_value(self, cond);
        return if (k.data == .bool_) k.data.bool_ else null;
    }

    // const there = p.at != null and …; if (there) …：当那个条件写在这里。它说的是声明那一刻，只有以后变不了的才算数
    //（const、形参，一路没经过指针；同 TypeScript 4.4）
    fn assume_named(self: *Body, was: *hir.Expr, yes: bool) void {
        const from = self.facts.items.len;
        self.assume_choice(was, yes);
        var kept = from;
        for f in self.facts.items[from..] {
            if (f.local.is_mut or f.path.contains(deref_step)) continue;
            self.facts.items[kept] = f;
            kept += 1;
        }
        self.facts.truncate(kept);
    }

    pub fn assume_choice(self: *Body, cond: *hir.Expr, yes: bool) void {
        if (cond.data is .local l) {
            if (self.conditions.get(l)) |was| self.assume_named(was, yes);
            return;
        }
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
    pub fn join_if(self: *Body, saved: usize, then: *hir.Stmt, yes: []const ChoiceFact, otherwise: ?*hir.Stmt) void {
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
        for f in self.facts.items {
            if (f.local == l and !f.dead and f.matches and f.path.eql(path) and !(self.skip_quiet and f.quiet))
                return true;
        }
        return false;
    }

    /// #expect 的条件 cond 查完了：它成立时知道的（哪些不是空的）记在 proved 里，等外面的 try 收
    pub fn prove(self: *Body, cond: *hir.Expr) void {
        const from = self.facts.items.len;
        self.assume_choice(cond, true);
        self.proved.clear();
        for f in self.facts.items[from..] { self.proved.push(self.al(), .{ ..f, .quiet = true }); }
        self.facts.truncate(from);
    }

    /// 往 lhs（局部变量、字段路径）里存了非空的值：以后当非空用，到下次可能存空的为止（同 TypeScript）
    pub fn assume_stored(self: *Body, lhs: *hir.Expr) void {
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

pub fn check_test(c: *Checker, func: *hir.Function, t: *ast.TestDecl) void {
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

/// 这个实例是不收那个类型的函数（报了 #compile_error）造的，或者是这样的实例再造的：里面的错是连带的
pub fn is_moot(func: *const hir.Function) bool {
    var f: ?*const hir.Function = func;
    while (f) |x| : (f = x.made_in) { if (x.moot) return true; }
    return false;
}

pub fn check_body(c: *Checker, func: *hir.Function) void {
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
    if (body.data is .block x) push_stmts(&b, blk, x.stmts); // 语法上坏掉的体不是一块：报过了，当成空的
    func.body = blk;
    finish_body(&b, func, body.span, errors);
    if (b.ct_error_mark) |m| c.w.drop_since(m.diags, c.at(.{ .begin = f.name_span.begin, .end = body.span.end }));
    if (is_moot(func)) c.w.drop_since(first_diag, null);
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
pub fn idle_release(w: *World, ty: *Type) bool {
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
    if (b.x.c.w.errors == errors) dangling.finish(b);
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
    endless_call(b, func);
    unset.read_unset(b, blk);
    freed.after_free(b, blk);
    spilled.on_failure(b, blk);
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
        const self = if (method_of(b.x.c.w, l.ty, "deinit")) |f| (if (f.ty) |t| t.data.function.params[0] else null)
            else null;
        if (self != null and self.data == .pointer and !self.data.pointer.is_const and copies.captured(b, l)) { // 捕获的改不了：先拿到变量里
            b.x.c.warn(
                "S106", l.span,
                fmt.alloc_print(
                    b.al(),
                    $"'{l.name}' has a 'deinit' but is never released: it's yours now, 'var own = {l.name};' and 'defer own.deinit(…);', or hand it over"
                )
            );
            continue;
        }
        b.x.c.warn(
            "S106", l.span,
            fmt.alloc_print(
                b.al(),
                $"'{l.name}' has a 'deinit' but is never released: call '{l.name}.deinit(…)' on every exit, or hand it over{if (handed) fmt.alloc_print(b.al(), $" ('{l.name}.to_owned_slice()' hands over what's in it)") else ""}"
            )
        );
        add_release(b, l);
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
pub fn declare_var(b: *Body, v: *ast.VarDecl, ty: *Type) *hir.Local {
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
    else if (!is_err(ty)) check_name(b.x.c, name, b.at(span), "variable", false); // 局部的类型别名照类型起名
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

// 值真正从哪来：穿过转换、取出可空里的、x ?? return 展开成的那几句（x 先存进一个隐藏变量）。
// sure 是 false 的：没有值的时候换成了别的（x ?? y），不一定是它
const Source = struct { e: ?*hir.Expr, sure: bool };

fn source_of(e0: ?*hir.Expr) Source {
    var e = e0 ?? return .{ .e = null, .sure = true };
    var pre: ?*hir.Block = null;
    var sure = true;
    while (true) {
        switch (e.data) {
            .cast => |c| e = c.value,
            .opt_value => |o| e = o.opt,
            .if_expr => |x| {
                if (x.otherwise.ty.data != .noreturn) sure = false;
                e = x.then;
            },
            .stmt_expr => |x| {
                pre = x.body;
                e = x.value ?? return .{ .e, .sure };
            },
            .local => |l| {
                if (l.is_param) return .{ .e, .sure };
                e = kept_in(pre ?? return .{ .e, .sure }, l) ?? return .{ .e, .sure };
                pre = null;
            },
            else => return .{ .e, .sure }
        }
    }
}

// 值是不是从别处复制来的（还归那里管）：字段、元素、*p、联合的载荷、全局变量；别的局部变量（var b = a;）多半是交给 b，不算
pub fn copied_from(e: ?*hir.Expr) ?[]const u8 {
    const from = source_of(e);
    return if (from.sure) place_of(from.e ?? return null) else null;
}

// 值是哪个调用刚给的（try 剥掉）；不是调用给的是 null
pub fn call_behind(e0: *hir.Expr) ?*hir.Expr {
    var e = e0;
    var pre: ?*hir.Block = null;
    while (true) {
        switch (e.data) {
            .call => return e,
            .cast => |c| e = c.value,
            .err_value => |r| e = r,
            .stmt_expr => |x| {
                pre = x.body;
                e = x.value ?? return null;
            },
            .local => |l| e = kept_in(pre ?? return null, l) ?? return null,
            else => return null
        }
    }
}

fn place_of(e: *const hir.Expr) ?[]const u8 {
    return switch (e.data) {
        .field => "the struct it's a field of",
        .index => "the array or slice it's an element of",
        .deref => "the place the pointer points to",
        .payload => "the union it came out of",
        .global => "the global variable",
        else => null
    };
}

// 归谁管由别处说了算：值是形参，或者 self.x ?? y 这样不一定是谁的
pub fn from_param(e: ?*hir.Expr) bool {
    const from = source_of(e);
    const x = from.e ?? return false;
    return (x.data is .local l and l.is_param) or (!from.sure and place_of(x) != null);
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
pub fn note_release_hints(b: *Body, stmts: []*ast.Node) void {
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
        move_release(b, h, call);
    }
}

// S110 的改法：原来那句放掉的挪到声明后面，写成 defer。先后变了（defer 在块末尾才跑），所以只给人挑
fn move_release(b: *Body, h: ReleaseHint, call: []const u8) void {
    const put = defer_after(b, h.local, call) ?? return;
    var at = b.at(h.call.span);
    const text = b.x.c.w.prog.units.items[at.unit].text;
    while (at.end < text.len and text[at.end] in .{ ' ', ';' }) at.end += 1; // 连着分号；自己占一行的，整行去掉
    while (at.begin > 0 and text[at.begin - 1] in .{ ' ', '\t' }) at.begin -= 1;
    if (at.begin > 0 and text[at.begin - 1] == '\n' and (at.end == text.len or text[at.end] in .{ '\r', '\n' }))
        at.begin -= 1;
    if (at.begin < put.span.end) return;
    b.x.c.guess_all(fmt.alloc_print(b.al(), $"write 'defer {call};' after it"), &.{ put, .{ .span = at, .text = "" } });
}

// 声明 l 的那句后面另起一行写 defer call;
fn defer_after(b: *Body, l: *const hir.Local, call: []const u8, when: []const u8 = "defer") ?Edit {
    if (l.after == 0) return null;
    const text = b.x.c.w.prog.units.items[l.span.unit].text;
    var end = l.after as usize;
    if (end > text.len) return null;
    if (text[end - 1] != ';') { // 分号在语句外面的
        while (end < text.len and text[end] in .{ ' ', '\t' }) end += 1;
        if (end == text.len or text[end] != ';') return null;
        end += 1;
    }
    const line = text[(if (text[0..l.span.begin].last_index_of("\n")) |k| k + 1 else 0)..];
    const pad = line[0 .. line.len - line.trim_start(" \t").len];
    return .{
        .span = .{ .unit = l.span.unit, .begin = end as u32, .end = end as u32 },
        .text = fmt.alloc_print(b.al(), $"\n{pad}{when} {call};")
    };
}

pub const ReleaseFix = struct { title: []const u8, edits: []const Edit };

fn add_release(b: *Body, l: *const hir.Local) void {
    if (release_after(b, l, "defer")) |x| b.x.c.guess_all(x.title, x.edits);
}

/// S106 的改法：声明后面补 defer x.deinit(…)（S110 出错的路上漏放的是 errdefer，when 写哪个）。deinit 收分配器的，用造它时拿的那个、或者这个函数收来的那个；说不准的不给
pub fn release_after(b: *Body, l: *const hir.Local, when: []const u8) ?ReleaseFix {
    const f = method_of(b.x.c.w, l.ty, "deinit") ?? return null;
    const ps = (f.ty ?? return null).data.function.params;
    var from: []const u8 = "";
    if (ps.len > 2) return null;
    if (ps.len == 2) {
        if (ps[1] != mem_allocator(b.x.c.w)) return null;
        if (l.fed_param) |p| from = p.name else for p in b.func?.params ?? &.{} {
            if (p.ty == ps[1]) { from = p.name; break; }
        }
        if (from.len == 0) for p in b.locals.items { // 在它前面声明的 const a = arena.allocator();
            if (p.ty == ps[1] and !p.hidden and p.span.end < l.span.begin) from = p.name;
        }
        if (from.len == 0) return null;
    }
    const put = defer_after(b, l, fmt.alloc_print(b.al(), $"{l.name}.deinit({from})"), when) ?? return null;
    const own = b.x.c.w.prog.units.items[l.span.unit].text[0..l.span.begin].trim_end();
    const title = fmt.alloc_print(b.al(), $"write '{when} {l.name}.deinit({from});' after it");
    if (!l.is_mut and ps[0].data is .pointer p and !p.is_const) { // deinit 要改它：const 也换成 var
        if (!own.ends_with("const")) return null;
        const word = Span{ .unit = l.span.unit, .begin = own.len as u32 - 5, .end = own.len as u32 };
        return .{ .title, .edits = mem.dupe(b.al(), Edit, &.{ .{ .span = word, .text = "var" }, put }) };
    }
    return .{ .title, .edits = mem.dupe(b.al(), Edit, &.{put}) };
}

// ---------------------------------------------------------------- comptime var、comptime { … }
