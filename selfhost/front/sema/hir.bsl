//*
HIR：检查的产物、生成 IR 的输入——函数和全局变量、局部变量、表达式和语句（一个标签联合一种节点）、编译期的值（`Value`，
不借表达式节点）、泛型实例的绑定（和接口默认实现的 Self 一样直接放在函数上，不另开旁表）。
*//

import std.core.atomic.{Order};
import std.core.collections.{RawList};
import basalt.syntax.ast;
import std.core.math;
import std.core.mem;

// 编译期的值：泛型的实参、数组的长度、类型的别名……整数按 128 位存（标签、长度、实参都够），ty 是它落到的类型（没落地的是 untyped_int）
pub const Value = union(enum) {
    int: Int,
    bool_: bool,
    str: Str,
    ty: *Type,
    // 别的编译期常量（结构体、数组、浮点……：schema.Infer(user_schema)）；实例按它渲染出的键分
    expr: *Expr,
};

// 编译期的字符串实参：at 是字面量写在哪（#compile_error_at 报在调用处的那个字符串里）
pub const Str = struct { text: []const u8, at: Span = .{} };

pub const Int = struct {
    v: i128,
    ty: *Type,
};

// 泛型实例的绑定：参数名 → 实参（类型参数是 .ty）
// 多半只有一两项、造得极多（每次调泛型函数都先造一份再看有没有这个实例）：小数组挨个比，不用哈希表
pub const Env = struct {
    items: []Binding = &.{},
    room: []Binding = &.{},

    pub const Binding = struct { key: []const u8, value: Value };

    pub fn get(self: *const Env, name: []const u8) ?Value {
        return (self.get_ptr(name) ?? return null).*;
    }

    pub fn get_ptr(self: *const Env, name: []const u8) ?*Value {
        for *x in self.items { if (x.key == name) return &x.value; }
        return null;
    }

    pub fn contains(self: *const Env, name: []const u8) bool {
        for *x in self.items { if (x.key == name) return true; }
        return false;
    }

    pub fn put(self: *Env, a: mem.Allocator, name: []const u8, v: Value) void {
        for *x in self.items {
            if (x.key != name) continue;
            x.value = v;
            return;
        }
        const n = self.items.len;
        if (n == self.room.len) {
            const more = mem.alloc(a, Binding, if (n == 0) 2 else n * 2);
            for x, i in self.items, [0..) { more[i] = x; }
            mem.free(a, self.room);
            self.room = more;
        }
        self.room[n] = .{ .key = name, .value = v };
        self.items = self.room[0 .. n + 1];
    }

    /// 把 other 的都放进来
    pub fn add(self: *Env, a: mem.Allocator, other: *const Env) void {
        for *x in other.items { self.put(a, x.key, x.value); }
    }
};

// 函数在哪个模块里生成：泛型实例可能不在它源码所在的模块（Function.home）
pub fn emit_unit(f: *const Function) u32 {
    return f.home ?? f.unit;
}

// 签名里有只在编译期有的类型（类型、放着类型 / 枚举字面量的结构体）：只在编译期调（query.one(Company, .{ .from = .company_id })），不生成
pub fn compile_time_sig(f: *const Function) bool {
    if (f.decl.is_comptime) return true; // comptime fn
    const t = f.ty ?? return false;
    if (t.data != .function) return false;
    if (comptime_only(t.data.function.ret)) return true;
    for p in t.data.function.params {
        if (comptime_only(p)) return true;
    }
    return false;
}

/// 几个线程一起跑的 lambda 里用到的外面那个函数的参数（一个分配器）
pub const ParamUse = struct { l: *Local, at: Span };
/// lambda 里用到的外面一个结构体的字段
pub const FieldUse = struct { t: *Type, index: u32, at: Span };
/// 几个线程一起跑的函数 f（regions.bsl 的 S121）：given 是外面交给它的第几个参数（空着是看 lambda 抓进来的）；深过 outside 的
/// 局部变量是循环里每一轮自己的
pub const AtOnce = struct { f: *const Function, given: ?u32 = null, at: Span = .{}, outside: u32 = 0xffff_ffff };
// x.f += 调用(x)：右边改了 x.f 的话那次改动会丢（lost_writes.bsl）
pub const StaleAdd = struct { lhs: *Expr, rhs: *Expr };

pub const Function = struct {
    decl: *ast.FnDecl,
    owner: ?*Type = null, // 方法：所属的类型
    display: []const u8, // 报错里的名字：Vec2.len
    symbol: []const u8, // 符号名：geo.Vec2.len（extern / export 的是写的名字）
    unit: u32, // 在哪个模块的检查器里查（源码在哪：调试信息、报错、文档注释都按它）
    // 在哪个模块里生成（null 是 unit）：泛型实例归到类型参数所在的模块（resolve.instance_home，用户 2026-12-14 定）
    home: ?u32 = null,
    ty: ?*Type = null, // 签名（function）；泛型类型实例的方法用到时才定
    env: ?*Env = null, // 泛型类型实例的方法：实例的绑定
    self_t: ?*Type = null, // 接口默认实现的实例：Self 是具体的类型
    iface: ?*InterfaceInfo = null, // 接口默认实现的实例：哪个接口（关联类型按它查）
    bounds: []const Bound = &.{}, // 泛型实例：where 约束的接口（T 自己没有的方法用接口的默认实现）
    udas: []*Expr = &.{}, // 库定义的属性的值（#attr / #attrs 读）
    outer_fields: RawList(FieldUse) = .{}, // lambda：里面拿外面哪些字段的分配器要过内存（regions.bsl 的 S121）
    is_extern: bool = false,
    is_export: bool = false,
    variadic: bool = false,
    sig_pending: bool = false, // 签名还没定，用到时定（method_of）：泛型类型实例的方法、别的类型解析到一半时排队的
    comptime_only: bool = false, // 收插值字符串、每次贴时定的回调：只能贴进调用处，自己不生成
    pruned: bool = false, // 体里有编译期就知道走不到、没查的代码（别的平台的那支）：错误种类随目标变，S117 不报
    inline_always: bool = false,
    // 属性：@inline(.never)、@cold / @hot、@section、@target 的特性（"+avx2,+fma"）、@float_mode
    inline_never: bool = false,
    cold: bool = false,
    unchecked: bool = false, // @unchecked：release 档里 .! 和除以 0 也不查（同 C）
    hot: bool = false,
    kernel: ?[3]u32 = null, // @kernel(x, y, z)：GPU 的入口和工作组的大小（syntax.md 第 19.2 节）
    on_gpu: bool = false, // 宿主 import 的计算核包里的入口：只登记，体不查、不能直接调
    stage: u8 = 0, // @vertex（1）/ @fragment（2）：图形着色器的入口（参数是顶点输入 / 插值来的输入，位置按先后；syntax.md 第 19.2 节）
    naked: bool = false, // @naked：没有序言、尾声，体里只有 #asm（syntax.md 第 19.3 节：异常的跳板、按特殊约定返回的运行时函数）
    section: []const u8 = "",
    wasm_module: []const u8 = "", // @wasm_import("模块", "名字")：extern fn 是 wasm 的导入（WASI 的 wasi_snapshot_preview1），不是模块 env 里的
    wasm_name: []const u8 = "",
    target_features: []const u8 = "",
    fast_math: ?bool = null,
    // @target(.{ "avx512f", "avx2,fma" })：每个版本要的 CPU 特性；版本是各自查体的函数（fn 本身成了分派，没有体）
    version_checks: [][]const []const u8 = &.{},
    versions: RawList(*Function) = .{},
    version_of: ?*Function = null,
    params: []*Local = &.{}, // 运行时的参数（编译期的在实例的绑定里）
    defaults: []?*Expr = &.{}, // 参数的默认值（下标同 decl.params；没有、还没查的是 null）
    body: ?*Block = null, // extern 的没有
    has_errors: bool = false, // 查函数体时报过错
    checking: bool = false, // 正在查函数体（编译期调到自己时不再查一遍）
    thunk_of: ?*Function = null, // 具名函数交给 Fn 的转接函数（calls.thunk_for）：转给谁
    body_pending: bool = false, // 依赖包里声明的：体等用到了才查（reach.bsl）
    used: bool = false, // 查过的代码里用到了（reach 走到过）
    made: bool = false, // @derive、转给字段的方法：编译器造的。没人用就不生成（它调的可能没查过体，指到一个没有的符号）
    used_outside: bool = false, // 别的模块用到了（调、取地址、函数表）：生成时外部链接（reach.bsl 走 HIR 时记）
    placeholder: bool = false, // LSP 给没人用的泛型造的占位实例（code_index.placeholder_fn）：类型参数是猜的
    guessed: bool = false, // 体是在 LSP 造占位实例的那几轮里查的（World.guessing）：报的错不算
    ct_called: bool = false, // 编译期求值时调过（S031 只在编译期跑、运行时走不到的不报）
    uses: RawList(*Function) = .{}, // 体里用到的函数（reach 走体的时候记：report_escapes 按它算运行时走得到的，不再把体走一遍）
    test_decl: ?*ast.TestDecl = null, // test / bench / fuzz 块
    test_cases: u32 = 0, // 表测试的组数（测试表里给运行器）
    type_result: ?*Type = null, // 类型函数的实例：跑出来的类型（同一个实例只跑一次）
    inst_key: []const u8 = "", // 泛型实例在 inst_mod 的 fn_instances 里的键（类型函数没造成类型时拿掉，下次重造、重报错）
    inst_mod: u32 = 0,
    making: bool = false, // 类型函数的实例正在跑（又要自己的结果：type_made 有了就给它，没有是错）
    type_made: ?*Type = null, // 正在跑的类型函数 return struct { … } 建出来的那个：里面写 Node(T) 就是它
    self_used: bool = false, // 里面真的拿 type_made 当自己用了：最后返回的要是它
    arena: bool = false, // 返回的分配器是区的：里面的一起放（regions.bsl；@arena，和 mem.Arena.allocator 这几个）
    discardable: bool = false, // @discardable：返回值可以不接（S101 不报）
    runs_later: bool = false, // @runs_later：收进来的 lambda 在它返回以后才跑（开线程、起任务；S119 看捕获）
    lends: ?*Lends = null, // 每一条 return 给的从哪个参数来（lent.bsl）
    until_next_call: bool = false, // @until_next_call：给的那段下一次调用以前有效（take_line；S130）
    keeps: bool = false, // @keeps 的方法：把实参留在接收者里面（容器的 push、put；S130）
    releases: bool = false, // @releases 的方法：调了就算放了接收者（t.join()；S106 不管它了）
    captured: []*Local = &.{}, // lambda 抓到的外层变量（上下文的第 j 个字段对应第 j 个）：调试器里按原名看
    captured_by_value: bool = false, // #fn_box：上下文的字段就是值（不是地址）
    nullable_context: bool = false, // 无捕获 lambda 和具名函数的 Fn 转接允许空上下文
    allocator_alloc: bool = false, // Allocator.alloc 成功时能保证大小和对齐，分配失败必须可观察。
    site: Span = .{}, // 泛型实例（和泛型类型实例的方法）：在哪里造的；体里、签名里报的错附注指到这里
    moot: bool = false, // 造它的函数已经报了 #compile_error（不收这个类型）：它和它再造的里面连带的错不报
    made_in: ?*Function = null, // 造它（第一次调它）的那个函数：它也是实例时报错的附注一层层往外指，直到用的人自己的代码
    lambda_of: ?*Function = null, // lambda：写在哪个函数里（那个函数重查时它跟着重造，update.bsl）

    /// 体当没查过：改了（增量检查），或者查它报的错跟着试查倒掉了（World.rewind）
    pub fn forget_body(self: *Function) void {
        self.body = null;
        self.lends = null;
        self.has_errors = false;
        self.pruned = false;
        for p in self.params { p.* = p.as_param(); }
    }
};

// where T: Shape：实例里 T 绑的类型和约束它的接口
pub const Bound = struct { ty: *Type, iface: *InterfaceInfo };

pub const Global = struct {
    name: []const u8,
    symbol: []const u8,
    span: ast.Span,
    unit: u32,
    ty: ?*Type = null, // 只解析声明时没写类型的是 null
    init: ?*Expr = null, // 常量（没落地的常量不生成变量，读到的地方直接是它的值）；为空是全 0
    is_mut: bool = false,
    is_threadlocal: bool = false,
    shared: bool = false, // @shared：GPU 的工作组共享内存（Workgroup，addrspace(3)）
    checking: bool = false, // 初值正查到一半（写了类型的这时已经能取地址；读它的值是绕回自己）
    has_group: bool = false,
    has_binding: bool = false,
    binding: ?[2]u32 = null, // @group(g) @binding(b) var x: gpu.Buffer(T) / gpu.Uniform(T)：着色器的资源（{描述符集, 绑定}）；不是内存里的变量，用到的地方按绑定取句柄
    is_extern: bool = false,
    is_export: bool = false, // @export("名字")：给 C 用
    used_outside: bool = false, // 别的模块读写、取地址：生成时外部链接
    align: u32 = 0, // @align(n)
    section: []const u8 = "", // @section("…")

    // 可直接使用初值的标量常量。跨模块也不依赖定义所在的目标文件。
    pub fn literal(self: *const Global, ty: *Type) ?*Expr {
        if (self.is_mut or self.is_extern or self.is_threadlocal) return null;
        const v = self.init ?? return null;
        if (v.ty != ty) return null;
        return switch (v.data) {
            .int, .float, .bool_ => v,
            else => null,
        };
    }
};

// ---------------------------------------------------------------- 局部变量

/// 经方法存进容器的一个地址（list.push(&x)）：指着局部变量 of 的存储。拿着它的是局部变量 holder，或者（null）调用方那边的 key
pub const Kept = struct {
    holder: ?*Local = null,
    key: []const u8 = "",
    of: *const Local,
    value: *Expr,
    by: []const u8, // 经哪个方法
    copy: bool = false, // mem.dupe、mem.new 抄出来的那份：里面还指着 of
    direct: bool = false, // rows[0] = .{ .cells = &cells }：直接写进 holder 指着的东西里；key 是左边写的字
    lent: ?Origin = null, // words.push(buf[0..n].trim())：经函数给回来的，查完整个程序才知道算不算（lent.settle）
    at: ast.Span,
};

/// 过路的一段：下一次调用 from 就被盖掉（stale.bsl）
pub const Passing = struct {
    from: *const Function,
    key: []const u8, // 哪一处的缓冲：调用时写的接收者
    root: ?*const Local = null, // 先放进了哪个变量；刚要来的是 null
    depth: u32, // 在第几层 { } 里要来的
    loops: usize, // 那时外面有几层循环
    area: []const u8 = "", // 从哪个区要来的（照写的，scratch）：那个区 reset() 才没；空的是每调一次 from 就盖掉
};

/// 一个区收回了（scratch.reset()）：在几层循环里
pub const AreaReset = struct { area: []const u8, loops: usize };

/// 过路的一段在循环里存进了循环外面的东西
pub const Overwritten = struct {
    key: []const u8 = "", // 容器、字段（照写的）；holder 不是 null 时是赋给了那个变量
    holder: ?*Local = null,
    read: bool = false, // 这一轮赋值以前读过它
    from: *const Passing,
    ty: *Type,
    at: ast.Span,
    depth: u32,
    loop: usize, // 第几层循环每一轮盖掉它
    outer: u32 = 0, // 存进的东西在第几层 { } 里声明的
    key_kept: bool = false, // 是 get_or_put 的键
};

/// 变量拿着的那一段被盖掉了：在哪、第几层 { } 里；kept：循环里存出来的，循环以后读到
pub const Over = struct { at: ast.Span, depth: u32, kept: bool = false };

pub const Local = struct {
    name: []const u8,
    ty: *Type,
    span: Span,
    is_mut: bool = false, // var
    is_param: bool = false,
    passing: ?*const Passing = null, // 拿着的是过路的一段（stale.bsl）
    area: []const u8 = "", // 是哪个区的分配器：const sa = scratch.allocator() 的 scratch
    over: ?*const Over = null, // 那一段已经被盖掉了
    last_read: u32 = 0, // 最后一次在哪读它
    checked: ?*Function = null, // @checked(f) 的参数：实参编译期就知道时，当场拿它跑 f（calls.argument）
    blank: bool = false, // var x: T = undefined;（unset.bsl 查没赋值就读的）
    slot: u8 = 0, // 那个检查里的号，从 1 起
    spot: u8 = 0, // freed.bsl（放掉以后又用）里的号
    unsent: u8 = 0, // unfinished.bsl（写了没推出去）里的号
    pushes: u8 = 0, // 参数：函数会不会替它 flush、收尾，0 还没看过、1 不会、2 会或者说不准（unfinished.bsl）
    held: u8 = 0, // spilled.bsl（出错的路上漏放）里的号
    hidden: bool = false, // 编译器自己加的（for 的下标、长度）：不进调试信息
    once: bool = false, // 编译器放刚算出来的值的（if (f()) |x|、try f()）：放好以后没人改、里面那份只交给一个变量（发码的 home.kept_in）
    pasted_param: bool = false, // 贴进调用处的函数（收 fmt.Interp、带回调的）的参数：LSP 按参数登记（同它的声明的颜色）
    pasted_result: bool = false, // 贴进调用处的函数的结果：它的每个 return 都是往这里存（errsets.bsl 顺着它找错误的种类）
    guessed: bool = false, // LSP 的占位实例里推不出类型的 const / var（类型参数猜错了样子）：不登记，另一份实例推得出时由它登记（种类、悬停才对）
    // 检查时记的（警告用）：用到过（S103）；整个交出去过或者调过 deinit（S106）；整个当值用过
    used: bool = false,
    written: bool = false, // 赋过值（整个或者一部分）；只赋过值、没用过也是没用到（no_effect.bsl）
    init: ?*Expr = null, // const 的初值：改它的时候说出是从哪拷来的（copies.bsl）
    copy_of: ?*Expr = null, // 初值是从哪里复制来的结构体 / 数组（var w = q;）
    released: bool = false,
    released_inside: bool = false, // 是在 lambda 里放的、交出去的：什么时候跑说不准，出错的路上漏没漏不猜
    dropped: ?ast.Span = null, // 手动放掉它的那一句 x.deinit(…)（不在 defer 里；有几处的是最后那处）
    drops: u32 = 0,
    after: u32 = 0, // 声明它的语句到哪（S106、S110 的改法把 defer 放在它后面）；不是一条声明的（捕获、参数）是 0
    copied: bool = false,
    given: ?*Expr = null, // 条件里的捕获用的临时值：里面是什么（while (q.pop()) |x| 的 q.pop()；S106 看 x 放了没有）
    arena: bool = false, // 是区的分配器（regions.bsl）；有 deinit 的：拿区的 / 别的分配器要过内存（S106）
    fed_arena: bool = false,
    keeps: bool = false, // 参数标了 @keeps：交进来的会留到这次调用以后（c.on 的 s）
    kept_by: ?*const Function = null, // 参数：自己没标，又交给了会留着的参数；最后是谁留的（dangling.settle）
    plain: bool = false, // 一份份放的分配器（const a = mem.c_allocator();）：从它要的不放就漏了（spilled.bsl）
    fed_plain: bool = false, // 有 deinit 的：拿这样的分配器要过内存
    given_region: ?Span = null, // 参数（没标 @arena 的分配器）：有个调用的地方给的是区的（regions.bsl 的 S121）
    fed_other: bool = false,
    fed_param: ?*Local = null, // 拿的是哪个参数收来的分配器（List(T).init(a)）
    fed_field: ?ast.Span = null, // 拿的是某个结构体字段里的分配器（List(T).init(self.a)）：那个字段写在哪（S106 说可以标 @arena）
    // const x = comptime …：明写了编译期算的常量。&x 取的是一份常量的地址（不在这个函数的栈上），能带出函数
    comptime_init: bool = false,
    from: RawList(*Expr) = .{}, // 放进来过的值（声明、每次赋值；只记装着地址的）：lent.bsl 看它从哪来
    replaced: bool = false, // 声明以后又整个（或者一个字段）赋过值
    lent: bool = false, // 参数：函数总是把它（指着的那一段）给回来（lent.settle 算的）
    points_to: ?*const Local = null, // 初值 / 最后一次赋值指着哪个局部变量的存储（const p = &x;）：S031 跟着它走
    element_of: ?*Local = null, // 指着哪个局部变量拿着的切片的元素（for *r in xs、const r = &xs[i]）：经它存的地址，之后从 xs 读得到
    points_field: i32 = -1, // 那个地址存在它的哪里：-1 整个值，≥0 直接的那个字段（b.items = &xs），-2 更里面（b.a.items、arr[i]）
    depth: u32 = 0, // 声明在第几层 { } 里（函数体是 1，参数是 0）
    // 它里面还存着 stale 的地址，而 stale 所在的块已经结束了（之后再读它报 S031）：存在哪个字段里（-1 整个值，-2 更里面）、在哪存的
    stale: ?*const Local = null,
    long: bool = false, // 编译器造的、SQL 查询的参数放在里面的：存储活到函数结束（循环里的到这一轮结束），不跟着写它的那个块
    framed: bool = false, // lambda 的上下文：存储和函数帧一样长（不和别的块共用栈槽），depth 是它抓的变量里最里层那个的
    early: bool = false, // framed 的：进函数时就填好（calls.loop_captures）
    stale_field: i32 = -1,
    stale_at: Span = .{},
    stale_named: ?*const Local = null, // stale 是编译器造的临时的时，里头写着的哪个变量也没了
    dead_store: ?*const Kept = null, // 经方法存进来的（list.push(&x)）所在的块已经结束了：再读它报 S130（dangling.bsl）
    param_index: u32 = 0,
    align: u32 = 0, // @align(64)；0 是类型自己的
    // var t = try thread.spawn(a, .{}, serve, .{&s})：这一轮里自己等完（t.join()）就没事，t.detach()、交出去就是 S119 / S121——
    // 先记在 t 上，函数查完再定
    let_go: bool = false, // detach 过
    later: ?*const LaterWarning = null,

    /// 形参刚造出来的样子（声明上写的都在）：重查函数体以前回到它，查体时记的不带过去
    pub fn as_param(self: *const Local) Local {
        return .{
            .name = self.name, .ty = self.ty, .span = self.span, .is_param = true, .param_index = self.param_index,
            .align = self.align, .arena = self.arena, .keeps = self.keeps
        };
    }
};

// 一次调用把局部变量的地址（of）、自己收来的指针（from）交给了 callee 的参数 to：收的那边留不留着，查完整个包才知道
pub const Handed = struct {
    func: *Function, // 写在哪个函数里
    callee: *const Function,
    to: *Local,
    from: ?*Local = null,
    of: ?*const Local = null,
    value: *Expr,
    at: Span,
};

// 一次调用交给没标 @arena 的分配器参数 to 的：一份份放的那种（from 是 null），或者调用的人自己收来的那个参数。收在一起、
// 整个包查完再看（spilled.settle）：给的和用的在两个函数里
pub const Given = struct { func: *Function, to: *const Local, from: ?*const Local, at: Span, what: Span };

// 一个地址从哪来（lent.bsl）：root 自己的存储（storage），或者 root 这个参数里的地址；via 是中间经过的函数和交给它的哪个参数
pub const Via = struct { func: *Function, param: *Local };
pub const Origin = struct { root: *const Local, storage: bool, via: []const Via };
// 函数的每一条 return 给的从哪来，一条一项；never：有一条说不清、或者不是从参数来的
pub const Lends = struct { alts: RawList([]const Origin) = .{}, never: bool = false };
// func 里交出去的一个值，可能是经函数给回来的局部的地址；key 同 reach.Escape（空的是返回）
pub const Leak = struct {
    func: *Function, key: []const u8, origin: Origin, at: Span, copies: bool,
    said: []const u8 = "", // 存进容器的（S130）：现成的话
    freed: ?Span = null, // 不是局部的存储，是 defer 马上要放掉的（given_back.bsl）：那条 defer 在哪
};
// 现在的作用域里一条 defer 要放的：变量 l 拿着的那块内存、l 自己（owner：l.deinit()）、l 那个区（area）
pub const Leaving = struct { l: *const Local, at: Span, owner: bool = false, area: bool = false };

pub const LaterWarning = struct { code: []const u8, at: ast.Span, text: []const u8 };

// ---------------------------------------------------------------- 表达式

// 每个表达式带类型和位置（位置带模块：贴进来的 fn 的代码在别的文件里）
pub const Expr = struct {
    ty: *Type,
    span: Span,
    data: ExprData,
};

/// 编译期知道的整数：常量、读没定类型 / 不可改的常量全局变量、整数之间的转换
pub fn const_int(e: *const Expr) ?i512 {
    switch (e.data) {
        .int => |v| return v,
        .global => |g| {
            if (g.is_mut) return null;
            const init = g.init ?? return null;
            return const_int(init);
        },
        .cast => |c| {
            if (c.kind != .int_resize) return null;
            return const_int(c.value);
        },
        else => return null,
    }
}

/// 链接时就定了的位置（取它的地址能当全局的初值，同 C 的地址常量）：
/// 全局变量（线程局部的、GPU 共享内存的不算）、它的结构体字段、常量下标的数组元素
pub fn static_place(x: *const Expr) bool {
    return switch (x.data) {
        .global => |g| !g.is_threadlocal and !g.shared,
        .field => |f| f.base.ty.data == .struct_ and static_place(f.base),
        .index => |ix| ix.base.ty.data == .array and const_int(ix.index) != null and static_place(ix.base),
        else => false,
    };
}

// 位置经过 *volatile 吗（syntax.md 第 19.3 节）：读写这里的是 volatile 的读写，取它的地址得 *volatile T；走法同 body.is_mutable
pub fn is_volatile(e: *const Expr) bool {
    return switch (e.data) {
        .deref => |p| p.ty.data.pointer.is_volatile,
        .field => |f| if (f.base.ty.data == .pointer) f.base.ty.data.pointer.is_volatile else is_volatile(f.base),
        .payload => |p| is_volatile(p.base),
        .opt_value => |o| is_volatile(o.opt),
        .err_value => |eu| is_volatile(eu),
        .index => |ix| switch (ix.base.ty.data) {
            .pointer => |p| p.is_volatile,
            .slice => false,
            else => is_volatile(ix.base),
        },
        else => false,
    };
}

pub const BinOp = enum {
    add, sub, mul, div, rem, add_wrap, sub_wrap, mul_wrap, band, bor, bxor, shl, shr, add_sat, sub_sat, mul_sat,
    shl_sat, pow
}; // pow：整数的 **（指数是无符号整数，类型可以和底数不一样）
pub const UnOp = enum { neg, neg_wrap, not, bnot };
pub const CmpOp = enum { eq, ne, lt, le, gt, ge };

pub const CastKind = enum {
    int_resize, // 整数之间：加宽（隐式）或 as；checked 时 debug 档查装不装得下
    int_to_float,
    float_to_int, // 饱和、NaN 变 0
    float_resize,
    bool_to_int,
    array_ptr_to_slice, // *[N]T → []T
    slice_to_const, // []T → []const T、*T → *const T：表示一样
    slice_ptr, // s.ptr：切片的指针
    closure_ctx, // Fn 的上下文指针
    ptr_cast,
    const_cast, // 只由 #const_cast 生成，保留元素类型、地址形式和 volatile。
    int_to_enum, // checked 时 debug 档查是不是一个成员的值
    error_set, // 错误集 → 更大的错误集：表示一样
    reinterpret, // packed struct 和它底下的整数之间、分量一样的向量和矩阵之间
    array_vector, // [N]T 和 #Vector / #Matrix 互转
};

pub const Field = struct { base: *Expr, index: u32 };
pub const Index = struct { base: *Expr, index: *Expr, checked: bool = true };
pub const SliceOf = struct { base: *Expr, lo: *Expr, hi: ?*Expr };
// keeps：返回的值里留着实参的地址（S031 按它跟：reach.bsl 的 escaping_local）。all 是编译器拼的查询（run_query / run_join：
// 参数、连接的源、子查询都指回调用处），queries 是返回查询值的别的调用（q.take(2)、a.union_all(b)：借着实参里的查询值借的）
pub const Keeps = enum { none, queries, all };
pub const Call = struct { callee: *Function, args: []*Expr, tail: bool = false, keeps: Keeps = .none };
// from_end：这是 ^n 的“长度 - n”（lhs 是长度）——n 比长度大时报下标越界，不是整数溢出
pub const Binary = struct { op: BinOp, lhs: *Expr, rhs: *Expr, from_end: bool = false };
pub const Unary = struct { op: UnOp, operand: *Expr };
pub const Compare = struct { op: CmpOp, lhs: *Expr, rhs: *Expr };
pub const Logical = struct { is_and: bool, lhs: *Expr, rhs: *Expr };
pub const Cast = struct { kind: CastKind, value: *Expr, checked: bool = false };
pub const IfExpr = struct { cond: *Expr, then: *Expr, otherwise: *Expr };
pub const Payload = struct { base: *Expr, variant: u32, checked: bool = true };
pub const UnionInit = struct { variant: u32, payload: ?*Expr };
// narrowed：不是写出来的 .!，是判过空的字段路径上编译器替写的检查（没过时报的话不一样：代码里没有 .!）
// narrowed：判过空（或者刚存了非空的值）自动取的
pub const OptValue = struct { opt: *Expr, checked: bool = true, narrowed: bool = false };
pub const SizeOf = struct { of: *Type, align: bool = false };
pub const MakeClosure = struct { func: *Function, ctx: ?*Expr };
pub const StmtExpr = struct { body: *Block, value: ?*Expr };

// #expect(cond) / #expect_error(error.x, e)：不成立时运行时打原文和两边的值
pub const ExpectKind = enum { plain, i64_, u64_, f64_, bool_, str, error_, ptr, error_union };
pub const Expect = struct {
    ok: *Expr,
    kind: ExpectKind = .plain,
    lhs: ?*Expr = null,
    rhs: ?*Expr = null,
    op: CmpOp = .eq,
    text: []const u8,
};

// &x as Shape：接口值；slots 是函数表的每一项，table 是函数表的名字
pub const MakeIface = struct { ptr: *Expr, table: []const u8, slots: []?*Function }; // 收插值字符串的方法贴在调用处、不进函数表，它的槽是空的
pub const IfaceCall = struct { iface: *Expr, slot: u32, sig: *Type, args: []*Expr };

pub const MakeKind = enum { struct_, union_, enum_ };
pub const MakeType = struct {
    make: MakeKind,
    list: *Expr,
    name: []const u8,
    display: []const u8,
    name_span: ast.Span = .{},
    attrs: ?*Expr = null
}; // attrs：#Struct 的第二个参数，类型上的属性（#attr_set 给的编号） // name_span：所在类型函数的名字（LSP 跳过去；不是整个 #Struct(…)，那会盖住里面的名字）

// 要生成特别的 IR 的内建
pub const Intr = enum {
    attr_set, // #attr_set(.{ 属性的值, … })：编译期跑的代码里造一组库定义的属性，给编号（#StructField 的 .attrs、#Struct 的第二个参数用）
    str_of, // 编译期跑的代码里 $"{n}" 的一个洞：整数、bool 换成文字
    int_type, // 编译期跑的代码里 #Int(.unsigned, n)，n 跑到才知道：有没有符号、几位
    join, // a ++ b 检查时还不是常量的：两个数组（几个是定的，值跑起来才知道）；编译期跑的代码里（comptime { … }、类型函数）
    // 还有解释器里的字符串、切片（比如属性里的值），解释器拼
    checked_add, checked_sub, checked_mul,
    mul_fix, div_fix, mul_fix_sat, // #Fixed 的 * / *|（llvm.smul.fix / sdiv.fix / smul.fix.sat，无符号的 u…）：实参是 raw、raw、小数的位数（常量）
    ctz, clz, pop_count,
    min, max, abs,
    sqrt, floor, ceil, trunc, round, round_even, copy_sign, fma,
    sin, cos, tan, asin, acos, atan, atan2, exp, exp2, log, log2, log10, pow,
    powi, // 浮点的 x ** n（n 是整数，i32）：连乘
    gpu_global_id, gpu_local_id, gpu_group_id, gpu_num_groups, gpu_barrier, // GPU 的线程号、屏障（syntax.md 第 19.2 节）
    gpu_sample, gpu_sample_level, // 纹理采样（@fragment 里）
    gpu_load, // 纹理按整数坐标取像素（不用采样器；OpImageFetch / textureLoad）
    gpu_vertex_index, gpu_instance_index, gpu_frag_coord, gpu_set_position, // 图形着色器的内建输入、输出（@vertex / @fragment 里用）
    gpu_ddx, gpu_ddy, gpu_discard, // 往右、往下一个像素差多少；这个像素不画了（@fragment 里）
    cpu_supports, read_mxcsr, write_mxcsr, read_fpcr, write_fpcr,
    wasm_memory_size, wasm_memory_grow, // WebAssembly 的线性内存（64 KiB 一页）：llvm.wasm.memory.size / grow
    black_box,
    atomic_load, atomic_store, atomic_rmw,
    cmpxchg,
    fence, spin_hint,
    bit_reverse, byte_swap, rotl, rotr,
    deposit_bits, extract_bits,
    clmul,
    aes_round, aes_last_round, aes_inv_round, aes_inv_last_round, aes_inv_mix, aes_keygen_assist,
    bitmask,
    expect,
    unpredictable, // #unpredictable(c)：值就是 c；当分支的条件时跳转标 !unpredictable（同 clang 的 __builtin_unpredictable）
    int_from_ptr, ptr_from_int, bit_cast,
    assume, trap, breakpoint,
    assume_aligned,
    is_constant, return_address, frame_address,
    panic, panic_error, compile_error, eval_quota,
    bounds,
    prefetch,
    splat,
    vec_load, vec_store,
    masked_load, masked_store,
    gather, scatter,
    shuffle,
    select,
    reduce_add, reduce_mul, reduce_min, reduce_max, reduce_and, reduce_or, reduce_xor,
    transpose,
    mat_mul,
};
// 纯数值内建的实参数量。零表示不属于这组操作。
pub fn numeric_arity(op: Intr) usize {
    return switch (op) {
        .ctz, .clz, .pop_count, .bit_reverse, .byte_swap, .abs, .sqrt, .floor, .ceil, .trunc, .round,
        .round_even, .sin, .cos, .tan, .asin, .acos, .atan, .exp, .exp2, .log, .log2, .log10 => 1,
        .min, .max, .rotl, .rotr, .atan2, .pow, .powi, .copy_sign => 2,
        .fma => 3,
        else => 0,
    };
}

// 内存序和读改写种类在检查时已知，两条生成路径使用同一组有类型的属性。
pub const Rmw = enum { xchg, add, sub, and_, or_, xor, nand, min, max };

pub const AtomicOp = union(enum) {
    load: Order,
    store: Order,
    rmw: struct { op: Rmw, order: Order },
    cmpxchg: struct { success: Order, failure: Order, weak: bool },
    fence: Order,
    spin_hint,

    pub fn arity(self: AtomicOp) usize {
        return switch (self) {
            .load => 1,
            .store, .rmw => 2,
            .cmpxchg => 3,
            .fence, .spin_hint => 0,
        };
    }
};

pub fn atomic_type(t: *Type) bool {
    if (t.is_int()) {
        const bits = t.data.int.bits;
        return bits == 8 or bits == 16 or bits == 32 or bits == 64 or bits == 128;
    }
    if (t.data == .optional) return t.data.optional.data == .pointer or t.data.optional.data == .function;
    return t.data == .bool_ or t.data == .pointer or t.data == .enum_ or t.is_float();
}

pub fn atomic_rmw_valid(op: Rmw, t: *Type) bool {
    return switch (op) {
        .xchg => true,
        .add, .sub, .min, .max => t.is_int() or t.is_float(),
        .and_, .or_, .xor, .nand => t.is_int() or t.data == .bool_,
    };
}

pub const Intrinsic = struct {
    op: Intr,
    args: []*Expr,

    // 原子内建的运行时实参排在前面，尾部为编译期常量。内存序生成时当常量读。
    pub fn atomic_op(self: Intrinsic) ?AtomicOp {
        const a = self.args;
        return switch (self.op) {
            .atomic_load => .{ .load = a[1].data.int as Order },
            .atomic_store => .{ .store = a[2].data.int as Order },
            .atomic_rmw => .{ .rmw = .{ .op = a[2].data.int as Rmw, .order = a[3].data.int as Order } },
            .cmpxchg => .{ .cmpxchg = .{
                .success = a[3].data.int as Order,
                .failure = a[4].data.int as Order,
                .weak = a[5].data.bool_
            } },
            .fence => .{ .fence = a[0].data.int as Order },
            .spin_hint => .spin_hint,
            else => null,
        };
    }
};

pub fn checked_op(op: Intr) ?BinOp {
    return switch (op) {
        .checked_add => .add,
        .checked_sub => .sub,
        .checked_mul => .mul,
        else => null,
    };
}

// 生成时要不要算内建的第 i 个实参（共 n 个）：#shuffle 的掩码、#cpu_supports 的名字、只在编译期的那几个直接拿来用、不算
pub fn evaluated_arg(op: Intr, i: usize, n: usize) bool {
    return switch (op) {
        .shuffle => i != n - 1,
        .cpu_supports, .compile_error, .eval_quota => false,
        else => true,
    };
}

// #asm（syntax.md 第 19.3 节）：模板、约束串已经是 LLVM 的写法（$0、${1:w}；"=r,r,~{memory}"）；args 是输入，输出（有的话）是这个表达式的值
pub const Asm = struct { template: []const u8, constraints: []const u8, args: []*Expr, side_effects: bool };

pub const CallValue = struct { callee: *Expr, lowered: *Type, closure: bool, tail: bool = false, args: []*Expr };

pub const HashKind = enum { u64_, f64_, bytes, mix };
pub const Hash = struct { kind: HashKind, a: *Expr, b: ?*Expr = null };

pub const ExprData = union(enum) {
    int: i512, // 有类型时按类型的符号解释（u512 的上半部分回绕着存）；没落地的是 512 位有符号的常量
    float: f64, // 有类型的浮点常量（f80 / f128 的里 f64 装不下的是 float_bits）
    rat: *const math.RatBig, // 没定类型的小数常量：精确的有理数（数的类型 ②，World.consts 里）
    float_bits: u128, // f80 / f128 的常量里 f64 装不下的：位模式（装得下的照样是 float，同一个值只有一种写法）
    bool_: bool,
    str: []const u8,
    undef,
    local: *Local,
    global: *Global,
    field: Field,
    index: Index,
    slice: SliceOf,
    len: *Expr,
    deref: *Expr,
    addr_of: *Expr,
    call: Call,
    binary: Binary,
    unary: Unary,
    compare: Compare,
    logical: Logical,
    cast: Cast,
    struct_init: []*Expr, // 按声明的顺序，默认值已经补上
    array_init: []*Expr,
    if_expr: IfExpr,
    tag_of: *Expr,
    payload: Payload,
    union_init: UnionInit,
    opt_wrap: *Expr,
    opt_none,
    opt_has: *Expr,
    opt_value: OptValue,
    error_const: []const u8,
    err_wrap_ok: ?*Expr, // !void 时没有值
    err_wrap_err: *Expr,
    err_is_err: *Expr,
    err_code: *Expr,
    err_value: *Expr,
    expect: *Expect,
    make_iface: *MakeIface,
    iface_call: *IfaceCall,
    size_of: SizeOf,
    make_closure: MakeClosure,
    type_value: *Type,
    make_type: *MakeType,
    intrinsic: Intrinsic,
    asm: Asm,
    const_slice: *Expr,
    enum_name: *Expr,
    error_name: *Expr,
    fn_ref: *Function,
    call_value: *CallValue,
    hash: Hash,
    stmt_expr: StmtExpr,
};

// e 的每个直接子表达式（不进 stmt_expr 的语句块，那里另看）：hir.each_child(e) |c| { … }
pub fn each_child(e: *Expr, f: Fn(*Expr) void) void {
    switch (e.data) {
        .field => |x| f(x.base),
        .index => |x| {
            f(x.base);
            f(x.index);
        },
        .slice => |x| {
            f(x.base);
            f(x.lo);
            if (x.hi) |h| f(h);
        },
        .len, .deref, .addr_of, .tag_of, .opt_wrap, .opt_has, .err_wrap_err, .err_is_err, .err_code, .err_value,
        .const_slice, .enum_name, .error_name => |x| f(x),
        .call => |x| {
            for a in x.args { f(a); }
        },
        .binary => |x| {
            f(x.lhs);
            f(x.rhs);
        },
        .compare => |x| {
            f(x.lhs);
            f(x.rhs);
        },
        .logical => |x| {
            f(x.lhs);
            f(x.rhs);
        },
        .unary => |x| f(x.operand),
        .cast => |x| f(x.value),
        .struct_init, .array_init => |xs| {
            for a in xs { f(a); }
        },
        .if_expr => |x| {
            f(x.cond);
            f(x.then);
            f(x.otherwise);
        },
        .payload => |x| f(x.base),
        .union_init => |x| {
            if (x.payload) |p| f(p);
        },
        .opt_value => |x| f(x.opt),
        .err_wrap_ok => |x| {
            if (x) |v| f(v);
        },
        .expect => |x| {
            f(x.ok);
            if (x.lhs) |v| f(v);
            if (x.rhs) |v| f(v);
        },
        .make_iface => |x| f(x.ptr),
        .iface_call => |x| {
            f(x.iface);
            for a in x.args { f(a); }
        },
        .make_closure => |x| {
            if (x.ctx) |c| f(c);
        },
        .make_type => |x| f(x.list),
        .intrinsic => |x| {
            for a in x.args { f(a); }
        },
        .asm => |x| {
            for a in x.args { f(a); }
        },
        .call_value => |x| {
            f(x.callee);
            for a in x.args { f(a); }
        },
        .hash => |x| {
            f(x.a);
            if (x.b) |v| f(v);
        },
        .stmt_expr => |x| {
            if (x.value) |v| f(v);
        },
        .int, .float, .rat, .float_bits, .bool_, .str, .undef, .local, .global, .opt_none, .error_const, .size_of,
        .type_value, .fn_ref => {},
    }
}

// ---------------------------------------------------------------- 语句

pub const Block = struct {
    stmts: RawList(*Stmt) = .{},
    span: Span,
    // 调试信息保留调用处展开的函数和调用点。
    inlined: ?*Function = null,
    call_site: Span = .{},
    // 当值的 switch 的一支：算出来的值拿到外面去用，指着的临时（.body => &.{ a, f() }）活到外面那层块结束
    keeps: bool = false,
    flat: bool = false, // 解构声明拆成的几条：里面声明的变量属于外面那层（块结束后照样能用）
};

// while (cond) : (cont) body；只执行一遍的分派用 once 表示
pub const While = struct {
    cond: ?*Expr = null,
    cont: ?*Stmt = null,
    body: ?*Stmt = null,
    once: bool = false,
    // 循环的属性：unroll 0 不管、-1 整个展开、n 展开 n 次；vectorize -1 不管、0 不要、1 要
    unroll: i32 = 0,
    vectorize: i32 = -1,
    vector_width: u32 = 0,
    independent: bool = false,
    float_mode: u8 = 0, // 1 fast、2 strict（0 照函数的）
};

pub const Break = struct { target: *While };
pub const Return = struct { value: ?*Expr, errors: ErrExit = .no };
pub const Var = struct { local: *Local, init: ?*Expr }; // 没有初值：undefined（debug 档填 0xAA）
pub const Assign = struct { lhs: *Expr, rhs: *Expr };
pub const CompoundAssign = struct { op: BinOp, lhs: *Expr, rhs: *Expr };
pub const If = struct { cond: *Expr, then: *Stmt, otherwise: ?*Stmt };
pub const SameLen = struct { a: *Expr, b: *Expr };

// 分支体第一句的 #branch_hint(…)（syntax.md 第 11 节）：if / else、catch、?? 的检查时换算到条件上（llvm.expect），switch 的记在分支上、生成时出权重
pub const Hint = enum { none, likely, unlikely, cold, unpredictable };

// switch：按整数（枚举、联合的标签）分支；没有 else 时覆盖了全部的值（检查过）
pub const SwitchCase = struct {
    values: []i512 = &.{},
    errors: [][]const u8 = &.{}, // 在错误上 switch：错误的名字（编号生成时查）
    ranges: []Range = &.{}, // 闭区间（in [a..b]；开的端点先换成闭的）
    body: ?*Stmt = null,
    hint: Hint = .none,
};
pub const Range = struct { lo: i512, hi: i512 };
// to：continue :sw 值（带标签的 switch 再分派一次），值编译期就知道——生成时直接进那个分支，不回到开头再分派
pub const Continue = struct { target: *While, to: ?i512 = null };
pub const Switch = struct {
    subject: *Expr,
    cases: []SwitchCase,
    otherwise: ?*Stmt = null,
    otherwise_hint: Hint = .none,
    labeled: ?*While = null, // 带标签的：包着它的那个循环（continue :sw 的去处）
    threaded: bool = false, // 带标签的，里面好几处 continue :sw 运行时的值（解释器的分派）：release 档每处自己跳过去
};

pub const StmtData = union(enum) {
    expr: *Expr,
    var_: Var,
    assign: Assign,
    compound_assign: CompoundAssign,
    block: *Block,
    if_: If,
    while_: *While,
    break_: Break,
    continue_: Continue,
    return_: Return,
    scope_exit: ScopeExit, // defer / errdefer，以及编译器生成的迭代器释放、协程生命周期回调
    unreachable_,
    same_len: SameLen,
    switch_: Switch,
    err_trace: Trace,
};

/// 错误返回追踪：从头记（return error.x）、接着记（try 往上交）、处理完了（catch 的那支走到底：记着的来路和附着的话都不要了）
pub const Trace = enum { begin, along, handled };

// 离开作用域时做的事；on_error 的（errdefer）只在出错返回时做
// failure：errdefer |e| 的 e 从这里来，出错返回以前写进去（statements.bsl 的 make_return）；到这一句就开好
pub const ScopeExit = struct { action: *Stmt, on_error: bool = false, failure: ?*Local = null };

// 这次返回是不是出错返回（errdefer 做不做）：不是、是、运行时按 when 判
pub const ErrExit = union(enum) { no, yes, when: *Expr };

pub const Stmt = struct {
    span: Span,
    data: StmtData,
};

// 语句 s 的每个直接的表达式、每条直接的子语句，按执行的先后（和 each_child 合起来走遍一段代码；语句块表达式的体在 each_child 里跳过，自己接着走）
pub fn each_part(s: *const Stmt, on_expr: Fn(*Expr) void, on_stmt: Fn(*Stmt) void) void {
    switch (s.data) {
        .expr => |e| on_expr(e),
        .var_ => |v| {
            if (v.init) |e| on_expr(e);
        },
        .assign => |x| {
            on_expr(x.lhs);
            on_expr(x.rhs);
        },
        .compound_assign => |x| {
            on_expr(x.lhs);
            on_expr(x.rhs);
        },
        .block => |b| {
            for x in b.stmts.items { on_stmt(x); }
        },
        .if_ => |i| {
            on_expr(i.cond);
            on_stmt(i.then);
            if (i.otherwise) |o| on_stmt(o);
        },
        .while_ => |w| {
            if (w.cond) |c| on_expr(c);
            if (w.body) |b| on_stmt(b);
            if (w.cont) |c| on_stmt(c);
        },
        .return_ => |r| {
            if (r.value) |v| on_expr(v);
        },
        .scope_exit => |x| on_stmt(x.action),
        .switch_ => |sw| {
            on_expr(sw.subject);
            for c in sw.cases {
                if (c.body) |x| on_stmt(x);
            }
            if (sw.otherwise) |o| on_stmt(o);
        },
        .same_len => |l| {
            on_expr(l.a);
            on_expr(l.b);
        },
        .break_, .continue_, .unreachable_, .err_trace => {},
    }
}
