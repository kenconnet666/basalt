//*
给 LSP 的索引：Options.index 给了时检查顺手记，不开不花钱。
- 表达式的类型（悬停）；名字用到的地方 → 声明的地方，带种类（语义着色）和悬停的说明（找引用、跳转、改名）；
- 声明（名字着色：没用到的也着色）；行内提示（没写类型的 const / var 推出来的类型）。
泛型实例、贴进来的 fn 里同一处代码会记几次：查的时候取第一个、去重。查（悬停、跳转……）在 ide/queries.bsl。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList, Set};
import basalt.syntax.ast;
import .hir;
import .types;
import .types.{Type};
import .checker.{Span, Checker};
import .ifaces;
import .query_chain;
import .body.{Body};

// 名字是什么（LSP 的语义着色、补全的图标）
pub const SymbolKind = enum {
    local, param, constant, variable, function, method, field, struct_, enum_, union_, interface_, type, enum_member,
    module, type_param, operator, label
}; // operator：调了 operator 函数的运算符；label：循环、switch 的标签

pub const ExprType = struct { span: Span, ty: *const Type };

// 悬停时显示的话。只记料、要显示时才拼（detail_text）：一份分析记几十万条，绝大多数没人看——当场拼的话，
// basalt-query 的一个测试文件光记索引就比检查本身还慢（2.0 s，2026-12-21 量的）
pub const Detail = struct {
    lead: []const u8 = "", // 只有一句现成的话时就是它
    name: []const u8 = "",
    sep: []const u8 = ": ",
    ty: ?*Type = null, // 接在 name 和 sep 后面
    tail: []const u8 = "", // 接在类型后面（枚举的成员：Color.red 的 .red）
    resource: bool = false, // 值要自己放（类型有 deinit）时加一行说明
};

fn said(s: []const u8) Detail {
    return .{ .lead = s };
}

pub fn detail_text(a: mem.Allocator, r: *const Ref) []const u8 {
    const d = r.detail;
    var out: RawList(u8) = .{};
    defer out.deinit(a);
    out.append_slice(a, d.lead);
    out.append_slice(a, d.name);
    if (d.ty) |t| {
        const shown = types.type_name(a, t);
        if (shown == d.name and r.kind != .field) return out.to_owned_slice(a); // 占位的类型参数：绑的就是自己
        if (d.name.len != 0) out.append_slice(a, d.sep);
        out.append_slice(a, shown);
        out.append_slice(a, d.tail);
        if (d.resource and body_resource(t))
            out.append_slice(
                a,
                fmt.alloc_print(
                    a, $"\n// a resource (has 'deinit'): release it with '{d.name}.deinit(…)', or hand it on"
                )
            );
    }
    if (r.alias.len == 0 or out.items.index_of(r.alias) != null) return out.to_owned_slice(a);
    return fmt.alloc_print(a, $"{r.alias} = {out.items}"); // 写出用的名字指着谁（system_alloc = fn bs_sys_alloc …）
}

pub const Ref = struct {
    use: Span, // 名字写在哪（字段、方法是 . 后面的名字）
    decl: Span, // 声明（它的名字）在哪
    detail: Detail, // 悬停时显示的：x: u32、fn add(i32, i32) i32、field x: f32
    alias: []const u8 = "", // 经别名用到的（pub const write = bs_write;）：别名
    kind: SymbolKind = .local,
    is_mut: bool = false, // var 的局部 / 全局变量（着色时别的是 readonly）
    shorthand: bool = false, // 解构的简写 .x：既是字段名又是绑定的同名局部变量（改名时拆成 .x = 名字）
    renames: bool = false, // import 里 as 后面的名字：指着原来的声明，自己又是那些用它的地方的声明（改名不动它，找引用顺着它走）
    made: ?*const Type = null, // 类型函数的调用（Combobox(City)）造出来的类型：悬停时把它的成员列出来
    of_type: Span = .{}, // 值（变量、参数、字段）的类型是结构体 / 枚举 / 联合时它的声明（剥掉指针、可选）：悬停时展开它的成员
};

pub const Decl = struct { name: Span, kind: SymbolKind, is_mut: bool = false };

pub const Hint = struct { at: Span, ty: *const Type }; // 显示成 ": 类型"

fn pos_key(s: Span) u64 {
    return (s.unit as u64) << 32 | s.begin as u64;
}

// 一段源码的键：模块 16 位、开头 28 位、长度 20 位；放不下的（几百 MB 的文件、一百万字节的表达式）是 null，那样的不去重
fn span_key(s: Span) ?u64 {
    const len = s.end - s.begin;
    if (s.unit >= 1 << 16 or s.begin >= 1 << 28 or len >= 1 << 20) return null;
    return (s.unit as u64) << 48 | (s.begin as u64) << 20 | len as u64;
}

// 一个名字的写法（字母、数字、_、非 ASCII）
fn is_name_text(t: []const u8) bool {
    if (t.len == 0) return false;
    for ch in t {
        if (!(ch == '_'
            or (ch >= 'a' and ch <= 'z')
            or (ch >= 'A' and ch <= 'Z')
            or (ch >= '0' and ch <= '9')
            or ch >= 0x80))
            return false;
    }
    return true;
}

// break :x / continue :x 的 x → 标签
pub fn index_label_ref(c: *Checker, use: Span, decl: Span, name: []const u8) void {
    const ix = c.w.opts.index ?? return;
    ix.ref(use, decl, said(fmt.alloc_print(c.al(), $"label {name}")), .label, false, false);
}

pub const AliasUse = struct { decl: Span, name: []const u8 };

// use 处的名字经别名 s 找到的（常量别名 pub const write = bs_write;、改了名的 import … as x）：记下，收尾时跳到别名
pub fn note_alias(c: *Checker, use: Span, s: *const Symbol) void {
    const ix = c.w.opts.index ?? return;
    const d = s.decl ?? return;
    if (use.end <= use.begin) return;
    if (d.data == .var_decl) {
        ix.via_alias.put(ix.a, pos_key(use), .{ .decl = s.span, .name = s.name });
    } else if (d.data == .import_decl and module.import_item(d.data.import_decl, s.span) != null) {
        // import .geo.{dot as geo_dot}：用 geo_dot 的地方跳到 as 后面的名字（那里再跳到 dot）
        const it = module.import_item(d.data.import_decl, s.span).!;
        if (it.alias.len == 0) return;
        const at = c.at(it.alias_span);
        ix.via_alias.put(ix.a, pos_key(use), .{ .decl = at, .name = it.alias });
    } else if (d.data == .import_decl and d.data.import_decl.alias.len != 0 and d.data.import_decl.alias != s.member) {
        // import .tx.begin as begin_tx：用 begin_tx 的地方跳到 as 后面的名字（那里再跳到 begin），悬停写 begin_tx = …
        const imp = d.data.import_decl;
        ix.via_alias.put(ix.a, pos_key(use), .{
            .decl = .{ .unit = s.span.unit, .begin = imp.alias_span.begin, .end = imp.alias_span.end },
            .name = imp.alias
        });
    }
}

// 接下来的登记是暂定的（on）/ 正式的；返回原来是哪种——用完照它放回去（外面可能本来就在暂定里：剪掉的分支试查时）
pub fn set_tentative(c: *Checker, on: bool) bool {
    const ix = c.w.opts.index ?? return false;
    const was = ix.tentative;
    ix.tentative = on;
    return was;
}

pub const CodeIndex = struct {
    a: mem.Allocator, // 和检查器的 arena 活得一样长：条目里指着它的类型和文字
    heap: mem.Allocator, // 下面几个列表的：几十万条，扩容时旧的要真的放掉（arena 放不了，会留下一倍的废块）
    // 函数体里面不登记的模块（World.setup 填）：std、下载的包的体里的用处没人问（打开那里的文件时它的包是根，另有一份分析），
    // 又占大半（泛型的每个实例都查一遍体）。声明和签名照记：悬停里点开 std 的类型时借这份问那个文件
    skip: []const bool = &.{},
    in_body: bool = false, // 正在查函数体（body.check_one 设，resolve 去查别的声明时放下）
    types: RawList(ExprType) = .{},
    refs: RawList(Ref) = .{},
    decls: RawList(Decl) = .{},
    hints: RawList(Hint) = .{},
    impls: RawList(Impl) = .{}, // 接口的实现（index_impls 全部查完以后填）：LSP 的“转到实现”
    impl_methods: RawList(ImplMethod) = .{},
    impl_uses: RawList(ImplUse) = .{}, // 哪个类型真的当哪个接口用过（&c as Shape、where T: Shape）：接口的方法改名时跟着改的
    // 已经记过的位置：泛型的每个实例都查一遍体，同一处会来登记很多次（ORM 的一个测试文件 221 万条里只有十几万处不同的），只留第一次的。
    // 查完就放掉；文件改过以后（edited）原来的引用按文件串着，用到哪个文件的位置才放进 known_refs（recall）
    known_refs: HashMap(u64, u32) = .{}, // → refs 的下标
    old_heads: []u32 = &.{}, // 文件 → 它的头一条引用的下标加一；0 是没有、已经放进去了
    old_next: []u32 = &.{}, // 引用 → 同一个文件的下一条的下标加一
    settled: usize = 0, // refs 里前多少条是上次就收好的：别名（via_alias）已经换过了
    known_types: Set(u64) = .{},
    known_decls: Set(u64) = .{},
    known_hints: Set(u64) = .{},
    dropped: bool = false, // 刚才那条 ref 没记（不登记的地方、已经记过）（typed 不要把类型挂到上一条无关的引用上）
    // 不算数的登记分两等，全部查完后位置上还没有更靠得住的登记才补上（settle_tentative）：
    // 试查的（trial）——编译期剪掉的分支试查时记的（constants.bsl 的 shadow_as）：同一段代码在泛型的另一个实例、编译期循环的另一转里
    //   可能真走到，那一次的才对；
    // 暂定的（tentative）——猜的：占位实例里推不出类型的局部（hir.Local.guessed）、类型不知道的字段名。比试查的还靠后。
    // 另一份占位实例推得出类型时用那份的（种类、悬停才对），两份都推不出（鸭子类型）时用这里的
    tentative: bool = false,
    tentative_refs: RawList(Ref) = .{},
    tentative_decls: RawList(Decl) = .{},
    tentative_known: Set(u64) = .{}, // 暂定的里面记过的（只留头一份）
    trial: bool = false,
    trial_refs: RawList(Ref) = .{},
    trial_decls: RawList(Decl) = .{},
    trial_known: Set(u64) = .{}, // 试查的里面记过的（同一段剪掉的代码每个实例都试查一遍：只留头一份）
    // 经常量别名（pub const write = bs_write;）用到的地方 → 别名的名字：收尾时这些用处跳到别名那一行（悬停照旧是函数）
    via_alias: HashMap(u64, AliasUse) = .{},

    pub fn deinit(self: *CodeIndex) void {
        self.tentative_refs.deinit(self.heap);
        self.tentative_decls.deinit(self.heap);
        self.tentative_known.deinit(self.heap);
        self.trial_refs.deinit(self.heap);
        self.trial_decls.deinit(self.heap);
        self.trial_known.deinit(self.heap);
        self.types.deinit(self.heap);
        self.refs.deinit(self.heap);
        self.decls.deinit(self.heap);
        self.hints.deinit(self.heap);
        self.impls.deinit(self.heap);
        self.impl_methods.deinit(self.heap);
        self.impl_uses.deinit(self.heap);
        self.forget_known();
    }

    fn forget_known(self: *CodeIndex) void {
        self.known_refs.deinit(self.heap);
        self.known_types.deinit(self.heap);
        self.known_decls.deinit(self.heap);
        self.known_hints.deinit(self.heap);
        mem.free(self.heap, self.old_heads);
        mem.free(self.heap, self.old_next);
        self.old_heads = &.{};
        self.old_next = &.{};
        self.known_refs = .{};
        self.known_types = .{};
        self.known_decls = .{};
        self.known_hints = .{};
    }

    // 这个位置记过没有；没有的记上
    fn seen(self: *CodeIndex, set: *Set(u64), s: Span) bool {
        return !set.put(self.heap, span_key(s) ?? return false);
    }

    // 正式的引用里这个位置记在第几条（头一条）。改过以后重查的那个函数只碰得到几个文件，几十万条都塞进表里太慢（补全、改字每次都要）
    fn known_ref(self: *CodeIndex, k: u64, unit: u32) ?u32 {
        if (unit as usize < self.old_heads.len) {
            var i = mem.replace(&self.old_heads[unit], 0);
            while (i != 0) {
                const at = i - 1;
                if (span_key(self.refs.items[at].use)) |x| {
                    if (!self.known_refs.contains(x)) self.known_refs.put(self.heap, x, at);
                }
                i = self.old_next[at];
            }
        }
        return self.known_refs.get(k);
    }

    fn expr_type(self: *CodeIndex, t: ExprType) void {
        if (!self.seen(&self.known_types, t.span)) self.types.push(self.heap, t);
    }

    fn hint(self: *CodeIndex, h: Hint) void {
        if (!self.seen(&self.known_hints, h.at)) self.hints.push(self.heap, h);
    }

    fn skips(self: *const CodeIndex, unit: u32) bool {
        return self.in_body and unit as usize < self.skip.len and self.skip[unit as usize];
    }

    fn declare(self: *CodeIndex, d: Decl) void {
        if (self.skips(d.name.unit)) return;
        if (self.tentative) {
            if (!self.seen(&self.tentative_known, d.name)) self.tentative_decls.push(self.heap, d);
            return;
        }
        if (self.trial) {
            if (!self.seen(&self.trial_known, d.name)) self.trial_decls.push(self.heap, d);
            return;
        }
        if (!self.seen(&self.known_decls, d.name)) self.decls.push(self.heap, d);
    }

    fn ref(
        self: *CodeIndex, use: Span, at: Span, detail: Detail, kind: SymbolKind, is_mut: bool, shorthand: bool
    ) void {
        // 零长度的位置是合成出来的代码登记的（没有源码对应）：不登记。登记了的话悬停、跳转、找引用按光标位置查时会命中它
        // （一个 begin == end 的引用正好等于光标所在的位置：点 from 会跳到合成的 Tree.nodes 字段）
        self.dropped = use.end <= use.begin or self.skips(use.unit);
        if (self.dropped) return;
        const r = Ref{ .use, .decl = at, .detail, .kind, .is_mut, .shorthand };
        if (self.tentative or self.trial) {
            // 同一处、指着同一个声明的只留头一份（键里混上声明的位置；和 declare 的键合用一张表，撞上的可能可以不计）
            if (span_key(use)) |k| {
                const mixed = (k *% 0x9E37_79B9_7F4A_7C15) ^ ((at.begin as u64) << 1) ^ (if (shorthand) 1 else 0);
                const known = if (self.tentative) &self.tentative_known else &self.trial_known;
                self.dropped = !known.put(self.heap, mixed);
                if (self.dropped) return;
            }
            return self.pending().!.push(self.heap, r);
        }
        if (span_key(use)) |k| {
            if (self.known_ref(k, use.unit)) |i| {
                const was = &self.refs.items[i as usize];
                self.dropped = was.decl.unit == at.unit and was.decl.begin == at.begin and was.shorthand == shorthand;
                if (self.dropped) return;
            } else self.known_refs.put(self.heap, k, self.refs.items.len as u32);
        }
        self.refs.push(self.heap, r);
    }

    // 刚登记的那条是 import 里 as 后面的名字
    fn mark_renames(self: *CodeIndex, use: Span) void {
        if (self.dropped) return;
        const list = self.pending() ?? &self.refs;
        if (list.items.len != 0 and list.items[^1].use.begin == use.begin) list.items[^1].renames = true;
    }

    // 类型函数的调用算出来了：记在调的那个名字的引用上（泛型的体查很多遍，头一次的算数）
    fn made_type(self: *CodeIndex, use: Span, t: *const Type) void {
        if (self.pending()) |list| { // 不算数的：刚记的那条就是它的话记在那上面
            if (self.dropped or list.items.len == 0) return;
            const last = &list.items[^1];
            if (last.use.unit == use.unit
                    and last.use.begin == use.begin
                    and last.made == null
                    and last.kind == .function)
                last.made = t;
            return;
        }
        const i = self.known_ref(span_key(use) ?? return, use.unit) ?? return;
        const r = &self.refs.items[i as usize];
        if (r.made == null and r.kind == .function) r.made = t;
    }

    // 这里不登记，或者已经登记成泛型的参数了
    fn bound(self: *CodeIndex, use: Span) bool {
        self.dropped = use.end <= use.begin or self.skips(use.unit);
        if (self.dropped or self.tentative or self.trial) return self.dropped;
        const i = self.known_ref(span_key(use) ?? return false, use.unit) ?? return false;
        const kind = self.refs.items[i as usize].kind;
        self.dropped = kind == .type_param or kind == .param;
        return self.dropped;
    }

    // 模块 unit 改过（update.bsl）：moved 给原来的位置现在在哪，在变了的函数体里的给 null——那里登记的去掉，别的平移
    pub fn edited(self: *CodeIndex, unit: u32, moved: Fn(Span) ?Span) void {
        self.forget_known();
        var n: usize = 0;
        var units: usize = 0;
        for *r, i in self.refs.items, [0..) {
            // 和这个文件无关的（绝大多数）原样留着
            if (r.use.unit == unit or r.decl.unit == unit or r.of_type.unit == unit) {
                var x = r.*;
                if (r.use.unit == unit) x.use = moved(r.use) ?? continue;
                if (r.decl.unit == unit) x.decl = moved(r.decl) ?? continue; // 指着变了的体里的：用处也在里面（局部变量），或者那个声明没了
                if (r.of_type.unit == unit) x.of_type = moved(r.of_type) ?? .{};
                self.refs.items[n] = x;
            } else if (n != i) self.refs.items[n] = r.*;
            units = #max(units, self.refs.items[n].use.unit as usize + 1);
            n += 1;
        }
        self.refs.items = self.refs.items[0..n];
        self.settled = n;
        // 重查的函数会把别处的体再登记一遍（贴进来的函数）：留着的照样算记过的——按文件串起来，known_ref 用到时再放进表里
        self.old_heads = mem.alloc(self.heap, u32, units);
        self.old_next = mem.alloc(self.heap, u32, n);
        for *x in self.old_heads { x.* = 0; }
        for k in [0..n) { // 从后往前串：一个文件里记得早的在前
            const at = n - 1 - k;
            const head = &self.old_heads[self.refs.items[at].use.unit];
            self.old_next[at] = head.*;
            head.* = at as u32 + 1;
        }
        n = 0;
        for d in self.decls.items {
            var x = d;
            if (d.name.unit == unit) x.name = moved(d.name) ?? continue;
            self.decls.items[n] = x;
            n += 1;
        }
        self.decls.items = self.decls.items[0..n];
        n = 0;
        for t in self.types.items {
            var x = t;
            if (t.span.unit == unit) x.span = moved(t.span) ?? continue;
            self.types.items[n] = x;
            n += 1;
        }
        self.types.items = self.types.items[0..n];
        n = 0;
        for h in self.hints.items {
            var x = h;
            if (h.at.unit == unit) x.at = moved(h.at) ?? continue;
            self.hints.items[n] = x;
            n += 1;
        }
        self.hints.items = self.hints.items[0..n];
        n = 0;
        for i in self.impls.items {
            var x = i;
            if (i.iface.unit == unit) x.iface = moved(i.iface) ?? continue;
            if (i.ty.unit == unit) x.ty = moved(i.ty) ?? continue;
            self.impls.items[n] = x;
            n += 1;
        }
        self.impls.items = self.impls.items[0..n];
        n = 0;
        for i in self.impl_methods.items {
            var x = i;
            if (i.want.unit == unit) x.want = moved(i.want) ?? continue;
            if (i.have.unit == unit) x.have = moved(i.have) ?? continue;
            self.impl_methods.items[n] = x;
            n += 1;
        }
        self.impl_methods.items = self.impl_methods.items[0..n];
        n = 0;
        for i in self.impl_uses.items {
            var x = i;
            if (i.at.unit == unit) x.at = moved(i.at) ?? continue;
            if (i.ty.unit == unit) x.ty = moved(i.ty) ?? continue;
            self.impl_uses.items[n] = x;
            n += 1;
        }
        self.impl_uses.items = self.impl_uses.items[0..n];
    }

    // 暂定的登记里位置上还没有别的登记的补进正式的（检查完、占位实例都查过以后）
    pub fn settle_tentative(self: *CodeIndex) void {
        defer self.forget_known(); // 登记完了，去重用的表不留着
        defer self.via_alias.clear(); // 记到引用上了；增量检查以后位置会变，留着的键对不上
        const waiting = self.tentative_refs.items.len + self.tentative_decls.items.len + self.trial_refs.items.len
            + self.trial_decls.items.len;
        if (waiting != 0) {
            // 位置 → 那里已经有什么：1 正式的；2 / 4 补过一条引用（普通的 / 简写的 .{ .x }：字段和变量两条引用在同一处）；8 补过声明。
            // 只放等着的那几条的位置，再扫一遍正式的看占了哪些：正式的几十万条、等着的几百条，反过来放慢得多
            var taken: HashMap(u64, u8) = .{};
            defer taken.deinit(self.heap);
            var near: RawList(bool) = .{}; // 哪些文件里有等着的
            defer near.deinit(self.heap);
            for r in self.trial_refs.items { self.await_at(&taken, &near, r.use); }
            for r in self.tentative_refs.items { self.await_at(&taken, &near, r.use); }
            for d in self.trial_decls.items { self.await_at(&taken, &near, d.name); }
            for d in self.tentative_decls.items { self.await_at(&taken, &near, d.name); }
            for *r in self.refs.items { take_at(&taken, near.items, r.use); }
            for *d in self.decls.items { take_at(&taken, near.items, d.name); }
            // 先试查的、后暂定的；每一等里先记的留下
            self.settle_refs(&taken, self.trial_refs.items);
            self.settle_refs(&taken, self.tentative_refs.items);
            self.settle_decls(&taken, self.trial_decls.items);
            self.settle_decls(&taken, self.tentative_decls.items);
        }
        self.tentative_refs.clear();
        self.tentative_decls.clear();
        self.tentative_known.deinit(self.heap);
        self.tentative_known = .{};
        self.trial_refs.clear();
        self.trial_decls.clear();
        self.trial_known.deinit(self.heap);
        self.trial_known = .{};
        defer self.settled = self.refs.items.len;
        if (self.via_alias.len() == 0) return;
        for *r in self.refs.items[self.settled..] {
            const u = self.via_alias.get(pos_key(r.use)) ?? continue;
            r.decl = u.decl;
            r.alias = u.name;
        }
    }

    fn await_at(self: *CodeIndex, taken: *HashMap(u64, u8), near: *RawList(bool), s: Span) void {
        const u = s.unit as usize;
        while (near.items.len <= u) near.push(self.heap, false);
        near.items[u] = true;
        taken.put(self.heap, pos_key(s), 0);
    }

    fn take_at(taken: *HashMap(u64, u8), near: []const bool, s: Span) void {
        if (s.unit as usize >= near.len or !near[s.unit]) return;
        if (taken.get_ptr(pos_key(s))) |x| x.* = 1;
    }

    fn settle_refs(self: *CodeIndex, taken: *HashMap(u64, u8), list: []const Ref) void {
        for r in list {
            const k = pos_key(r.use);
            const have = taken.get(k) ?? 0;
            const bit: u8 = if (r.shorthand) 4 else 2;
            if (have & (1 | bit) != 0) continue;
            taken.put(self.heap, k, have | bit);
            self.refs.push(self.heap, r);
        }
    }

    fn settle_decls(self: *CodeIndex, taken: *HashMap(u64, u8), list: []const Decl) void {
        for d in list {
            const k = pos_key(d.name);
            const have = taken.get(k) ?? 0;
            if (have & (1 | 8) != 0) continue;
            taken.put(self.heap, k, have | 8);
            self.decls.push(self.heap, d);
        }
    }

    // 这会儿的引用记到哪张不算数的表里；正式的是 null
    fn pending(self: *CodeIndex) ?*RawList(Ref) {
        return if (self.tentative) &self.tentative_refs else if (self.trial) &self.trial_refs else null;
    }

    // 刚记的那条引用的值的类型（悬停时展开）
    fn typed(self: *CodeIndex, c: *Checker, t: ?*Type) void {
        if (self.dropped) return;
        const d = type_decl(c, t ?? return) ?? return;
        const items = if (self.pending()) |list| list.items else self.refs.items;
        items[^1].of_type = d;
    }
};

// 值的类型的声明：剥掉单个指针和可选；写在源码里的结构体、枚举、联合才有（编译器造的、元组没有）
pub fn type_decl(c: *Checker, t0: *Type) ?Span {
    var t = t0;
    while (true) {
        switch (t.data) {
            .pointer => |p| {
                if (p.many) return null;
                t = p.elem;
            },
            .optional => |o| t = o,
            else => break,
        }
    }
    const nt = t.named() ?? return null;
    if (nt.name_span.end <= nt.name_span.begin) return null;
    return c.at_unit(nt.unit, nt.name_span);
}

pub fn kind_of_type(t: *const Type) SymbolKind {
    if (placeholder_named(t)) return .type; // 占位实例里猜的类型参数：两份实例一个是结构体、一个是数，着色按类型参数统一
    return switch (t.data) {
        .struct_ => .struct_,
        .enum_ => .enum_,
        .union_ => .union_,
        .interface_ => .interface_,
        else => .type,
    };
}

fn tname(c: *const Checker, t: *const Type) []u8 {
    return types.type_name(c.al(), t);
}

// span 里的名字 name（在开头或者结尾，前后不连着别的字母）：声明的位置常是整个声明，名字在它里面
pub fn index_name_in(c: *const Checker, span: Span, name: []const u8) ?Span {
    if (name.len == 0) return null;
    const t = c.span_text(span);
    const n = name.len as u32;
    const ident: Fn(u8) bool = |ch| => (ch >= 'a' and ch <= 'z')
        or (ch >= 'A' and ch <= 'Z')
        or (ch >= '0' and ch <= '9')
        or ch == '_'
        or ch >= 0x80;
    if (t.starts_with(name) and (t.len == name.len or !ident(t[name.len])))
        return .{ .unit = span.unit, .begin = span.begin, .end = span.begin + n };
    if (t.ends_with(name) and (t.len == name.len or !ident(t[t.len - name.len - 1])))
        return .{ .unit = span.unit, .begin = span.end - n, .end = span.end };
    return null;
}

// 一个声明：名字在 span 里
pub fn index_decl(c: *Checker, span: Span, name: []const u8, kind: SymbolKind, is_mut: bool) void {
    const ix = c.w.opts.index ?? return;
    if (name.len == 0 or name == "_") return;
    const at = index_name_in(c, span, name) ?? return;
    ix.declare(.{ .name = at, .kind, .is_mut });
}

// 一个表达式查完：它的类型；名字（局部变量、全局变量、函数、类型）用到的地方 → 声明
// （字段、枚举成员、变体在查到它们的地方记：exprs.bsl 的 member_use）
pub fn index_expr(b: *Body, n: *ast.Node, e: *hir.Expr) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    if (n.span.end <= n.span.begin) return; // 合成出来的节点（零长度）：不登记（悬停、跳转按光标位置查会命中它）
    if (e.ty.data != .error_ and !ix.skips(b.at(n.span).unit))
        ix.expr_type(.{ .span = b.at(n.span), .ty = e.ty });
    if (n.data == .binary and e.data == .call) { // 重载的运算符、符号运算符：运算符本身指到它调的 operator 函数（悬停、跳到定义、着色）
        const f = e.data.call.callee;
        ix.ref(
            b.at(n.data.binary.op_span),
            c.at_unit(f.unit, f.decl.name_span),
            .{ .lead = "fn ", .name = f.display, .ty = f.ty },
            .operator,
            false,
            false
        );
        return;
    }
    if (query_chain.rewrites(b).contains(n)) return; // 拼成了查询：最外面的子句（.select）不是它拼出来的那个调用（run_query）
    const callee = if (n.data == .call) n.data.call.callee else n;
    const name: ?ast.Span = switch (callee.data) {
        .ident => callee.span,
        .field => |f| f.name_span,
        .enum_lit => |word| if (e.data == .global) name_span_at_end(b, callee.span, word) else null, // .zero 落在类型的常量上
        else => null,
    };
    const at = b.at(name ?? return);
    var x = e;
    // f(x)、ops[op](…)：经 Fn / *fn 调，名字是被调的那个值
    if (x.data == .call_value and n.data == .call) {
        x = x.data.call_value.callee;
        while (x.data == .deref) x = x.data.deref;
        if (x.data == .field and callee.data != .field) return;
    }
    // 分支缩小后的名字仍指向同一声明，悬停和资源提示显示当前位置真正能用的类型。
    const visible = x.ty;
    if (callee.data == .ident and x.data == .payload and x.data.payload.base.data == .local) {
        x = x.data.payload.base;
    }
    // 判过不是 null 的 ?T（if (d != null) 之后的 d）：HIR 是 opt_value(局部)，按那个局部登记
    if (callee.data == .ident and x.data == .opt_value and x.data.opt_value.opt.data == .local) {
        x = x.data.opt_value.opt;
    }
    switch (x.data) {
        .local => |l| {
            if (l.hidden) return;
            if (!is_name_text(c.span_text(at))) return; // 展开出来的值（贴进来的回调 |x| => …）位置是整个表达式：不当成用到这个局部
            const was = ix.tentative;
            if (l.guessed) ix.tentative = true; // 占位实例里推不出类型的：暂定（另一份实例推得出时用那份的）
            defer ix.tentative = was;
            const detail = Detail{
                .name = l.name,
                .ty = visible,
                .resource = true
            };
            ix.ref(
                at, l.span, detail,
                if (l.is_param or l.pasted_param) .param else if (l.ty.data == .meta) .type else .local, l.is_mut, false
            ); // 局部的类型别名当值用（f(X, …)）：同声明处着类型色
            ix.typed(c, visible);
        },
        .call => |cl| if (n.data == .call) fn_ref(c, ix, at, cl.callee),
        .type_value => {
            // 泛型的 $T、T: type 写在算式里（if (T == Box)）：已经登记成参数了（index_binding），不是绑的那个类型的用处——
            // 算上的话找 Box 的引用会把每个 T 正好是 Box 的实例里的 T 都列出来
            if (n.data == .ident and lookup.bound(b.ctx(), n.data.ident) != null) return;
            index_value(b, at, x);
        },
        .global, .fn_ref, .make_closure => index_value(b, at, x),
        else => if (n.data == .call) index_callee(b, callee), // 编译期算完了的调用（query.many(…)）：HIR 里只剩结果
    }
}

/// 这个值就是哪个声明（全局变量、函数、类型）：at 是写着它名字的地方，也可以在引号里（#has_decl(T, "limit")）
pub fn index_value(b: *Body, at: Span, x: *const hir.Expr) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    switch (x.data) {
        .global => |g| {
            ix.ref(
                at,
                c.at_unit(g.unit, g.span),
                .{ .lead = if (g.is_mut) "var " else "const ", .name = g.name, .ty = g.ty },
                if (g.is_mut) .variable else .constant,
                g.is_mut,
                false
            );
            ix.typed(c, g.ty);
        },
        .fn_ref => |f| fn_ref(c, ix, at, f),
        .make_closure => |mc| if (mc.func.thunk_of) |f| fn_ref(c, ix, at, f), // 具名函数当值交给 Fn（ask(Box.twice, b)）
        .type_value => |t| {
            const nt = t.named() ?? return;
            ix.ref(
                at,
                c.at_unit(nt.unit, if (nt.name_span.end > nt.name_span.begin) nt.name_span else nt.span),
                .{ .lead = "type ", .ty = t },
                kind_of_type(t),
                false,
                false
            );
        },
        else => {},
    }
}

// 没定类型的全局常量（const n = 256）、只在编译期有的常量（里面放着类型的结构体）用到的地方：检查器直接给它的值、HIR 里没有 .global，这里单独记一条引用（着色、悬停、跳到定义）
pub fn index_untyped_global(b: *Body, span: ast.Span, g: *hir.Global) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    const init = g.init ?? return;
    ix.ref(
        b.at(span),
        c.at_unit(g.unit, g.span),
        .{ .lead = "const ", .name = g.name, .ty = init.ty },
        .constant,
        false,
        false
    );
}

// 没定类型的局部常量（const n = 13）用到的地方：同上，值直接代入了，单独记一条引用
pub fn index_untyped_local(b: *Body, span: ast.Span, l: *hir.Local, ty: *Type) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    if (l.hidden) return;
    if (!is_name_text(c.span_text(b.at(span)))) return; // 位置是整个表达式（展开的回调）：不登记
    const shown = l.name;
    const kind: SymbolKind = if (l.is_param or l.pasted_param) .param else if (l.ty.data == .meta) .type else .local; // 参数着参数色、类型的局部着类型色，同它的声明
    ix.ref(b.at(span), l.span, .{ .name = shown, .ty }, kind, l.is_mut, false);
}

// 匿名结构体字面量（.{ .user = 1 }）里的字段名：它自己就是声明（字段没有别处声明），登记成字段、悬停写 名字: 类型
pub fn index_field_here(b: *Body, name_span: ast.Span, name: []const u8, ty: *Type, shorthand: bool) void {
    if (name_span.end > name_span.begin) index_field_at(b.x.c, b.at(name_span), name, ty, shorthand);
}

/// 同上，不在函数体里的（就地写的 struct { a: i32 }）
pub fn index_field_at(c: *Checker, at: Span, name: []const u8, ty: *Type, shorthand: bool) void {
    const ix = c.w.opts.index ?? return;
    ix.ref(at, at, .{ .lead = "field ", .name, .ty }, .field, false, shorthand);
}

// LSP 的占位实例里取类型参数的成员（鸭子类型的 backend.ensure_history()、q.Row）：占位的类型没有它，实例里才知道。
// 照样登记成方法 / 字段（着色、悬停写明是类型参数的成员；没有声明可跳）
// 占位实例的类型参数（placeholder_type 造的：名字是 前缀.<T#n>）
pub fn is_placeholder_type(t: *Type) bool {
    return placeholder_named(t);
}

pub fn placeholder_named(t: *const Type) bool {
    if (t.distinct_name) |d| return d.name.index_of(".<") != null;
    if (t.data != .struct_) return false;
    const name = t.data.struct_.named.name;
    return name.index_of(".<") != null and name.ends_with(">");
}

// 类型参数里的类型（签名里的 Q.Row）：占位的类型没有它，照样着色（暂定）
pub fn index_guessed_type(c: *Checker, use: Span, bt: *Type, name: []const u8) void {
    const ix = c.w.opts.index ?? return;
    if (!is_placeholder_type(bt)) return;
    const was = ix.tentative;
    ix.tentative = true;
    defer ix.tentative = was;
    index_builtin(c, use, fmt.alloc_print(c.al(), $"type {tname(c, bt)}.{name} (known in an instance)"), .type, .{});
}

// 占位实例里推不出类型的局部写在类型的位置上：暂定登记到那个局部（种类同它声明处：变量）
pub fn index_guessed_local(b: *Body, use: ast.Span, l: *hir.Local) void {
    const ix = b.x.c.w.opts.index ?? return;
    const was = ix.tentative;
    ix.tentative = true;
    defer ix.tentative = was;
    ix.ref(
        b.at(use), l.span, said(fmt.alloc_print(b.al(), $"{l.name} (its type is known in an instance)")), .local, false,
        false
    );
}

// 占位的类型实例里算不出来的常量（pub const Entity = S.Entity;，S 是占位的）写在类型的位置上：暂定登记到它的声明。
// 只在给没人用的泛型造占位实例的那几轮里（World.guessing）；是这种是 true
pub fn index_guessed_alias(c: *Checker, use: Span, s: *Symbol) bool {
    if (!c.w.guessing or s.kind == .type or s.kind == .ctor or s.span.end <= s.span.begin) return false;
    const ix = c.w.opts.index ?? return true;
    const was = ix.tentative;
    ix.tentative = true;
    defer ix.tentative = was;
    ix.ref(
        use, s.span, said(fmt.alloc_print(c.al(), $"{s.name} (known in an instance)")), .constant, false, false
    );
    return true;
}

// t 是出过错的（推不出类型的值再取成员：main.len）也登记，说明写“类型不知道”
pub fn index_guessed_member(b: *Body, name_span: ast.Span, t: *Type, name: []const u8, kind: SymbolKind) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    // 占位实例里（占位函数，或者占位类型实例的方法：Box(<T>).reason 里的 self.inner.reason），或者被取成员的就是占位类型 / 推不出的类型
    if (!body.in_placeholder(b) and !placeholder_named(t) and t.data != .error_) return;
    const of = if (t.data == .error_) "a value whose type depends on the type parameters"
        else fmt.alloc_print(c.al(), $"type parameter {tname(c, t)}");
    const was = ix.tentative;
    ix.tentative = true; // 暂定：另一份占位实例查得出时用那份的
    defer ix.tentative = was;
    index_builtin(
        c,
        b.at(name_span),
        fmt.alloc_print(c.al(), $"{name}: a member of {of} (known in an instance)"),
        kind,
        .{}
    );
}

// lambda 里用到外层的局部变量（经上下文拿，HIR 里是 ctx 的字段）：按原来的变量登记（跳到它的声明、着同样的颜色）
pub fn index_captured(b: *Body, span: ast.Span, l: *hir.Local) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    if (l.hidden) return;
    if (!is_name_text(c.span_text(b.at(span)))) return;
    const kind: SymbolKind = if (l.is_param or l.pasted_param) .param else if (l.ty.data == .meta) .type else .local;
    ix.ref(
        b.at(span),
        l.span,
        .{ .name = l.name, .ty = l.ty },
        kind,
        l.is_mut,
        false
    );
}

// 局部的类型别名（const X = #Int(.signed, 80);、const Color = enum { … };）在类型的位置上用到：跳到那个局部常量，着类型色
pub fn index_local_type(b: *Body, use: ast.Span, l: *hir.Local, t: *Type) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    ix.ref(b.at(use), l.span, .{ .lead = "type ", .name = l.name, .sep = " = ", .ty = t }, .type, false, false); // 种类同声明处（body.bsl 的 declare_local）
}

// 查询 lambda 的参数：不是真的局部变量，按位置登记；t 是它的实体，不知道是 null（只写 name）。kind：if (x) |v| 的 v 是 .local
pub fn index_local_at(
    b: *Body, use: ast.Span, decl: ast.Span, name: []const u8, t: ?*Type, kind: SymbolKind = .param
) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    ix.ref(b.at(use), b.at(decl), if (t == null) said(name) else .{ .name, .ty = t }, kind, false, false);
    ix.typed(c, t);
}

fn fn_ref(c: *Checker, ix: *CodeIndex, at: Span, f: *hir.Function) void {
    const decl_at = c.at_unit(f.unit, f.decl.name_span);
    ix.ref(
        at,
        decl_at,
        .{ .lead = "fn ", .name = f.display, .ty = f.ty },
        if (f.owner != null or f.iface != null) .method else .function,
        false,
        false
    );
}

// 成员用到的地方：字段、枚举的成员、联合的变体
/// written：没写类型的结构体的字段写在哪个字面量里（exprs.written_field；别的类型给空的）
pub fn index_member(c: *Checker, use: Span, t: *Type, name: []const u8, shorthand: bool, written: Span) void {
    const ix = c.w.opts.index ?? return;
    const unit = info_unit(t);
    // 照着别的类型造的（类型函数里的 #Struct、#Enum、#Union）：跳到原来那个字段、成员；
    // 编译器造的类型（builtin.Os、#StructField）的成员没有写在源码里：只着色、悬停，没有跳过去的地方
    const where: Fn(Span, ast.Span) Span = |origin, sp| => if (written.end != 0) written
        else if (origin.end != 0) origin
        else if (sp.end == 0) .{} else c.at_unit(unit, sp);
    switch (t.data) {
        .struct_ => |info| {
            const i = info.field_index(name) ?? return;
            const f = info.fields.items[i];
            ix.ref(
                use,
                where (f.origin, f.span),
                .{ .lead = "field ", .name = f.name, .ty = f.ty },
                .field,
                false,
                shorthand
            );
            ix.typed(c, f.ty);
        },
        .enum_ => |info| {
            const m = info.members.items[info.member_index(name) ?? return];
            ix.ref(
                use, where (m.origin, m.span), .{ .ty = t, .tail = fmt.alloc_print(c.al(), $".{name}") },
                .enum_member, false, false
            );
        },
        .union_ => |info| {
            const i = info.variant_index(name) ?? return;
            const v = info.variants.items[i];
            const payload = if (v.payload.data == .void_) "" else fmt.alloc_print(c.al(), $": {tname(c, v.payload)}");
            ix.ref(
                use, where (v.origin, v.span),
                .{ .ty = t, .tail = fmt.alloc_print(c.al(), $".{v.name}{payload}") },
                .enum_member, false, false
            );
        },
        else => {},
    }
}

// 行内提示：没写类型的 const / var 推出来的类型，显示在名字后面
pub fn index_hint(c: *Checker, name: Span, t: *Type) void {
    const ix = c.w.opts.index ?? return;
    if (t.data == .error_) return;
    if (!ix.skips(name.unit))
        ix.hint(.{ .at = .{ .unit = name.unit, .begin = name.end, .end = name.end }, .ty = t });
}

// 类型是在哪个模块里声明的（字段、成员的位置在它的模块里）
pub fn info_unit(t: *Type) u32 {
    return if (t.named()) |nt| nt.unit else 0;
}

fn body_resource(t: *Type) bool {
    return statements.resource_type(t);
}

import .body;
import .statements;

// ---------------------------------------------------------------- 声明

// 模块里的一个名字解析完（resolve.bsl 的 resolve_symbol）：类型、类型构造器、泛型函数、函数和类型的别名记成声明
// （普通函数、全局变量在 new_function、resolve_global 里记）；import 绑的名字记成用到目标的地方
pub fn index_symbol(c: *Checker, s: *Symbol) void {
    const ix = c.w.opts.index ?? return;
    _ = ix;
    if (s.is_auto) return;
    const d = s.decl ?? return;
    switch (d.data) {
        .fn_decl => if (s.generic) index_decl(c, s.span, s.name, .function, false),
        .var_decl => |v| switch (s.kind) {
            .type => if (s.ty) |t| index_decl(c, s.span, s.name, kind_of_type(t), false),
            .fn_, .alias => index_decl(c, s.span, s.name, .function, false),
            .ctor => { // 类型构造器：名字和参数（RawList(T: type, comptime n: usize) 的 T、n）
                index_decl(c, s.span, s.name, ctor_kind(v), false);
                for p in v.params { param_self(c, c.at_unit(s.owner, p.span), p); }
            },
            else => {},
        },
        .import_decl => if (s.kind == .alias) import_alias(c, s),
        else => {},
    }
}

fn ctor_kind(v: *ast.VarDecl) SymbolKind {
    const val = v.value ?? return .type;
    if (val.data != .container_type) return .type;
    return if (val.data.container_type.kind == .enum_) .enum_ else .struct_;
}

// import .geo.{Vec2}、import .geo.Vec2、import .geo.area as a：名字 → 目标模块里的声明
fn import_alias(c: *Checker, s: *Symbol) void {
    const t = s.target ?? return;
    if (t.span.end <= t.span.begin) return;
    if (s.decl) |d| { // import .tx.begin as begin_tx：路径最后一段和 as 后面的名字都指到目标
        if (d.data == .import_decl and d.data.import_decl.alias.len != 0) {
            const imp = d.data.import_decl;
            const ps = c.at(imp.path_span);
            const last = Span{
                .unit = ps.unit,
                .begin = ps.end - #min(s.member.len as u32, ps.end - ps.begin),
                .end = ps.end
            };
            if (c.span_text(last) == s.member) point(c, last, s.member, t, s.member);
            point(c, c.at(imp.alias_span), imp.alias, t, fmt.alloc_print(c.al(), $"{imp.alias} = {s.member}"));
            c.w.opts.index.!.mark_renames(c.at(imp.alias_span));
            return;
        }
    }
    const n = #min(s.member.len as u32, s.span.end - s.span.begin);
    const name = Span{ .unit = s.span.unit, .begin = s.span.end - n, .end = s.span.end };
    if (c.span_text(name) != s.member) return;
    point(c, name, s.member, t, s.member);
    if (s.decl) |d| { // import .geo.{dot as geo_dot}：as 后面的名字也指到目标
        if (d.data != .import_decl) return;
        const it = module.import_item(d.data.import_decl, s.span) ?? return;
        if (it.alias.len == 0) return;
        point(c, c.at(it.alias_span), it.alias, t, fmt.alloc_print(c.al(), $"{it.alias} = {s.member}"));
        c.w.opts.index.!.mark_renames(c.at(it.alias_span));
    }
}

// import 的名字 use 指到 t。t 是那边转出来的模块（import ui.icons.{lucide}，icons 里写着 pub import .lucide）时同别处的模块名：
// 跳到它的文件，不到那一行 pub import
fn point(c: *Checker, use: Span, name: []const u8, t: *Symbol, shown: []const u8) void {
    if (t.kind == .module) return index_module_use(c, use, name, t);
    c.w.opts.index.!.ref(use, t.span, said(shown), target_kind(t), false, false);
}

// import 绑的名字指到的符号的种类（着色）
fn target_kind(t: *const Symbol) SymbolKind {
    return switch (t.kind) {
        .fn_ => .function,
        .global => if (t.global) |g| (if (g.is_mut) .variable else .constant) else .constant,
        .type => if (t.ty) |ty| kind_of_type(ty) else .type,
        .ctor => ctor_symbol_kind(t),
        else => .type,
    };
}

// 类型构造器的符号的种类（同声明处 index_symbol 记的 ctor_kind）：用到、import 它的地方和声明一个颜色
fn ctor_symbol_kind(s: *const Symbol) SymbolKind {
    const d = s.decl ?? return .type;
    return if (d.data == .var_decl) ctor_kind(d.data.var_decl) else .type;
}

// 函数（方法）的名字和参数；编译期的类型参数（T: type）记成 type_param
pub fn index_fn(c: *Checker, f: *ast.FnDecl, is_method: bool) void {
    if (c.w.opts.index == null) return;
    index_decl(c, c.at(f.name_span), f.name, if (is_method) .method else .function, false);
    for p in f.params { index_decl(c, c.at(p.span), p.name, if (type_param(p)) .type_param else .param, false); }
}

// 只有签名的参数（接口的方法）：声明，悬停是源码里写的 名字: 类型
// 接口的声明：关联常量（const Rows: type）、方法名登记成声明（悬停是 接口.名字），方法签名里的类型名登记（关联类型指到接口里的那一行；
// 别的按类型解析，解析不了的不报）。原来接口里只有参数名有着色
pub fn index_interface(x: resolve.Ctx, ie: *const ast.Interface, display: []const u8) void {
    const c = x.c;
    const ix = c.w.opts.index ?? return;
    var assoc_at = RawList(Span){};
    defer assoc_at.deinit(c.al());
    for d in ie.assoc {
        const at = index_name_in(c, c.at(d.span), d.name) ?? Span{};
        assoc_at.push(c.al(), at);
        if (at.end <= at.begin) continue;
        const is_type = d.ty != null and module.is_type_kw(d.ty);
        const kind: SymbolKind = if (is_type) .type else .constant;
        const shown = if (d.ty) |t| c.span_text(.{ .unit = c.unit, .begin = t.span.begin, .end = t.span.end }) else "";
        ix.declare(.{ .name = at, .kind });
        ix.ref(at, at, said(fmt.alloc_print(c.al(), $"const {display}.{d.name}: {shown}")), kind, false, false);
    }
    for mn in ie.methods {
        const f = mn.data.fn_decl;
        if (index_name_in(c, c.at(f.name_span), f.name)) |at| {
            ix.declare(.{ .name = at, .kind = .method });
            ix.ref(at, at, said(fmt.alloc_print(c.al(), $"fn {display}.{f.name}")), .method, false, false);
        }
        for p in f.params { iface_type_names(x, ie, assoc_at.items, p.ty); }
        iface_type_names(x, ie, assoc_at.items, f.ret);
    }
}

// 接口方法签名里的类型：一层层拆到名字；是关联类型的指到它，别的按类型解析（报的错丢掉）
fn iface_type_names(x: resolve.Ctx, ie: *const ast.Interface, assoc_at: []const Span, n0: ?*ast.Node) void {
    const n = n0 ?? return;
    const c = x.c;
    switch (n.data) {
        .ptr_type => |p| iface_type_names(x, ie, assoc_at, p.elem),
        .slice_type => |sl| iface_type_names(x, ie, assoc_at, sl.elem),
        .array_type => |ar| iface_type_names(x, ie, assoc_at, ar.elem),
        .optional_type, .error_union_type => |e| iface_type_names(x, ie, assoc_at, e),
        .ident => |name| {
            for d, i in ie.assoc, [0..) {
                if (d.name == name and assoc_at[i].end > assoc_at[i].begin) {
                    c.w.opts.index.!.ref(
                        c.at(n.span), assoc_at[i], said(fmt.alloc_print(c.al(), $"const {name}")), .type, false, false
                    );
                    return;
                }
            }
            if (name == "Self") return;
            const mark = c.w.mark();
            defer c.w.rewind(mark);
            _ = resolve.resolve_type(x, n);
        },
        else => {
            const mark = c.w.mark();
            defer c.w.rewind(mark);
            _ = resolve.resolve_type(x, n);
        },
    }
}

pub fn index_sig_params(c: *Checker, f: *ast.FnDecl) void {
    if (c.w.opts.index == null) return;
    for p in f.params { param_self(c, c.at(p.span), p); }
}

// 一个参数的声明 + 指向自己的引用（悬停显示 名字: 类型；用到它的地方各自另记）
fn param_self(c: *Checker, span: Span, p: ast.Param) void {
    const ix = c.w.opts.index ?? return;
    if (p.name.len == 0 or p.name == "_") return;
    const at = index_name_in(c, span, p.name) ?? return;
    const kind: SymbolKind = if (type_param(p)) .type_param else .param;
    ix.declare(.{ .name = at, .kind });
    const ty = if (p.ty) |t| c.span_text(.{ .unit = span.unit, .begin = t.span.begin, .end = t.span.end }) else "";
    ix.ref(
        at, at, said(fmt.alloc_print(c.al(), $"{if (p.is_comptime) "comptime " else ""}{p.name}: {ty}")), kind, false,
        false
    );
}

// 函数类型里参数的名字（Fn(line: u32) bool）：没有用它的地方，只着色、悬停
pub fn index_type_params(c: *Checker, ft: ast.FnType) void {
    if (c.w.opts.index == null or ft.names.len == 0) return;
    for s, ty in ft.names, ft.params {
        if (s.end > s.begin) param_self(c, c.at(s), .{ .name = c.span_text(c.at(s)), .ty });
    }
}

fn type_param(p: ast.Param) bool {
    const t = p.ty ?? return false;
    return t.data == .ident and t.data.ident == "type";
}

// import 的路径：每段指到那个模块的文件开头（悬停显示模块的文档）；找不到模块的段（std 这样只是名字的一段）只着色、悬停。
// last_is_module：最后一段是模块（import .geo.Vec2 的 Vec2 是声明，由 import_alias 记）
pub fn index_import_path(c: *Checker, imp: *ast.Import, target: u32, last_is_module: bool) void {
    const ix = c.w.opts.index ?? return;
    const at = c.at(imp.path_span);
    const text = c.span_text(at);
    var parts = List(Span).init(c.al());
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '{') break; // .{ List, HashMap }：后面是导入的名字，不是路径（以前当成一段，各段的模块错开一位）
        if (text[i] == '.' or text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r') {
            i += 1;
            continue;
        }
        var j = i;
        while (j < text.len
                and text[j] != '.'
                and text[j] != ' '
                and text[j] != '\t'
                and text[j] != '\n'
                and text[j] != '\r')
            j += 1;
        parts.push(.{ .unit = at.unit, .begin = at.begin + i as u32, .end = at.begin + j as u32 });
        i = j;
    }
    if (!last_is_module and parts.items.len != 0) _ = parts.pop();
    const units = c.w.prog.units.items;
    var name: []const u8 = if (target < units.len) units[target].prefix else "";
    var k = parts.items.len;
    while (k > 0) {
        k -= 1;
        var to = Span{ .unit = 0, .begin = 0, .end = 0 };
        var found = false;
        if (name.len != 0) {
            for u, n in units, [0..) {
                if (u.prefix == name) {
                    to = .{ .unit = n as u32, .begin = 0, .end = 0 };
                    found = true;
                }
            }
        }
        const written = c.span_text(parts.items[k]);
        // 依赖在 package.jsonc 里另起了名字（import query_sqlite; 那个包的模块是 query.sqlite）：写出两个名字的关系
        const shown = if (name.len == 0) written
            else if (name.ends_with(written)) name
            else fmt.alloc_print(c.al(), $"{written} = {name}");
        ix.ref(
            parts.items[k],
            if (found) to else .{},
            said(fmt.alloc_print(c.al(), $"module {shown}")),
            .module,
            false,
            false
        );
        name = if (name.last_index_of(".")) |dot| name[0..dot] else "";
    }
    if (last_is_module and imp.alias.len != 0) ix.declare(.{ .name = c.at(imp.alias_span), .kind = .module });
    parts.deinit();
}

// 类型名用到的地方（类型的位置上写的 Vec2、geo.Vec2、RawList(u8) 的 List）→ 声明
pub fn index_type_use(c: *Checker, use: Span, s: *Symbol) void {
    const ix = c.w.opts.index ?? return;
    if (s.span.end <= s.span.begin) return;
    switch (s.kind) {
        .type => {
            const t = s.ty ?? return;
            // 别名（const Md = llvm.Metadata;、const Selector = []Filter;）：悬停写出它自己的名字和指到的类型
            ix.ref(
                use,
                s.span,
                .{ .lead = "type ", .name = s.name, .sep = " = ", .ty = t },
                kind_of_type(t),
                false,
                false
            );
        },
        .ctor => ix.ref(
            use, s.span, said(fmt.alloc_print(c.al(), $"type {s.name}(…)")), ctor_symbol_kind(s), false, false
        ),
        else => {},
    }
}

// 没有声明的名字（内建的 len、builtin.os、Fn、error.x）：着色、悬停；decl 是有的话跳过去的地方
pub fn index_builtin(c: *Checker, use: Span, detail: []const u8, kind: SymbolKind, at: Span) void {
    const ix = c.w.opts.index ?? return;
    ix.ref(use, at, said(detail), kind, false, false);
}

// 类型函数的调用 n 的结果是 t：悬停在 Combobox(City) 的名字上，签名底下列出造出来的类型的字段和方法
pub fn index_made(c: *Checker, n: *ast.Node, t: *const Type) void {
    const ix = c.w.opts.index ?? return;
    if (n.data != .call or (t.data != .struct_ and t.data != .enum_ and t.data != .union_)) return;
    const callee = n.data.call.callee;
    const name: ast.Span = switch (callee.data) {
        .ident => callee.span,
        .field => |f| f.name_span,
        else => return,
    };
    ix.made_type(c.at(name), t);
}

// import builtin 和 builtin.x 里 builtin 的悬停（成员各自的说明在 lookup.bsl 的 builtin_members）
pub const builtin_detail = "module builtin: the target and the build's settings, known at compile time (arch, libc, endian, os, mode, is_test, sanitize, profile, hot, counters; the types Src, Os, Mode, Sanitize)";

// builtin.Os 这些类型没有声明可跳：悬停直接把成员列出来（从类型自己取，不另写一份）
pub fn builtin_type_detail(c: *Checker, name: []const u8, t: *Type) []const u8 {
    const a = c.al();
    var out: RawList(u8) = .{};
    out.append_slice(a, fmt.alloc_print(a, $"type builtin.{name} = "));
    switch (t.data) {
        .enum_ => |et| {
            out.append_slice(a, "enum { ");
            for m, i in et.members.items, [0..) {
                if (i != 0) out.append_slice(a, ", ");
                out.append_slice(a, m.name);
            }
            out.append_slice(a, " }");
        },
        .struct_ => |st| {
            out.append_slice(a, "struct { ");
            for f, i in st.fields.items, [0..) {
                if (i != 0) out.append_slice(a, ", ");
                out.append_slice(a, fmt.alloc_print(a, $"{f.name}: {tname(c, f.ty)}"));
            }
            out.append_slice(a, " }");
        },
        else => out.append_slice(a, tname(c, t)),
    }
    out.append_slice(a, fmt.alloc_print(a, $"  // {lookup.builtin_doc(name)}"));
    return out.to_owned_slice(a);
}

// builtin.探针：表里的名字（类型的位置只给类型）
pub fn probe_builtin(c: *Checker, types_only: bool) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    if (types_only) p.types_only = true;
    for m in lookup.builtin_members {
        if (types_only and !m.is_type) continue;
        probe_add(c, m.name, if (m.is_type) .type else .constant, m.doc, .{});
    }
}

// 贴进来的调用（收 fmt.Interp 的 fn、带回调的……：lambdas.bsl 的 paste_call）：HIR 里留下的是贴进来的体、没有调用，
// 被调的名字在这里记进索引 → 它的声明（着色、跳转、引用；io.println、fmt.alloc_print 这些以前没有）
pub fn index_fn_use(c: *Checker, use: Span, f: *hir.Function) void {
    const ix = c.w.opts.index ?? return;
    ix.ref(
        use, c.at_unit(f.unit, f.decl.name_span), said(fmt.alloc_print(c.al(), $"fn {f.display}")),
        if (f.owner != null or f.iface != null) .method else .function, false, false
    );
}

// 泛型函数的调用，实例还没定下来（可能定不下来：占位实例里编译期的实参算不出、实参写错了）：被调的名字先指到它的声明。
// 调成了的话那边的正式登记在先（带着实例的签名）；调用的人把登记设成暂定的再调这里
pub fn index_generic_use(c: *Checker, use: Span, f: *const ast.FnDecl, unit: u32, method: bool) void {
    const ix = c.w.opts.index ?? return;
    ix.ref(
        use, c.at_unit(unit, f.name_span), said(fmt.alloc_print(c.al(), $"fn {f.name}")),
        if (method) .method else .function, false, false
    );
}

// 出错的调用：被调的名字记进索引（模块里的函数、模块.函数）。找名字时报的错丢掉
pub fn index_callee(b: *Body, callee: *ast.Node) void {
    const c = b.x.c;
    const ix = c.w.opts.index ?? return;
    const mark = c.w.mark();
    defer c.w.rewind(mark);
    var found: ?*Symbol = null;
    var use = ast.Span{};
    switch (callee.data) {
        .ident => |name| {
            if (b.find_local(name) == null and lookup.bound(b.ctx(), name) == null) {
                found = lookup.lookup(c, name, c.at(callee.span));
                use = callee.span;
            }
        },
        .field => |f| {
            if (lookup.module_named(b.ctx(), f.base)) |m| {
                found = lookup.module_member(b.x, m, f.base, f.name, f.name_span, true);
                use = f.name_span;
            } else if (f.base.data != .ident or b.find_local(f.base.data.ident) == null) { // Capture.drain、GenBody(T, F, A).run：类型里的函数
                const t = resolve.alias_type(b.ctx(), f.base) ?? return;
                if (t.named() == null) return;
                const func = resolve.method_of(c.w, t, f.name) ?? return;
                index_fn_use(c, c.at(f.name_span), func);
                return;
            }
        },
        else => {},
    }
    var s = found ?? return;
    if (s.kind == .alias) s = s.target ?? return;
    if (s.kind != .fn_) return;
    const d = s.decl ?? return;
    if (d.data != .fn_decl) return;
    ix.ref(
        c.at(use), c.at_unit(s.owner, d.data.fn_decl.name_span),
        said(fmt.alloc_print(c.al(), $"fn {d.data.fn_decl.name}")), .function, false, false
    );
}

// 接口的方法用到的地方（s.name()、Shape.name(&x)）→ 接口里的声明
pub fn index_iface_method(c: *Checker, use: Span, it: *types.InterfaceInfo, m: types.InterfaceMethod) void {
    const ix = c.w.opts.index ?? return;
    ix.ref(
        use, c.at_unit(m.owner_unit, m.decl.name_span), said(fmt.alloc_print(c.al(), $"fn {it.display}.{m.name}")),
        .method, false, false
    );
}

// 表达式里的模块名（geo.len2 的 geo）：跳到那个模块的文件（同 import 路径的段：IDE 里点模块名到模块，不到 import 那一行）
pub fn index_module_use(c: *Checker, use: Span, name: []const u8, s: *Symbol) void {
    const ix = c.w.opts.index ?? return;
    const units = c.w.prog.units.items;
    const known = s.unit < units.len;
    const to = if (known) Span{ .unit = s.unit, .begin = 0, .end = 0 } else Span{};
    const full = if (known) units[s.unit].prefix else name;
    const shown = if (full.ends_with(name)) full else fmt.alloc_print(c.al(), $"{name} = {full}"); // import … as vk：悬停写出这个名字和它指的模块
    ix.ref(use, to, said(fmt.alloc_print(c.al(), $"module {shown}")), .module, false, false);
}

// 泛型实例的签名 / 函数体里的名字：检查它的检查器不一定是节点所在文件的（泛型方法的实例是在实例化处的检查器里查的，位置却是模板所在文件的偏移）。
// use 这一段文本在它标的单元里就是 name 就照原样；不是的话找文本在这个位置正好是 name 的单元（先找类型声明所在的），都没有就不登记（登记了只会指错地方、
// 位置超出文件长度时 LSP 出着色还会读到界外）
fn node_unit(c: *Checker, use: Span, name: []const u8) ?Span {
    const units = c.w.prog.units.items;
    if (use.unit < units.len
            and use.end <= units[use.unit].text.len
            and units[use.unit].text[use.begin..use.end] == name)
        return use;
    for u, i in units, [0..) {
        if (use.end <= u.text.len and u.text[use.begin..use.end] == name)
            return .{ .unit = i as u32, .begin = use.begin, .end = use.end };
    }
    return null;
}

// 泛型里的 T、comptime n 用到的地方 → 它在模板的参数里的声明（按位置找：use 所在的泛型函数 / 类型构造器的参数）。
// 悬停显示绑的是什么
pub fn index_binding(c: *Checker, use0: Span, name: []const u8, v: hir.Value) void {
    const ix = c.w.opts.index ?? return;
    const use = node_unit(c, use0, name) ?? return;
    if (ix.bound(use)) return; // 每个实例都走到这里：头一个登记过就够了，不用再拼说明、找参数
    var at = Span{};
    var of: []const u8 = ""; // 写着的类型
    var value_kind = SymbolKind.param; // 值的种类同它声明的地方：参数，或者函数 / 类型里的 const（写在里面的类型的方法用到它）
    if (param_decl(c, use, name)) |found| {
        at = found.at;
        if (found.konst) value_kind = .local;
        if (found.ty.end > found.ty.begin) of = c.span_text(found.ty);
    }
    const lead = fmt.alloc_print(c.al(), $"comptime {name}{if (of.len != 0) ": " else ""}{of}");
    switch (v) {
        .ty => |t| {
            const own = value_kind == .local; // 类型函数里的 const Mask = #Int(…)：同它声明处，是类型的名字
            ix.ref(
                use,
                at,
                .{ .lead = if (own) "type " else "type parameter ", .name = name, .sep = " = ", .ty = t },
                if (own) .type else .type_param,
                false,
                false
            );
        },
        .int => |n| ix.ref(
            use, at, said(fmt.alloc_print(c.al(), $"{lead} = {n.v}")), value_kind, false, false
        ),
        .bool_ => |b| ix.ref(
            use, at, said(fmt.alloc_print(c.al(), $"{lead} = {b}")), value_kind, false, false
        ),
        else => ix.ref(use, at, said(lead), value_kind, false, false),
    }
}

// use 所在的声明（模块里的函数、类型构造器，类型里的方法）里叫 name 的参数
// 找到的声明：在哪、写着的类型在哪（没写是空的）；konst 是它是个 const（不是参数）
const Found = struct { at: Span, ty: Span = .{}, konst: bool = false };

fn param_decl(c: *Checker, use: Span, name: []const u8) ?Found {
    if (use.unit >= c.w.prog.units.items.len) return null;
    return params_in(c, use, name, c.w.prog.units.items[use.unit].module.decls);
}

fn params_in(c: *Checker, use: Span, name: []const u8, decls: []*ast.Node) ?Found {
    for n in decls {
        if (use.begin < n.span.begin or use.end > n.span.end) continue;
        switch (n.data) {
            .fn_decl => |f| {
                // 先看写在它里面的类型（return struct { … fn save(self, P: type, …) … }、const Local = struct { … }）：
                // use 在那里面的方法里时，名字是那个方法的参数、那个类型里的常量
                if (f.body) |inside| {
                    if (params_inside(c, use, name, inside)) |s| return s;
                }
                if (param_named(use.unit, f.params, name)) |x| return x;
                if (const_named(use, f.body, name)) |s| return .{ .at = s, .konst = true };
                return null;
            },
            .var_decl => |v| {
                if (v.value) |val| {
                    if (val.data == .container_type) {
                        if (params_in(c, use, name, val.data.container_type.decls)) |s| return s;
                    }
                }
                if (param_named(use.unit, v.params, name)) |x| return x;
                return null;
            },
            else => return null,
        }
    }
    return null;
}

// 顺着包住 use 的子节点往里找，碰到类型的体（struct { … }）就在它的声明里找：里面的方法的参数，找不到再看这个类型自己的常量
// （const Sch = …;）。最里面的先算
fn params_inside(c: *Checker, use: Span, name: []const u8, n: *ast.Node) ?Found {
    const a = mem.c_allocator(); // 用完就放
    var kids: RawList(*ast.Node) = .{};
    defer kids.deinit(a);
    ast.children(a, n, &kids);
    for k in kids.items {
        if (use.begin < k.span.begin or use.end > k.span.end) continue;
        if (k.data == .container_type) {
            const decls = k.data.container_type.decls;
            if (params_in(c, use, name, decls)) |s| return s;
            if (params_inside(c, use, name, k)) |s| return s;
            for d in decls {
                if (d.data != .var_decl or d.data.var_decl.name != name) continue;
                const at = d.data.var_decl.name_span;
                return .{ .at = .{ .unit = use.unit, .begin = at.begin, .end = at.end }, .konst = true };
            }
            return null;
        }
        return params_inside(c, use, name, k); // 包住 use 的子节点只有一个
    }
    return null;
}

// use 所在的函数体里（一层层的块）前面写的 const name：写在函数里的类型能用它（constants.bsl 的 with_consts）
fn const_named(use: Span, block: ?*ast.Node, name: []const u8) ?Span {
    const n = block ?? return null;
    if (n.data != .block) return null;
    var hit: ?Span = null;
    for s in n.data.block.stmts {
        if (s.span.begin > use.begin) break;
        if (s.data == .var_decl and s.data.var_decl.name == name) {
            const at = s.data.var_decl.name_span;
            hit = .{ .unit = use.unit, .begin = at.begin, .end = at.end };
        } else if (s.span.end >= use.end) {
            hit = const_named(use, s, name) ?? hit;
        }
    }
    return hit;
}

fn param_named(unit: u32, params: []ast.Param, name: []const u8) ?Found {
    for p in params {
        if (p.name != name) continue;
        const ty: Span = if (p.ty) |t| .{ .unit, .begin = t.span.begin, .end = t.span.end } else .{};
        return .{ .at = .{ .unit, .begin = p.span.begin, .end = p.span.begin + name.len as u32 }, .ty };
    }
    for p in params { // 推断变量：参数的类型里第一次写 $T 的那个 T
        if (infer_named(unit, p.ty, name)) |at| return .{ .at };
    }
    return null;
}

fn infer_named(unit: u32, n0: ?*ast.Node, name: []const u8) ?Span {
    const n = n0 ?? return null;
    switch (n.data) {
        .infer_type => |v| return if (v == name) Span{ .unit, .begin = n.span.end - name.len as u32, .end = n.span.end }
            else null,
        .ptr_type => |p| return infer_named(unit, p.elem, name),
        .slice_type => |sl| return infer_named(unit, sl.elem, name),
        .array_type => |x| return infer_named(unit, x.len, name) ?? infer_named(unit, x.elem, name),
        .optional_type, .error_union_type => |e| return infer_named(unit, e, name),
        .call => |c| {
            for x in c.args {
                if (infer_named(unit, x, name)) |at| return at;
            }
        },
        .builtin_call => |c| {
            for x in c.args {
                if (infer_named(unit, x, name)) |at| return at;
            }
        },
        .fn_type => |ft| {
            for x in ft.params {
                if (infer_named(unit, x, name)) |at| return at;
            }
            return infer_named(unit, ft.ret, name);
        },
        else => {},
    }
    return null;
}

import .checker.{Symbol};

// ---------------------------------------------------------------- 补全的探针

// 补全时光标处打了一半的名字换成探针名再查一遍：第一次碰到它时记下那里能写的名字。
// 单独的名字：作用域里的局部（里层的先）、泛型绑定、所在类型里的成员、模块的名字；x.探针：值的字段和方法；
// T.探针：变体、常量、方法；模块.探针：它 pub 的声明；.探针：按期望的类型
// 函数写给人看的样子，照声明的原文：(n: u64)、!i64。当方法写的不带接收者
pub const ShownCall = struct { params: []const u8 = "", ret: []const u8 = "" };

pub const ProbeItem = struct {
    label: []const u8,
    kind: SymbolKind,
    detail: []const u8 = "", // 类型
    call: ShownCall = .{}, // 函数：怎么调
    decl: Span = .{}, // 声明在哪（补全里显示它的文档；内建的、编译器造的没有）
    insert: []const u8 = "", // 填进去的片段（查询的子句带着 lambda 的骨架）；空的照名字、签名
    docs: []const u8 = "", // 没有声明的说明
    also: []const []const u8 = &.{}, // 别处的叫法（@also_called）：打这些名字的开头也找得到
};

pub const Probe = struct {
    a: mem.Allocator, // 名字、说明从它分配（比分析活得长）
    name: []const u8,
    hit: bool = false,
    stop_at_hit: bool = false, // 碰到了后面就不用查了（整个程序为它查的；在现成的分析上探时要查完，那份还要用）
    unit: ?u32 = null, // 探针写在哪个文件里：整个程序为它查时先查这个文件（checker.bsl 的 probe_first）
    at: ?u32 = null, // 在现成的分析上探时它在哪：那份的树里这里还是打到一半的名字
    member: bool = false, // 在 . 后面：只给成员
    types_only: bool = false, // 类型的位置（x: 探针）
    on_type: bool = false, // . 前面是类型（Box.探针）：方法要自己给接收者
    through_error: ?ast.Span = null, // . 前面的值会出错（!T）：给的是里面那个的成员，这是它那一段（要先 try）
    can_try: bool = false, // 那里能写 try：所在的函数能往外交错误
    through_optional: bool = false, // . 前面的值可能没有（?T）：给的是里面那个的成员，写进去要是 ?.
    wanted: []const u8 = "", // 那里要什么类型（显示的名字）；不知道是空的。对得上的排在前面
    items: RawList(ProbeItem) = .{}, // 里层的先；同名的只留第一个
    seen: Set([]const u8) = .{}, // items 里有的名字（windows.h 一个模块两万三千个，挨个比要六秒）

    pub fn deinit(self: *Probe) void {
        self.seen.deinit(self.a);
        self.items.deinit(self.a);
    }
};

pub fn probing(c: *const Checker, name: []const u8) bool {
    const p = c.w.opts.probe ?? return false;
    return !p.hit and name == p.name;
}

fn probe_add(
    c: *Checker, label: []const u8, kind: SymbolKind, detail: []const u8, at: Span,
    known_as: []const *ast.Node = &.{}, // 别处的叫法（@also_called 的那几段文字）
    call: ShownCall = .{}
) void {
    const p = c.w.opts.probe.!;
    // 探针自己、运算符方法（写不出 x.operator+）、编译器造的（名字里有 . 或 $）不列
    if (label.len == 0
            or label == p.name
            or (label.starts_with("operator") and label.len > 8)
            or label.index_of(".") != null
            or label.index_of("$") != null)
        return;
    if (p.seen.contains(label)) return; // 里层的先加：同名的外层被遮住
    const kept = mem.dupe(p.a, u8, label);
    _ = p.seen.put(p.a, kept);
    @allow(.deinit) // 从 p.a 分配，同名字、说明一起放
    var also: RawList([]const u8) = .{};
    for x in known_as {
        if (x.data == .string_lit) also.push(p.a, mem.dupe(p.a, u8, x.data.string_lit));
    }
    p.items.push(p.a, .{
        .label = kept,
        .kind,
        .detail = mem.dupe(p.a, u8, detail),
        .call,
        .decl = at,
        .also = also.items
    });
}

// 期望的类型怎么显示：?T、!T 上写 T 也行，照 T 说。bool 不算（条件多半从一个别的类型的值写起：if (n == …)）
pub fn probe_wants(c: *Checker, expected: ?*Type) void {
    const p = c.w.opts.probe.!;
    p.wanted = "";
    var t = expected ?? return;
    if (t.data == .optional) t = t.data.optional;
    if (t.data == .error_union) t = t.data.error_union.payload;
    if (t.data == .bool_ or t.data == .error_ or t.is_untyped()) return;
    p.wanted = mem.dupe(p.a, u8, tname(c, t));
}

// unit 里声明的函数 d（知道实例的类型时是 ft）怎么调。返回的类型写真的，太长的（一层层套着的泛型）照声明写
fn shown_call(c: *Checker, unit: u32, d: *const ast.FnDecl, ft: ?*Type, method: bool) ShownCall {
    const a = c.w.opts.probe.!.a;
    const m = &c.w.mods[unit];
    var out = List(u8).init(a);
    out.push('(');
    for p, i in d.params, [0..) {
        if (method and i == 0) continue;
        if (out.items.len > 1) out.append_slice(", ");
        if (out.items.len > 100) { out.append_slice("…"); break; }
        const last = p.value ?? p.ty; // name: T = 默认值
        one_line(&out, m.span_text(m.at(.{ .begin = p.span.begin, .end = if (last) |x| x.span.end else p.span.end })));
    }
    out.push(')');
    const real = if (ft) |t| tname(c, t.data.function.ret) else "";
    var ret = List(u8).init(a);
    if (d.ret != null and (real.len == 0 or real.len > 40)) one_line(&ret, m.span_text(m.at(d.ret.span)))
    else ret.append_slice(real);
    return .{ .params = out.to_owned_slice(), .ret = ret.to_owned_slice() };
}

// 几行的写成一行：空白连着的并成一个
fn one_line(out: *List(u8), text: []const u8) void {
    const from = out.items.len;
    var it = text.split_whitespace();
    while (it.next()) |word| {
        if (out.items.len != from) out.push(' ');
        out.append_slice(word);
    }
}

fn makes_type(s: *const Symbol) bool {
    const d = s.decl ?? return false;
    return d.data == .fn_decl and module.is_type_kw(d.data.fn_decl.ret);
}

// 模块里的一个名字（声明或者 import 绑的；import 的跟到真正的声明）
fn probe_symbol(c: *Checker, name: []const u8, s0: *Symbol) void {
    var s = s0;
    if (s.kind == .alias) {
        resolve.resolve(c, s);
        s = s.target ?? return;
    }
    switch (s.kind) {
        .type => probe_add(
            c, name, if (s.ty) |t| kind_of_type(t) else .type, if (s.ty) |t| tname(c, t) else "", s.span,
            spelling.other_names(spelling.declared_attrs(s.decl))
        ),
        .ctor => probe_add(c, name, .type, fmt.alloc_print(c.al(), $"{name}(…)"), s.span),
        .fn_ => probe_add(
            c, name, if (makes_type(s)) .type else .function, // Act(T)：类型函数，写在类型的位置上
            if (s.func) |f| (if (f.ty) |t| tname(c, t) else "") else if (s.generic) "generic" else "", s.span,
            spelling.other_names(spelling.declared_attrs(s.decl)), call_of(c, s, false)
        ),
        .global => probe_add(
            c, name, if (s.global) |g| (if (g.is_mut) .variable else .constant) else .constant,
            if (s.global) |g| (if (g.ty) |t| tname(c, t) else "") else "", s.span
        ),
        .module, .builtin_module => probe_add(c, name, .module, "module", .{}),
        .alias => {},
    }
}

// 从第 from 个起加的照声明的先后排：名字的表是散列的，挨个走的次序每次启动都不一样（补全的先后跟着跳，2026-12-30）
fn declared_order(p: *Probe, from: usize) void {
    p.items.items[from..].sort_by(|x, y| => {
        if (x.decl.unit != y.decl.unit) return x.decl.unit < y.decl.unit;
        if (x.decl.begin != y.decl.begin) return x.decl.begin < y.decl.begin;
        return x.label.compare(y.label) < 0;
    });
}

fn probe_table(
    c: *Checker, m: *Checker, table: *const HashMap([]const u8, u32), only_pub: bool, no_imports: bool
) void {
    const from = c.w.opts.probe.!.items.items.len;
    var it = table.iter();
    while (it.next()) |e| {
        const s = &m.symbols.items[e.value];
        if (only_pub and !s.is_pub) continue;
        if (no_imports and s.is_import) continue;
        probe_symbol(m, e.key, s);
    }
    declared_order(c.w.opts.probe.!, from);
}

// 单独的名字：作用域里的局部（里层的先，lambda 里连外层函数的）→ 泛型绑定 → 所在类型里的常量和类型别名 → 这个模块的声明和 import →
// 同文件夹别的文件 pub 的、index.bsl 的 auto import、import x.* 带进来的（同 lookup 的先后）
pub fn probe_names(x: resolve.Ctx, b: ?*Body, types_only: bool, expected: ?*Type) void {
    const c = x.c;
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.types_only = types_only;
    probe_wants(c, expected);
    var scope = b;
    while (scope) |sb| { // lambda 的体：外层函数的局部变量也能写（经上下文捕获），一层层往外
        var i = sb.names.items.len;
        while (i > 0) {
            i -= 1;
            const l = sb.names.items[i].local;
            if (!l.hidden)
                probe_add(
                    c, sb.names.items[i].name, if (l.is_param or l.pasted_param) .param else .local, tname(c, l.ty),
                    l.span
                );
        }
        scope = sb.parent;
    }
    if (x.env) |env| {
        for *e in env.items {
            probe_add(
                c,
                e.key,
                if (e.value == .ty) .type else .constant,
                if (e.value == .ty) tname(c, e.value.ty) else "",
                .{}
            );
        }
    }
    var owner = x.owner;
    while (owner) |t| {
        const nd = t.named() ?? break;
        for *m in nd.members.items {
            probe_symbol(&c.w.mods[if (m.owner == checker.no_unit) c.unit else m.owner], m.name, m);
        }
        owner = nd.outer;
    }
    probe_table(c, c, &c.syms, false, false);
    for s in c.src().siblings.items { probe_table(c, &c.w.mods[s], &c.w.mods[s].syms, true, true); }
    // index.bsl 的 auto import：这个文件夹的和上面各层的（同 lookup；以前只看了自己这个模块的表，别的文件里补不出来）
    for idx in c.src().index_chain.items { probe_table(c, &c.w.mods[idx], &c.w.mods[idx].auto_syms, false, false); }
    for g in c.globs.items { probe_exports(c, g.unit); }
}

// 模块.探针：它 pub 的声明（pub import 转出的也在里面）
pub fn probe_module(c: *Checker, m: *Symbol, types_only: bool) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    if (types_only) p.types_only = true;
    probe_exports(c, m.unit);
}

// 模块 unit 导出的名字：pub import x.* 转出的也在里面
fn probe_exports(c: *Checker, unit: u32) void {
    var from: RawList(u32) = .{};
    defer from.deinit(c.w.a);
    lookup.exporting(c.w, unit, &from);
    for i in from.items { probe_table(c, &c.w.mods[i], &c.w.mods[i].syms, true, false); }
}

// std.core.math.num 的方法体头一句说只收哪种数（float(T)、unsigned(T)、integer(T)）：t 不是那种的不列
fn takes_number(d: *const ast.FnDecl, t: *const Type) bool {
    const code = d.body ?? return true;
    if (code.data != .block or code.data.block.stmts.len == 0) return true;
    const first = code.data.block.stmts[0];
    if (first.data != .call or first.data.call.callee.data != .ident) return true;
    const int = t.data == .int;
    return switch (first.data.call.callee.data.ident) {
        "float" => t.data == .float,
        "integer" => int,
        "unsigned" => int and !t.data.int.is_signed,
        else => true,
    };
}

// 内建类型的方法（calls.bsl 的 builtin_method 同样的来处）：字节的切片是 std.core.text.str 和 std.core.collections.slice 的，
// 别的切片、数组只有后者，数是 std.core.math.num 的；要是 pub 的函数，第一个参数是接收者
fn probe_builtin_methods(c: *Checker, t: *Type) void {
    const num = t.data == .int or t.data == .float or t.data == .decimal;
    const elem = switch (t.data) { .slice => |s| s.elem, .array => |x| x.elem, else => if (num) t else return };
    const bytes = !num and elem.data == .int and elem.data.int.bits == 8 and !elem.data.int.is_signed;
    const names = [_][]const u8{ "std.core.math.num", "std.core.text.str", "std.core.collections.slice" };
    for name, k in names, [0..) {
        if (num != (k == 0) or (k == 1 and !bytes)) continue;
        const m = ifaces.std_module(c.w, name) ?? continue;
        const from = c.w.opts.probe.!.items.items.len;
        var it = m.syms.iter();
        while (it.next()) |e| {
            const s = &m.symbols.items[e.value];
            if (s.kind != .fn_ or !s.is_pub or s.is_import) continue;
            const d = (s.decl ?? continue).data.fn_decl;
            if (d.params.len == 0) continue;
            const p = d.params[0].ty ?? continue;
            if (num != (p.data != .slice_type)) continue;
            if (num and !takes_number(d, t)) continue;
            probe_method(c, e.key, s);
        }
        declared_order(c.w.opts.probe.!, from);
    }
}

/// 列出函数 s，当方法写（x.name(…)）
pub fn probe_method(c: *Checker, name: []const u8, s: *const Symbol) void {
    probe_add(
        c, name, .method, if (s.func) |f| (if (f.ty) |ft| tname(c, ft) else "") else "", s.span, &.{},
        call_of(c, s, true)
    );
}

fn call_of(c: *Checker, s: *const Symbol, method: bool) ShownCall {
    const d = s.decl ?? return .{};
    if (d.data != .fn_decl or s.span.unit >= c.w.mods.len) return .{};
    return shown_call(c, s.span.unit, d.data.fn_decl, if (s.func) |f| f.ty else null, method);
}

/// .探针 只是个名字、多半是 t 的字段（query.many(Post, .{ .to = .探针 })）：列字段
pub fn probe_fields(c: *Checker, t: *Type) void {
    if (t.data != .struct_) return;
    const p = c.w.opts.probe.!;
    p.on_type = true;
    p.member = true;
    p.hit = true;
    for f in t.data.struct_.fields.items {
        probe_add(c, f.name, .field, tname(c, f.ty), c.at_unit(info_unit(t), f.span), f.also);
    }
}

// x.探针（on_type 为假：值的字段、变体、方法）、T.探针 / .探针（on_type：枚举的成员、没有载荷的变体、类型里的常量、所有方法）
pub fn probe_type(c: *Checker, t0: ?*Type, on_type: bool, base: ?ast.Span = null) void {
    const p = c.w.opts.probe.!;
    p.on_type = on_type;
    p.member = true;
    // 类型不知道（泛型的这个实例走不到这里、试查时算不出）：在现成的分析上探时等下一个实例，说不定那里知道
    if ((t0 == null or t0.data == .error_) and !p.stop_at_hit) return;
    p.hit = true;
    var t = t0 ?? return;
    if (on_type) { // .探针：?E、!T 上的落到里面
        if (t.data == .optional) t = t.data.optional;
        if (t.data == .error_union) t = t.data.error_union.payload;
    } else if (t.data == .optional) {
        p.through_optional = true;
        t = t.data.optional;
    } else if (t.data == .error_union and base != null) {
        p.through_error = base;
        t = t.data.error_union.payload;
    }
    if (t.data == .pointer and !t.data.pointer.many and !on_type) t = t.data.pointer.elem; // 经指针取字段：自动解引用
    const unit = info_unit(t);
    switch (t.data) {
        .enum_ => |et| {
            if (on_type or et.flags) { // @flags 的值上一位是一个 bool 字段
                for m in et.members.items {
                    probe_add(
                        c, m.name, if (on_type) .enum_member else .field, if (on_type) et.named.display else "bool",
                        c.at_unit(unit, m.span)
                    );
                }
            }
        },
        .union_ => |ut| {
            for v in ut.variants.items {
                if (!on_type or v.payload.data == .void_)
                    probe_add(
                        c, v.name, if (on_type) .enum_member else .field,
                        if (v.payload.data == .void_) "" else tname(c, v.payload), c.at_unit(unit, v.span), v.also
                    );
            }
        },
        .struct_ => |st| {
            if (!on_type) {
                for f in st.fields.items {
                    probe_add(c, f.name, .field, tname(c, f.ty), c.at_unit(unit, f.span), f.also);
                }
            }
        },
        .interface_ => |it| {
            for m in it.methods.items {
                probe_add(
                    c, m.name, .method, "", c.at_unit(m.owner_unit, m.decl.name_span), &.{},
                    shown_call(c, m.owner_unit, m.decl, null, true)
                );
            }
        },
        .slice => |sl| {
            if (!on_type) {
                probe_add(c, "len", .field, "usize", .{});
                probe_add(c, "ptr", .field, tname(c, c.w.types.pointer(sl.elem, sl.is_const, true, sl.zero_end)), .{});
            }
        },
        .array => if (!on_type) probe_add(c, "len", .field, "usize", .{}),
        else => {},
    }
    if (!on_type) probe_builtin_methods(c, t);
    const nd = t.named() ?? return;
    const from = p.items.items.len;
    var it = nd.methods.iter();
    while (it.next()) |e| {
        const f = e.value;
        if (on_type or ast.receives(f.decl, nd.display))
            probe_add(
                c, e.key, .method, if (f.func) |g| (if (g.ty) |ft| tname(c, ft) else "") else "",
                c.at_unit(nd.unit, f.decl.name_span), spelling.other_names(f.decl.attrs),
                shown_call(c, nd.unit, f.decl, if (f.func) |g| g.ty else null, !on_type)
            );
    }
    var gi = nd.generic_fns.iter();
    while (gi.next()) |e| {
        if (on_type or ast.receives(e.value, nd.display))
            probe_add(
                c, e.key, .method, "generic", c.at_unit(nd.unit, e.value.name_span),
                spelling.other_names(e.value.attrs), shown_call(c, nd.unit, e.value, null, !on_type)
            );
    }
    declared_order(p, from);
    if (on_type) {
        for *m in nd.members.items {
            probe_symbol(&c.w.mods[if (m.owner == checker.no_unit) c.unit else m.owner], m.name, m);
        }
    }
}

// 类型的位置上 T.探针：T 里面写着的类型
pub fn probe_inner_types(c: *Checker, t: *Type) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    p.types_only = true;
    const nd = t.named() ?? return;
    resolve.named_ready(c.w, t); // 还只是个对象的（正在查它自己的字段）：先把里面的声明登记上
    for *m in nd.members.items {
        if (m.state == .unresolved) _ = resolve.type_member(c.w, t, m.name); // 解析了才知道它是不是类型
        probe_symbol(&c.w.mods[if (m.owner == checker.no_unit) c.unit else m.owner], m.name, m);
    }
}

// 比标签的地方（v == .探针、switch 的分支 .探针 =>）：枚举的成员、联合的变体，带载荷的也在里面；except 里的不给（别的分支写了）
pub fn probe_tags(c: *Checker, t: *Type, except: []const []const u8) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    p.on_type = true;
    const unit = info_unit(t);
    if (t.data == .enum_) {
        for m in t.data.enum_.members.items {
            if (!except.contains(m.name)) probe_add(c, m.name, .enum_member, "", c.at_unit(unit, m.span), m.also);
        }
    } else if (t.data == .union_) {
        for v in t.data.union_.variants.items {
            const detail = if (v.payload.data == .void_) "" else tname(c, v.payload);
            if (!except.contains(v.name)) probe_add(c, v.name, .enum_member, detail, c.at_unit(unit, v.span), v.also);
        }
    }
}

// x.探针：t 自己没写、接口有默认实现的方法（在接口的默认实现里 Self 是 t，或者 where 约束了 t；同 ifaces.bsl 的 default_for）
pub fn probe_defaults(b: *Body, t0: *Type) void {
    const c = b.x.c;
    const t = if (t0.data == .pointer and !t0.data.pointer.many) t0.data.pointer.elem else t0;
    const add: Fn(*types.InterfaceInfo) void = |it| => {
        for *m in it.methods.items {
            if (m.decl.body != null)
                probe_add(
                    c, m.name, .method, "", c.at_unit(m.owner_unit, m.decl.name_span), &.{},
                    shown_call(c, m.owner_unit, m.decl, null, true)
                );
        }
    };
    if (b.x.iface) |it| { if (b.x.self_t == t) add(it); }
    for bd in b.x.bounds { if (bd.ty == t) add(bd.iface); }
}

// 字面量里的字段名：T{ .探针 = … }、.{ .探针 }（没写 = 的是简写：值是 .探针、名字空着）。结构体给还没写的字段，
// 联合给带载荷的变体，@flags 的枚举给成员；按位置写的（数组、向量、元组）不归这里：里面的 .探针 是期望的枚举的成员
pub fn probe_init(c: *Checker, t0: *Type, items: []const ast.InitItem) void {
    const p = c.w.opts.probe ?? return;
    if (p.hit) return;
    var mine = false;
    for it in items { mine = mine or init_name(it) == p.name; }
    if (!mine) return;
    var t = t0;
    while (true) {
        if (t.data == .optional) t = t.data.optional
        else if (t.data == .error_union) t = t.data.error_union.payload
        else break;
    }
    const unit = info_unit(t);
    switch (t.data) {
        .struct_ => |st| {
            if (st.shape == .tuple) return;
            p.hit = true;
            resolve.named_ready(c.w, t);
            for f in st.fields.items {
                var written = false;
                for it in items { written = written or init_name(it) == f.name; }
                if (!written) probe_add(c, f.name, .field, tname(c, f.ty), c.at_unit(unit, f.span), f.also);
            }
        },
        .union_ => |ut| {
            p.hit = true;
            for v in ut.variants.items {
                if (v.payload.data != .void_)
                    probe_add(c, v.name, .field, tname(c, v.payload), c.at_unit(unit, v.span));
            }
        },
        .enum_ => |et| {
            if (!et.flags) return;
            p.hit = true;
            for m in et.members.items { probe_add(c, m.name, .field, "bool", c.at_unit(unit, m.span)); }
        },
        else => return,
    }
    p.member = true;
}

// error.探针：程序里写着的错误名（错误不用声明，哪里写过 error.x 就有 x；按名字排）。照各个文件现在的语法树找——
// World.error_names 只增不减，在同一份分析上边打字边重查时，打到一半的名字（error.M、error.Mi……）都留在里面
pub fn probe_errors(c: *Checker) void {
    const p = c.w.opts.probe.!;
    p.hit = true;
    p.member = true;
    var tmp = mem.Arena.init(c.w.prog.arena.backing); // 整个程序的节点走一遍：不占分析的区
    defer tmp.deinit();
    const a = tmp.allocator();
    var names = RawList([]const u8){};
    defer names.deinit(a);
    var seen: Set([]const u8) = .{};
    defer seen.deinit(a);
    var nodes = RawList(*ast.Node){};
    defer nodes.deinit(a);
    for *u, i in c.w.prog.units.items, [0..) {
        if (u.text.index_of("error.") == null) continue;
        for d in u.module.decls {
            nodes.clear();
            ast.walk(a, d, &nodes);
            for n in nodes.items {
                if (n.data != .error_lit) continue;
                if (p.at) |at| if (p.unit == i as u32 and n.span.begin <= at and at <= n.span.end) continue;
                if (seen.put(a, n.data.error_lit)) names.push(a, n.data.error_lit);
            }
        }
    }
    names.items.sort_by(|x, y| => mem.less(x.*, y.*));
    for n in names.items { probe_add(c, n, .enum_member, "error", .{}); }
}

// 字面量里这一项写的名字：.x = … 的 x，简写 .x 的 x；按位置写的、..x 是空的
fn init_name(it: ast.InitItem) []const u8 {
    if (it.spread) return "";
    if (it.name.len != 0) return it.name;
    return if (it.value.data == .enum_lit) it.value.data.enum_lit else "";
}

import std.core.collections.{HashMap};
import .checker;
import .resolve;
import .instances;
import .lookup;
import .spelling;
import .reach;

// ---------------------------------------------------------------- 没人用到的类型成员

// 类型里的 const / var 用到才解析（resolve.bsl 的 register_member_vars）：没人用的（pub const Params = InitializeParams;、
// pub const field_decl: i32 = 6;）声明处没有着色、悬停。LSP 时打开的包的模块里的类型（连套着的）都解析一遍，报的错丢掉
pub fn resolve_unused_members(m: *Checker) void {
    if (m.src().lazy) return; // 依赖包里的不管（只看打开的这个包）
    for *s in m.symbols.items {
        if (s.kind != .type) continue;
        if (s.ty) |t| members_of(m, t, 0);
    }
}

fn members_of(m: *Checker, t: *Type, depth: u32) void {
    if (depth > 8) return;
    const nd = t.named() ?? return;
    for *ms in nd.members.items {
        if (ms.owner != m.unit) continue;
        // 按类型的成员解析（套着的 struct 成了类型、泛型实例里带着实例的绑定）；当模块的全局量解析会把它标成做完了的全局量，之后再也不当类型
        if (ms.state == .unresolved) _ = resolve.type_member(m.w, t, ms.name);
        if (ms.kind == .type) {
            if (ms.ty) |inner| members_of(m, inner, depth + 1);
        }
    }
}

// ---------------------------------------------------------------- 没人实例化的泛型

// 泛型的体只在实例里查：没人用的泛型、泛型类型里没人调的方法从来没查过，跳转、悬停、着色都没有。LSP 时给它们造占位的实例：
// 编译期的整数给 1、布尔给 false、枚举给第一个成员、字符串给空的，别的类型给它的 undefined 常量。
// 照 rust-analyzer 拿占位类型查泛型体的做法；不同的是 basalt 的泛型不写约束，
// 占位的类型参数（显示成参数名 K、V）只能猜它的样子：泛型函数各造两份——没有字段的结构体（#type_kind(T) == .struct_ 那一支、存取拷贝）
// 和数（#bits(T)、比较、算术那一支），索引取两份的并集。用到猜不中的地方必然报错，这些实例里报的错只留跟类型参数无关的（guesses.bsl）

// 占位的类型参数的样子
const Shape = enum { struct_, number };
const both_shapes = [_]Shape{ .struct_, .number };

fn placeholder_type(c: *Checker, name: []const u8, shape: Shape) *Type {
    c.placeholders += 1;
    c.w.guess_names.put(c.al(), name);
    const full = fmt.alloc_print(c.al(), $"{c.src().prefix}.<{name}#{c.placeholders}>");
    if (shape == .number) return c.w.types.make_distinct(c.w.types.int_t(64, true, false), full, name);
    const t = c.w.types.new_struct();
    const nd = t.named().!;
    nd.name = full;
    nd.display = name;
    nd.unit = c.unit;
    nd.state = .resolved;
    return t;
}

// 占位实例里算不出来的类型实参（Block(F, A, #return_type(F))，F 是占位的）拿它顶上，整个程序共用一个：
// 造得出实例，别的参数定下来的字段、方法就补得出、点得动。原来有一个算不出就整个是错误的类型
pub fn unknown_type(c: *Checker) *Type {
    if (c.w.unknown_t) |t| return t;
    const t = placeholder_type(c, "?", .struct_);
    c.w.unknown_t = t;
    return t;
}

// 一个编译期参数的占位绑定；给不出的是 null
fn placeholder_value(x: resolve.Ctx, p: ast.Param, shape: Shape) ?hir.Value {
    if (module.is_type_kw(p.ty)) return .{ .ty = placeholder_type(x.c, p.name, shape) };
    if (!p.is_comptime) return null;
    if (module.has_infer(p.ty) and !infer_bound(x, p.ty)) return null; // comptime s: $S：S 先绑好了才给
    const t = resolve.resolve_type(x, p.ty);
    return switch (t.data) {
        .int => .{ .int = .{ .v = 1, .ty = t } },
        .bool_ => .{ .bool_ = false },
        .enum_ => |en| if (en.members.items.len > 0) hir.Value{ .int = .{
            .v = en.members.items[0].value as i128,
            .ty = t
        } }
            else undef_value(x, t), // comptime order: Order：给第一个成员；一个都没有（占位的类型的 Field(P)）也要认得这个名字
        .slice => |sl| if (sl.elem.data == .int) hir.Value{ .str = .{ .text = "" } } else undef_value(x, t),
        else => undef_value(x, t),
    };
}

// 类型写法里的推断变量（$S）都绑上了
fn infer_bound(x: resolve.Ctx, n0: ?*ast.Node) bool {
    var vars: RawList([]const u8) = .{};
    defer vars.deinit(x.c.al());
    generic_calls.infer_vars(n0, &vars, x.c.al());
    for v in vars.items {
        if (lookup.bound(x, v) == null) return false;
    }
    return true;
}

// 别的类型（comptime tree: Tree 这种结构体）：这个类型的 undefined 常量，体里用到它的地方照常查、登记（算不出的报错丢掉）。
// 类型算不出来的（comptime which: RelName(Sch, P)，Sch 是占位的）也给——类型是错误的：名字总得认得，不然签名和体里写到它的地方
// 都是“没有这个名字”，不着色、点不动
fn undef_value(x: resolve.Ctx, t: *Type) ?hir.Value {
    const e = mem.create(x.c.al(), hir.Expr);
    e.* = .{ .ty = t, .span = .{}, .data = .undef };
    return .{ .expr = e };
}

// 泛型函数的两份占位实例（结构体样子的、数样子的类型参数）
fn placeholder_fn(m: *Checker, f: *ast.FnDecl, owner: ?*Type, through: ?generic_calls.ByIface = null) void {
    placeholder_fn_as(m, f, owner, .struct_, through);
    placeholder_fn_as(m, f, owner, .number, through);
}

fn placeholder_fn_as(
    m: *Checker, f: *ast.FnDecl, owner: ?*Type, shape: Shape, through: ?generic_calls.ByIface
) void {
    const a = m.al();
    const env = mem.create(a, hir.Env);
    env.* = .{};
    if (owner != null) {
        if (owner.named().!.env) |te| {
            env.add(a, te);
        }
    }
    if (through) |i| if (i.it.env) |e| env.add(a, e);
    const x = generic_calls.in_iface(resolve.Ctx{ .c = m, .owner, .env }, through);
    for p in f.params { // 先是类型参数（T: type）；comptime 的值参数等推断变量都有了再造（comptime s: $S 要先有 S）
        if (!module.is_type_kw(p.ty)) continue;
        if (placeholder_value(x, p, shape)) |v| env.put(a, p.name, v);
    }
    var vars: RawList([]const u8) = .{};
    defer vars.deinit(a);
    for p in f.params { generic_calls.infer_vars(p.ty, &vars, a); }
    var ints: RawList([]const u8) = .{}; // 写在整数位置上的（#Vector($N, $T) 的 N、[$N]T 的 N）：给整数，不给类型
    var nums: RawList([]const u8) = .{}; // 向量、矩阵的元素（#Vector($N, $T) 的 T）：空结构体当不了元素，给显示成 T 的 distinct f32
    defer ints.deinit(a);
    defer nums.deinit(a);
    for p in f.params { value_vars(m, p.ty, &ints, &nums, a); }
    for v in vars.items {
        if (env.contains(v) or ints.items.contains(v)) continue;
        if (nums.items.contains(v)) {
            m.placeholders += 1;
            m.w.guess_names.put(a, v);
            env.put(a, v, .{ .ty = m.w.types.make_distinct(
                m.w.types.f32_t(), fmt.alloc_print(a, $"{m.src().prefix}.<{v}#{m.placeholders}>"), v
            ) });
        } else {
            env.put(a, v, .{ .ty = placeholder_type(m, v, shape) });
        }
    }
    for v in ints.items {
        if (!env.contains(v)) env.put(a, v, .{ .int = .{ .v = 1, .ty = m.w.types.usize_t() } });
    }
    for p in f.params {
        if (!p.is_comptime or module.is_type_kw(p.ty)) continue;
        if (placeholder_value(x, p, shape)) |v| env.put(a, p.name, v);
    }
    const fp: u64 = #int_from_ptr(f);
    const op: u64 = if (owner != null) #int_from_ptr(owner) else 0;
    const key = fmt.alloc_print(a, $"{fp}/{op}{types.placeholder_mark} {#tag_name(shape)}>");
    if (m.fn_instances.contains(key)) return;
    if (shape == .struct_) { // where C: Conn 的两边：只为登记（着色、跳转），报的错丢掉
        const mark = m.w.mark();
        for wi in f.where {
            _ = resolve.resolve_type(x, wi.subject);
            _ = resolve.resolve_type(x, wi.iface);
        }
        m.w.rewind(mark);
    }
    const func = resolve.new_function(x, f, owner, true);
    if (through) |i| ifaces.is_default(a, func, i.it, i.t);
    func.symbol = fmt.alloc_print(a, $"{func.symbol}{types.placeholder_mark} {#tag_name(shape)}>");
    func.placeholder = true;
    m.fn_instances.put(a, key, func);
    resolve.resolve_signature(m.w, func);
}

// 类型构造器、类型函数的参数（按名字在这个模块里找，import 进来的跟过去）；找不到是空的
fn made_params(m: *Checker, callee: *ast.Node) []ast.Param {
    if (callee.data != .ident) return &.{};
    const i = m.syms.get(callee.data.ident) ?? return &.{};
    var s = &m.symbols.items[i];
    if (s.kind == .alias) {
        if (s.unit >= m.w.mods.len) return &.{};
        const o = &m.w.mods[s.unit];
        s = &o.symbols.items[o.syms.get(s.member) ?? return &.{}];
    }
    const d = s.decl ?? return &.{};
    return switch (d.data) {
        .fn_decl => |f| f.params,
        .var_decl => |v| v.params,
        else => &.{},
    };
}

// 类型模式里的推断变量按位置分：整数位置上的（#Vector($N, $T) 的 N、#Matrix($R, $C, $T) 的 R、C、[$N]T 的 N）进 ints，
// 向量、矩阵的元素（那个 T）进 nums
fn value_vars(
    m: *Checker, n0: ?*ast.Node, ints: *RawList([]const u8), nums: *RawList([]const u8), a: mem.Allocator
) void {
    const n = n0 ?? return;
    switch (n.data) {
        .builtin_call => |c| {
            const dims: usize = if (c.name == "Vector") 1 else if (c.name == "Matrix") 2 else 0;
            for x, i in c.args, [0..) {
                if (dims != 0 and x.data == .infer_type) {
                    if (i < dims) ints.push(a, x.data.infer_type) else nums.push(a, x.data.infer_type);
                } else {
                    value_vars(m, x, ints, nums, a);
                }
            }
        },
        .array_type => |x| {
            if (x.len.data == .infer_type) ints.push(a, x.len.data.infer_type);
            value_vars(m, x.elem, ints, nums, a);
        },
        .ptr_type => |p| value_vars(m, p.elem, ints, nums, a),
        .slice_type => |sl| value_vars(m, sl.elem, ints, nums, a),
        .optional_type, .error_union_type => |e| value_vars(m, e, ints, nums, a),
        .call => |c| {
            const ps = made_params(m, c.callee); // Mat($R, $C)：R、C 是个数
            for x, i in c.args, [0..) {
                const count = i < ps.len and x.data == .infer_type and !module.is_type_kw(ps[i].ty);
                if (count) ints.push(a, x.data.infer_type) else value_vars(m, x, ints, nums, a);
            }
        },
        else => {},
    }
}

// 类型函数的占位实例返回的类型（exprs.bsl 的 return struct { … }）：方法都定下签名
pub fn force_type_members(w: *checker.World, t: *Type) void {
    var seen: Set(u64) = .{};
    defer seen.deinit(w.a);
    force_members(w, t, &seen);
    _ = placeholder_generics(w, t, 0);
}

// 类型上的泛型方法（pub fn sum(self, f: Fn(E) $R)、pub fn rows(…, Row: type)）各造占位实例，套着的类型（Adapter 里的 Ops）也一样
// 造了新的是 true（都造过了是 false：调用的人别当成还有活）
fn placeholder_generics(w: *checker.World, t: *Type, depth: u32) bool {
    if (depth > 8) return false;
    const nd = t.named() ?? return false;
    if (nd.unit >= w.mods.len) return false;
    const m = &w.mods[nd.unit];
    var made = false;
    var gs = generic_decls(nd, m.al());
    defer gs.deinit(m.al());
    for f in gs.items {
        if (f.body == null or !m.placeholder_done.put(m.al(), #int_from_ptr(f))) continue;
        placeholder_fn(m, f, t);
        made = true;
    }
    for mb in nd.members.items {
        if (mb.kind != .type) continue;
        const inner = mb.ty ?? continue;
        const ind = inner.named() ?? continue;
        if (ind.outer == t and placeholder_generics(w, inner, depth + 1)) made = true;
    }
    return made;
}

// 类型上要等实参的方法和运算符
fn generic_decls(nd: *types.Named, a: mem.Allocator) RawList(*ast.FnDecl) {
    var out: RawList(*ast.FnDecl) = .{};
    var it = nd.generic_fns.iter();
    while (it.next()) |e| out.push(a, e.value);
    for f in nd.generic_ops.items { out.push(a, f); }
    return out;
}

// 占位的类型实例：方法都定下签名（之后查体），套着的类型（它的方法）也一样
fn force_members(w: *checker.World, t: *Type, seen: *Set(u64)) void {
    if (!seen.put(w.a, #int_from_ptr(t))) return;
    const nd = t.named() ?? return;
    var names = List([]const u8).init(w.a);
    var it = nd.methods.iter();
    while (it.next()) |e| names.push(e.key);
    for n in names.items {
        const f = resolve.method_of(w, t, n) ?? continue;
        // 头一次是在试查里造出来的方法只标了“等用到了再查”（body.drop_trial）、没排着：没人真调它的话体就一直不查，
        // 里面的名字没有颜色（Set(K).iter：别处编译期走不到的那支里遍历过一次集合）。这里就是要查：排上
        if (f.body_pending and !w.mods[f.unit].src().lazy) reach.want(w, f);
    }
    names.clear();
    for mb in nd.members.items { names.push(mb.name); }
    for n in names.items {
        const s = resolve.type_member(w, t, n) ?? continue;
        if (s.kind != .type) continue;
        const inner = s.ty ?? continue;
        const ind = inner.named() ?? continue;
        if (ind.outer == t) force_members(w, inner, seen);
    }
    names.deinit();
}

/// 接口的一个实现（按结构满足）：接口的名字、类型的名字各声明在哪
pub const Impl = struct { iface: Span, ty: Span };
/// 接口里的一个方法在某个类型里的实现：两个方法名各声明在哪
pub const ImplMethod = struct { want: Span, have: Span, used: bool }; // used：这个类型真当这个接口用过

/// at 处把 ty（名字声明的地方）当接口用；接口是它全名的散列
pub const ImplUse = struct { at: Span, iface: u64, ty: Span };

/// 类型 t 在 at 处当接口 it 用了
pub fn index_impl_use(c: *Checker, at: Span, t: *Type, it: *Type) void {
    const ix = c.w.opts.index ?? return;
    const n = t.named() ?? return;
    if (n.name_span.end <= n.name_span.begin or it.data != .interface_) return;
    if (ix.skips(at.unit)) return; // 标准库里面的转换不管
    ix.impl_uses.push(ix.heap, .{ .at, .iface = #hash(it.data.interface_.name), .ty = c.at_unit(n.unit, n.name_span) });
}

// 一个接口和它的名字声明在哪
const IfaceAt = struct { it: *types.InterfaceInfo, at: Span };

// 类型有没有接口要的每个方法的名字（不解析签名）：对不上的不用真查
fn has_names(nd: *const types.Named, it: *const types.InterfaceInfo) bool {
    for meth in it.methods.items {
        if (meth.decl.body != null) continue; // 有默认实现的可以不写
        const found = if (meth.name.starts_with("operator")) nd.ops.contains(meth.name)
            else nd.methods.contains(meth.name);
        if (!found) return false;
    }
    return true;
}

// LSP 的“转到实现”：按结构满足接口的类型记下来（全部查完以后叫；重叫一遍是重算）。接口是程序里解析过的、至少要一个方法的
// （全是默认实现的谁都满足，不列）；类型是打开的这个包里声明的和它们的泛型实例。先只比方法的名字，对得上的才真查签名——
// 不然每个类型的每个方法都要定一遍签名
pub fn index_impls(w: *checker.World) void {
    const ix = w.opts.index ?? return;
    ix.impls.clear();
    ix.impl_methods.clear();
    var wanted: RawList(IfaceAt) = .{};
    defer wanted.deinit(w.a);
    for *m, unit in w.mods, [0..) {
        for *s in m.symbols.items {
            if (s.kind != .type or s.state != .done) continue;
            const t = s.ty ?? continue;
            if (t.data != .interface_) continue;
            const it = t.data.interface_;
            if (it.env != null) continue; // 绑了关联类型的（Iterator(.{ .Item = u32 })）是原接口的一份
            var needs = false;
            for meth in it.methods.items { needs = needs or meth.decl.body == null; }
            // 名字声明的位置（引用都指着它）：const Shape = interface { … } 的 Shape
            const d = s.decl ?? continue;
            if (d.data != .var_decl) continue;
            if (needs) wanted.push(w.a, .{ .it, .at = m.at_unit(unit as u32, d.data.var_decl.name_span) });
        }
    }
    if (wanted.items.len == 0) return;
    var used: Set(u64) = .{}; // 真当接口用过的（接口，类型）
    defer used.deinit(w.a);
    for f, k in wanted.items, [0..) {
        const name = #hash(f.it.name);
        for x in ix.impl_uses.items {
            if (x.iface == name) used.put(w.a, (k as u64) << 48 | (x.ty.unit as u64) << 32 | x.ty.begin as u64);
        }
    }
    var seen: Set(u64) = .{}; // 记过的（接口，类型）：泛型的几个实例是同一个声明
    defer seen.deinit(w.a);
    for *m in w.mods {
        if (m.src().lazy) continue; // 依赖包里的类型不管（只看打开的这个包）
        var b = body.Body{ .x = .{ .c = m } };
        var owners = List(*Type).init(w.a);
        defer owners.deinit();
        owners.append_slice(m.made_types.items);
        for *s in m.symbols.items {
            if (s.kind == .type and s.state == .done) {
                if (s.ty) |t| owners.push(t);
            }
        }
        for t in owners.items {
            const nd = t.named() ?? continue;
            if (t.data == .interface_ or nd.name_span.end <= nd.name_span.begin) continue;
            const ty_at = m.at_unit(nd.unit, nd.name_span);
            for f, k in wanted.items, [0..) {
                if (!has_names(nd, f.it)) continue;
                const key = (k as u64) << 48 | (ty_at.unit as u64) << 32 | ty_at.begin as u64;
                if (seen.contains(key)) continue;
                if (ifaces.satisfies(&b, t, f.it) != null) continue;
                seen.put(w.a, key);
                ix.impls.push(ix.heap, .{ .iface = f.at, .ty = ty_at });
                for meth in f.it.methods.items {
                    const g = resolve.method_of(w, t, meth.name) ?? continue;
                    ix.impl_methods.push(ix.heap, .{
                        .want = m.at_unit(meth.owner_unit, meth.decl.name_span),
                        .have = m.at_unit(g.unit, g.decl.name_span),
                        .used = used.contains(key)
                    });
                }
            }
        }
    }
}

// 这个模块里没人实例化的泛型造一份占位的实例；造了的是 true（要再查一轮体）
pub fn instantiate_unused(m: *Checker) bool {
    if (m.src().lazy) return false; // 依赖包里的不管（只看打开的这个包）
    const a = m.al();
    var made: Set(u64) = .{}; // 已经有实例的泛型（声明的地址）
    defer made.deinit(a);
    var ti = m.instances.iter();
    while (ti.next()) |e| {
        if (e.value.named()) |nd| {
            if (nd.ctor) |v| _ = made.put(a, #int_from_ptr(v));
        }
    }
    var fi = m.fn_instances.iter();
    while (fi.next()) |e| { // 体真查过的才算（LSP 试查时造的实例回退了，体没查：照样造占位实例）
        if (e.value.body != null) _ = made.put(a, #int_from_ptr(e.value.decl));
    }
    var any = false;
    var seen: Set(u64) = .{};
    defer seen.deinit(a);
    for n in m.src().module.decls {
        switch (n.data) {
            .var_decl => |v| {
                const val = v.value ?? continue;
                if (v.params.len == 0 or v.is_test or val.data != .container_type) continue;
                if (!m.placeholder_done.put(a, #int_from_ptr(v))) continue;
                any = true;
                if (made.contains(#int_from_ptr(v))) { // 有实例：方法都在一个实例上定下来（没人调的也查）
                    for t in m.made_types.items {
                        const nd = t.named() ?? continue;
                        if (nd.ctor == v) {
                            force_members(m.w, t, &seen);
                            break;
                        }
                    }
                    continue;
                }
                for shape in both_shapes { // 同泛型函数：两种样子的类型参数各造一份（(1 as T) << bit 这种要数样子的）
                    var given: RawList(hir.Value) = .{};
                    var ok = true;
                    var has_type_param = false;
                    const env = mem.create(a, hir.Env); // 前面的参数造好的占位值：后面参数的类型能用（edges: []const Edge(S, E)）
                    env.* = .{};
                    for p in v.params {
                        has_type_param = has_type_param or module.is_type_kw(p.ty);
                        var q = p;
                        q.is_comptime = true; // 类型构造器的参数（Bits(T: type, bit: u8) 的 bit）本来就是编译期的，不写 comptime
                        const b = placeholder_value(.{ .c = m, .env = env }, q, shape);
                        if (b) |bv| env.put(a, p.name, bv);
                        if (b == null) {
                            ok = p.value != null; // 给不出的有默认值：它和后面的都用默认值
                            break;
                        }
                        given.push(a, b);
                    }
                    if (ok) {
                        const t = instances.type_instance(m, v, &given, m.at(v.name_span));
                        if (t.named() != null) force_members(m.w, t, &seen);
                    }
                    given.deinit(a);
                    if (!has_type_param) break; // 没有类型参数的（RawList(comptime n)）造一份就够
                }
            },
            .fn_decl => |f| {
                if (f.is_test or f.body == null or !module.is_generic_fn(f)) continue;
                if (made.contains(#int_from_ptr(f))) { // 有实例的类型函数（Signal(T)）：返回的类型的方法都在一个实例上定下来，没人调的也查
                    const t = made_by(m, f) ?? continue;
                    if (!m.placeholder_done.put(a, #int_from_ptr(f))) continue;
                    force_type_members(m.w, t);
                    any = true;
                    continue;
                }
                if (!m.placeholder_done.put(a, #int_from_ptr(f))) continue;
                placeholder_fn(m, f, null); // 类型函数（返回 type 的）也造：只查体记索引，不跑它
                any = true;
            },
            else => {},
        }
    }
    // 泛型的方法（pub fn map(self, f: Fn(T) $R)）：挂在一个实例（或者普通的类型）上造一份
    var owners = List(*Type).init(a);
    defer owners.deinit();
    owners.append_slice(m.made_types.items);
    for *s in m.symbols.items {
        if (s.kind == .type and s.state == .done) {
            if (s.ty) |t| owners.push(t);
        }
    }
    // 接口的默认实现：哪个类型都没用到的按 Self = 接口本身展开一份（同 inline 的默认实现经接口值调时的做法）
    var b = body.Body{ .x = .{ .c = m } };
    for *s in m.symbols.items {
        if (s.kind != .type) continue;
        const t = s.ty ?? continue;
        if (t.data != .interface_) continue;
        const it = t.data.interface_;
        for im, slot in it.methods.items, [0..) {
            if (im.owner_unit != m.unit or im.decl.body == null) continue;
            if (!m.placeholder_done.put(a, #int_from_ptr(im.decl))) continue;
            if (module.is_generic_fn(im.decl)) {
                if (made.contains(#int_from_ptr(im.decl))) continue;
                placeholder_fn(m, im.decl, null, .{ .it, .t });
                any = true;
                continue;
            }
            if (default_made(m, im.decl)) continue;
            _ = ifaces.iface_default(&b, it, slot, t);
            any = true;
        }
    }
    for t in owners.items {
        const nd = t.named() ?? continue;
        // 方法的声明在类型所在的模块里（别的模块造的实例：mysql 包里的 Adapter(mysql.Conn, …)，方法在 query 包）：用那个模块的检查器，
        // 位置才对得上（用这个模块的会按这个文件的文本切位置，越界）
        if (nd.unit >= m.w.mods.len) continue;
        const om = &m.w.mods[nd.unit];
        var gs = generic_decls(nd, om.al());
        defer gs.deinit(om.al());
        for f in gs.items {
            if (f.body == null or made.contains(#int_from_ptr(f))) continue;
            if (!om.placeholder_done.put(om.al(), #int_from_ptr(f))) continue;
            placeholder_fn(om, f, t);
            any = true;
        }
        for mb in nd.members.items { // 套着的类型（struct 里的 Ops）的泛型方法
            if (mb.kind != .type) continue;
            const inner = mb.ty ?? continue;
            const ind = inner.named() ?? continue;
            // 真造了新的才算（原来每轮都算：Adapter 里套着 Ops 的包，占位的几轮永远停不下来，LSP 卡死、内存涨到几十 GB）
            if (ind.outer == t
                    and (ind.generic_fns.len() > 0 or ind.generic_ops.items.len > 0)
                    and placeholder_generics(m.w, inner, 1))
                any = true;
        }
    }
    return any;
}

// 类型函数的一个实例造出来的类型；不是类型函数、返回的是别处的类型时是 null
fn made_by(m: *Checker, f: *ast.FnDecl) ?*Type {
    var it = m.fn_instances.iter();
    while (it.next()) |e| {
        if (e.value.decl != f) continue;
        if (e.value.type_made) |t| { if (t == e.value.type_result) return t; }
    }
    return null;
}

// 接口的这个默认实现展开过没有（ifaces.bsl 的 iface_default 按“声明/类型”记在 defaults 里）
fn default_made(m: *Checker, decl: *ast.FnDecl) bool {
    const prefix = fmt.alloc_print(m.al(), $"{#int_from_ptr(decl) as u64}/");
    var it = m.defaults.iter();
    while (it.next()) |e| {
        if (e.key.starts_with(prefix)) return true;
    }
    return false;
}

import .generic_calls;
import .module;
