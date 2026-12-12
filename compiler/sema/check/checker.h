// 语义检查器的内部：一次检查里各模块共用的 World，一个模块一个 Checker（自己的名字表、函数体的状态）。
// 先全部模块收名字、再全部解析声明（类型、签名、全局变量）、最后查函数体：互相 import 不用管先后。
// 成员函数按领域分在 check/ 下的几个 .cpp 里（下面每节的注释写着是哪个文件）；对外的接口在 sema/check.h。
// 报错编号同存档 basalt-c（S001 未知名字、S002 类型不对……，explain 里有说明）。还没做的写法报 S005，说明哪一批做。
#pragma once

#include "sema/check.h"
#include "sema/comptime.h"

#include <llvm/ADT/APFloat.h>
#include <llvm/ADT/APSInt.h>
#include <llvm/ADT/DenseSet.h>
#include <llvm/ADT/StringExtras.h>
#include <llvm/Support/Error.h>
#include <llvm/Support/MemoryBuffer.h>
#include <llvm/Support/Path.h>

#include <cmath>
#include <deque>
#include <map>
#include <optional>
#include <set>

namespace bs::sema {

using llvm::APInt;
using llvm::cast;
using llvm::dyn_cast;
using llvm::dyn_cast_or_null;
using llvm::isa;

// 方法的第一个参数是 self：值后面的点能调（不带 self 的是类型上的函数：Vec2.zero()）
inline bool has_self(const FnDecl *d) { return d && !d->params.empty() && d->params[0].name == "self"; }
inline bool has_self(const hir::Function *f) { return has_self(f->decl); }

// 模块里的一个名字：声明（类型、函数、全局变量），或者 import 绑的（模块、import builtin、别的模块里的一个声明）
struct Symbol {
    enum class Kind : u8 { type, fn, global, builtin_module, module, alias, ctor } kind; // ctor：类型构造器 const List(T: type) = …
    const Node *decl = nullptr;
    bool is_pub = false;
    Type *type = nullptr; // Kind::type
    hir::Function *fn = nullptr;
    hir::Global *global = nullptr;
    StringRef module; // Kind::builtin_module："builtin"
    enum class State : u8 { unresolved, resolving, done } state = State::unresolved;
    unsigned unit = kNoUnit; // Kind::module / alias：哪个模块（找不到的是 kNoUnit，用到时不再报）
    std::string member;      // Kind::alias：那个模块里的名字（import .geo.{Vec2}、import .geo.Vec2）
    Symbol *target = nullptr; // Kind::alias 解析以后：真正的声明（在它自己的模块里解析过）
    Span span;                // 名字写在哪（import 的那一项：S102 指到这里）
    bool is_import = false, used = false; // import 绑的名字：用到过没有（S102）
    bool generic = false;     // Kind::fn：泛型函数的模板（用到时按实参展开，自己不生成）
    unsigned owner = kNoUnit; // 哪个模块的（解析、实例化在它的 Checker 里）
};

// 泛型的绑定（syntax.md 第 12 节）：类型参数是类型，comptime 参数是编译期的值（IntConst / BoolConst / StrConst）
struct Binding {
    Type *type = nullptr;
    hir::Expr *value = nullptr;
    Span decl{}; // 参数的名字写在哪（T: type 的 T、$T 第一次出现的 T）：LSP 跳过去、着色
    std::vector<InterfaceType *> ifaces; // where T: Shape：T 要满足的接口（它没有的方法用接口的默认实现）
};
using Env = llvm::StringMap<Binding>;

// 类型里的常量、变量、类型别名（pub const capacity、pub var made、pub const Item = T）：泛型类型里每个实例一份
struct TypeMembers {
    unsigned unit = kNoUnit; // 类型所在的模块（在它的 Checker 里解析）
    llvm::StringMap<Symbol> syms;
    llvm::StringMap<const FnDecl *> generic_fns; // 泛型的方法（参数里有 $T、comptime、T: type）：不先解析签名，调用时按实参造实例
};

struct LoopEntry {
    StringRef label;
    hir::WhileStmt *loop;
    bool is_block;                // 带标签的块：只能 break
    hir::Local *result = nullptr; // 块当值用时：break :标签 值 写进它
    bool infer = false;           // result 的类型还没定（由第一个 break 的值定）
    // inline for 的一遍：continue 跳出这一遍（iter 是只转一圈的循环），break 跳出整个（loop）；用到了才包这两层
    hir::WhileStmt *iter = nullptr;
    bool used_break = false, used_cont = false;
    hir::WhileStmt *cont = nullptr; // for (查询) |x|：break 跳出整个（loop），continue 到最里层的这一个循环
    hir::Local *dispatch = nullptr; // 带标签的 switch：continue :sw v 把 v 写进它、再转一圈分派（is_block，不带标签的 break / continue 不认它）
};

class Checker;

// 进一层就加一、出来减一（运行时的循环 / 分支套了几层：comptime var 只在编译期跑的代码里改）
struct DepthGuard {
    unsigned &d;
    explicit DepthGuard(unsigned &x) : d(x) { ++d; }
    ~DepthGuard() { --d; }
};

// 一次检查里所有模块共用的
struct World {
    llvm::ArrayRef<ModuleUnit> units;
    TypeTable &T;
    Diags &D;
    hir::Program &P;
    std::vector<std::unique_ptr<Checker>> mods; // 和 units 一一对应
    std::set<std::string> errors;               // 程序里出现过的错误名字（检查完按名字编号）
    CheckOptions opts;
    std::set<std::string> named_errors;         // 查过命名的错误名字（一个名字只报一次）
    llvm::StringMap<Span> error_decls;          // LSP：错误名第一次写在哪个错误集里（error.x 跳过去）
    // S031（safety.md 第 2 节）：局部的地址交出函数，先记下，查完以后只报运行时走得到的函数里的（编译期才跑的 DSL 解析返回局部数组的切片是常量）；
    // 存进全局 / 调用方内存的，之后又给同一个地方赋了别的（或者 defer 里赋了）就撤掉
    struct Escape {
        const hir::Function *fn;
        std::string key; // 存到哪（全局 / 参数 + 字段路径）；返回的是空
        Span at, decl;
        std::string message, name;
    };
    std::vector<Escape> escapes;
    std::set<std::pair<const hir::Function *, std::string>> escape_clears; // defer 里清掉的地方
    bool escapes_reported = false; // 报过了（之后 LSP 的占位实例、试查里的不再记）
    // LSP 的试查（shadow_check）：套了几层；试查时排进来的函数体（造的实例的方法）之后查时也是试查，报的错不要
    unsigned shadow = 0;
    llvm::DenseSet<const hir::Function *> shadow_fns;
    std::map<const NamedType *, TypeMembers> members; // 类型里的常量、变量、类型别名
    // @deprecated：说明的存放；声明（FnDecl、VarDecl、NamedType）→ 说明（用的地方可能在别的模块）
    std::vector<std::unique_ptr<std::string>> deprecations;
    std::map<const void *, const std::string *> deprecated;
    // @allow(.种类)：文件 → 它管的范围（声明连同上面的属性和文档注释）和种类的位；各模块 collect_allows 按写法算，warn 时查
    struct Allow {
        u32 begin, end, kinds;
    };
    std::map<u32, std::vector<Allow>> allows;
    // 按需检查（reach.cpp）：走过引用的函数体、全局变量的初值
    llvm::DenseSet<const hir::Function *> reached;
    llvm::DenseSet<const hir::Global *> reached_globals;
    // 方法第一次被调的地方（体还没查时记；方法体里报错时附注指到这里，泛型类型的方法另有类型写出来的地方）
    llvm::DenseMap<const hir::Function *, Span> first_call{};
};

class Checker {
public:
    // 转储收完名字以后的符号表（dump_collected，用 basalt 写的检查器拿它对照）
    void dump_names(std::string &out);
    void dump_decls(std::string &out); // 解析完声明的样子（自举的对照）
    Checker(World &w, unsigned unit)
        : W(w), unit_(unit), emit_unit_(unit), mod_(w.units[unit].ast), prefix_(w.units[unit].prefix), T(w.T), D(w.D), P(w.P) {}
    // 三步，每一步所有模块都做完再做下一步（check() 里）
    void collect_names();
    void resolve_decls();
    // 函数体：签名都定了再查（方法、模块之间互相调用不用管先后）。查的时候会展开新的泛型实例（可能在别的模块里），
    // 所以 check() 反复调到哪个模块都没有新的；返回这次查了没有
    bool check_bodies();
    void report_escapes(); // S031：查完所有函数体以后，报运行时走得到的函数里的局部地址逃逸
    // LSP（索引、补全）：根包里没人实例化的泛型按占位的类型参数造一个实例，体也查、也记进索引（generics.cpp）；造了返回 true
    bool instantiate_unused();
    void finish();
    // 按需检查（reach.cpp）：用到了 fn（还没查体的排进它模块的队列）；走一遍查好的体，它用到的都 want
    void want(hir::Function *fn);
    void reach(hir::Function *fn);
    void reach_globals();
    // 入口模块的 main
    void find_main();

private:
    // ------------------------------------------------------------ 嵌套的类型和状态

    // packed struct 的字段、@flags 的一位：读出来的值记下它从哪来（赋值、取地址要认出它）
    struct BitField {
        hir::Expr *base; // packed struct / @flags 的值或位置（经指针的已经解了引用）
        Type *type;      // 字段的类型（一位是 bool）
        unsigned off;    // 从第几位起
        bool is_flag;
    };
    // 一层 lambda：它在 scopes_ 里从哪一层起、它的上下文（抓到的外层变量的地址）
    struct LambdaFrame {
        size_t scope_base;
        hir::Function *fn;
        hir::Local *ctx;      // 上下文参数（*Ctx）；交给 *fn 的 lambda 没有
        StructType *ctx_type; // 字段和 captured 一一对应：指向外层变量的指针（boxed 的是值本身）
        std::vector<hir::Local *> captured;
        bool boxed = false; // #fn_box 的 lambda：只能用列出来的（captured 事先定好），上下文里放的是拷的值
        bool by_value = false; // 查询当值的生成器：用到什么拷什么（上下文是按值传的结构体参数，字段就是值）
    };
    // 查 lambda 的体时要换掉、查完要换回来的一个函数体的状态
    // 资源释放的提示（S110 声明和释放之间有提前离开的、S111 defer 没紧跟着声明）：函数查完、知道变量有没有整个交出去以后再报
    struct ReleaseHint {
        hir::Local *local;
        const VarDecl *decl;
        const Node *release; // 那句 defer / x.deinit(…)
        const Call *call;    // x.deinit(…)
        bool early_exit;     // 中间有 return / try（S110），否则只是隔着几句（S111）
        bool movable;        // defer 能挪到声明后面（中间没有别的 defer：挪了不改释放的先后）
    };
    // 活着的 defer x.deinit(…)：return x 时 x 已经放掉了（S022）
    struct ReleaseDefer {
        hir::Local *local;
        const Defer *defer;
    };
    struct BodyState {
        hir::Function *fn;
        std::vector<llvm::StringMap<hir::Local *>> scopes;
        std::deque<LoopEntry> loops;
        unsigned defer_depth, body_errors, live_defers;
        std::vector<hir::Local *> fn_locals, owned_locals;
        std::vector<ReleaseHint> release_hints;
        std::vector<ReleaseDefer> release_defers;
    };
    // 贴一次：inline fn 的体按它自己的作用域查、贴在调用处（一个只转一圈的循环）；它的 return / try 是写结果、跳出；
    // 它调 Fn 参数的地方贴上尾随块（按调用处的作用域、循环查：块里的 return / break / try 是外层的）
    struct PastedBody {
        const Lambda *lambda;
        FnType *sig; // 那个 Fn 参数的签名
    };
    struct PasteFrame;
    // 交给 fmt.Interp 参数的：插值字符串（洞在 #write 展开时回到调用处查），或者在调用处算好的一个字符串
    struct InterpArg {
        const IString *istr = nullptr;
        hir::Expr *value = nullptr;
        // 外层 inline fn 把自己收到的再交下去（note(s) 里调 io.println(s)）：洞在最初交进来的那一层的调用处算
        PasteFrame *home = nullptr;     // 那一层（deque 里的，引用不失效）；空是这一层自己的
        Checker *home_checker = nullptr; // 贴那一层的 Checker（可能是别的模块的）
    };
    struct PasteFrame {
        hir::WhileStmt *exit; // inline fn 的 return：跳出它
        hir::Local *result;   // 结果（void 的没有）
        Type *ret;
        std::string name;
        llvm::StringMap<PastedBody> bodies; // Fn 参数名 → 贴进来的块
        llvm::StringMap<InterpArg> interps; // fmt.Interp 参数名 → 交进来的插值字符串
        std::vector<llvm::StringMap<hir::Local *>> caller_scopes;
        std::deque<LoopEntry> caller_loops;
        Env *caller_env;
        NamedType *caller_struct;
        bool in_block = false;     // 正在贴调用处的块
        Checker *caller = nullptr; // 别的模块的调用：块交给它查（它停在调用处）；同一个模块的用上面存的作用域
    };
    // 洞的格式（syntax.md 第 15 节）：[[填充]对齐][+][0][宽度][.精度][x X b o]，落成 std.core.fmt.Spec 的值
    struct FmtSpec {
        u32 fill = 0;
        i32 width = 0, precision = -1;
        char align = 0, radix = 0;
        bool plus = false, zero = false;
    };
    // 一串写入（#write、@derive(.format)）：写进 w（接口值或者指向有 write 方法的值的指针），结果放进 E!void 的隐藏变量，
    // 每写一段查一次错、出错就跳出只转一圈的循环；洞的写入要 io.Writer 的接口值（用到时造）
    struct WriteChain {
        hir::Expr *w = nullptr;
        InterfaceType *iface = nullptr; // w 是接口值时
        hir::Function *wfn = nullptr;   // w 是指针时：它的 write
        FnType *sig = nullptr;
        int slot = -1;
        ErrorUnionType *eu = nullptr;
        hir::Block *pre = nullptr, *body = nullptr;
        hir::Local *result = nullptr;
        hir::WhileStmt *loop = nullptr;
        hir::Expr *writer = nullptr;
        Span at, w_span;
    };
    // 展开一个查询（check/query.cpp）：包住整个查询的只转一圈的循环、最里层的循环、看得见的范围变量、最后一步
    struct QueryRun {
        const Query *q;
        hir::WhileStmt *all;
        hir::WhileStmt *inner;
        std::vector<hir::Local *> vars;
        std::function<void(hir::Block *)> tail;
    };
    // 调用处分好的实参：算好的对上参数，交给 Fn 参数的块等体里调到时贴，交给 fmt.Interp 参数的等 #write 展开
    struct PasteArgs {
        std::vector<std::pair<const Param *, hir::Expr *>> binds;
        llvm::StringMap<PastedBody> bodies;
        llvm::StringMap<InterpArg> interps;
    };
    // 这个 Checker 正在干的（一个函数体的状态和绑定）：编译期求值调到、别的模块贴它的 inline fn 时先存起来
    struct Suspended {
        BodyState body;
        Env *env;
        NamedType *cur_struct;
        Type *self_type;
        InterfaceType *iface_ctx;
        bool quiet_warnings;
        size_t ct_error_mark;
        unsigned emit_unit;
        std::vector<LambdaFrame> frames;
        std::deque<PasteFrame> pastes;
    };
    World &W;
    unsigned unit_;      // 这个模块在 W.units 里的下标
    unsigned emit_unit_; // 正在查的代码生成在哪个模块（贴到别的模块的 inline fn 是那个模块）
    const Module &mod_;
    std::string prefix_;
    TypeTable &T;
    Diags &D;
    hir::Program &P;
    llvm::StringMap<Symbol> syms_;
    std::vector<Symbol *> order_;
    std::vector<hir::Function *> bodies_;
    std::vector<llvm::StringMap<hir::Local *>> scopes_;
    std::deque<LoopEntry> loops_; // deque：查 break 的值时又压进来的不让拿着的指针失效
    hir::Function *cur_fn_ = nullptr;
    NamedType *cur_struct_ = nullptr; // 正在解析的类型（Self 指它）
    llvm::DenseMap<const Field *, hir::Expr *> chain_base_; // ?. 链里已经处理的那一环：它左边取出来的值
    unsigned defer_depth_ = 0;
    std::vector<const TestDecl *> test_decls_; // 测试构建里这个模块的 test / bench 块
    struct TestFn {
        hir::Function *fn;
        const TestDecl *decl;
        size_t index; // 在 Program::tests 里
    };
    std::vector<TestFn> tests_;
    std::vector<const Comptime *> ct_decls_;                                  // 顶层的 comptime { … }
    std::vector<std::pair<hir::Function *, const Comptime *>> ct_blocks_; // ……做成编译期跑一次的函数（不生成）
    unsigned ct_block_depth_ = 0; // 正在查 comptime { … } 块：return 不能跳出，里面的 comptime var 就是普通的变量
    unsigned body_errors_ = 0;                // 查这个函数体之前的错误数
    size_t next_body_ = 0;                    // bodies_ 里查到哪了（实例的体会接着加进来）
    bool tests_checked_ = false;
    bool quiet_warnings_ = false;             // 同一个模板的第二个起的实例：不重复报警告
    // 泛型（syntax.md 第 12 节）
    Env *env_ = nullptr;                      // 正在查的实例的绑定
    std::deque<Env> envs_;                    // 实例的绑定（地址不变）
    llvm::DenseMap<const hir::Function *, Env *> fn_env_;
    llvm::DenseMap<const NamedType *, Env *> type_env_;
    std::map<std::pair<const Node *, std::string>, NamedType *> type_instances_;
    std::map<std::tuple<const Node *, NamedType *, std::string>, hir::Function *> fn_instances_;
    unsigned placeholders_ = 0;                         // 造过几个占位的类型（名字里编号，不同的泛型的 K 不撞）
    llvm::DenseSet<const NamedType *> placeholder_owners_; // 占位的类型实例：没人调的泛型方法优先挂在它们上面
    std::set<const Node *> placeholder_done_;              // 造过占位实例的泛型（每个最多一次）
    std::vector<InterfaceType *> own_ifaces_;              // 这个模块里声明的接口（LSP 展开没人用的默认实现）
    llvm::DenseMap<const hir::Function *, Span> instance_site_; // 在哪里实例化的（实例里的报错带 note）
    llvm::DenseMap<const NamedType *, Span> type_site_;
    std::set<const Node *> warned_templates_;
    // 接口（syntax.md 第 12.1 节）
    Type *self_type_ = nullptr;            // 接口的签名、默认实现的实例里 Self 是谁
    InterfaceType *iface_ctx_ = nullptr;   // 正在查的默认实现属于哪个接口
    llvm::DenseMap<const hir::Function *, Type *> fn_self_;
    llvm::DenseMap<const hir::Function *, InterfaceType *> fn_iface_;
    std::map<std::tuple<const Node *, InterfaceType *, Type *>, hir::Function *> defaults_;
    // 类型声明上的属性（@derive……）：解析完这个类型时用；at 是报"用在不对的类型上"的位置（类型的名字）
    struct TypeAttrs {
        llvm::ArrayRef<Attr> attrs;
        Span at;
    };
    llvm::DenseMap<const NamedType *, TypeAttrs> type_attrs_;
    llvm::DenseMap<const hir::Expr *, BitField> bit_fields_; // 读 packed struct 的字段、@flags 的一位得到的值 → 它从哪来
    llvm::DenseMap<const StructType *, std::vector<std::pair<size_t, const Attr *>>> delegates_; // 字段上的 @delegate：第几个字段
    std::vector<LambdaFrame> frames_;                           // 正在查的 lambda（一层套一层）
    llvm::DenseMap<const hir::Local *, unsigned> local_frames_; // 局部变量在第几层声明的（0 是函数本身）
    llvm::DenseMap<const hir::Function *, hir::Function *> thunks_; // 具名函数交给 Fn 的转接函数
    llvm::DenseMap<const hir::Function *, hir::Function *> thunk_target_; // 反过来：转接函数 → 它转给的（LSP 的索引）
    unsigned lambda_count_ = 0;
    std::deque<PasteFrame> pastes_; // 正在贴的 inline fn（一层套一层；deque：块里又贴的不让拿着的引用失效）
    llvm::DenseMap<const hir::Local *, hir::Expr *> const_inits_; // 初值是常量的 const 局部变量（编译期也能读）
    llvm::DenseMap<const hir::Local *, hir::Expr *> ct_values_;   // inline for 的编译期捕获：用到的地方直接是这个常量
    llvm::DenseMap<hir::Function *, Type *> type_fn_results_;     // 类型函数的实例→造出的类型（在实例所在的模块里记）
    llvm::DenseSet<hir::Function *> making_types_;                  // 正在跑的类型函数（自己用到自己时报）
    size_t ct_error_mark_ = SIZE_MAX;                               // 这个函数体里 #compile_error 报完时的诊断条数（后面连带的去掉）
    llvm::DenseMap<hir::Local *, unsigned> ct_vars_;                // 类型函数以外的 comptime var → 声明在几层运行时的循环 / 分支里（值在 ct_values_）
    unsigned runtime_depth_ = 0;                                    // 正在查的代码套在几层运行时的循环 / 分支里
    std::map<const Node *, unsigned> string_args_;                  // 泛型模板 → 实例的字符串实参编到第几个（符号名里的 s1、s2）
    llvm::StringMap<Symbol> auto_syms_;       // index.bsl 的 auto import：这个文件夹和子文件夹的文件不写 import 就有
    struct Glob {
        unsigned unit;
        const ImportDecl *decl;
        bool used;
    };
    std::vector<Glob> globs_;                 // import x.*
    bool exporting_globs_ = false;            // 正在经 pub import x.* 找转出的名字（互相转出时不绕圈）
    std::set<std::string> ambiguous_;         // 报过歧义的名字
    std::vector<hir::Local *> fn_locals_;     // 这个函数里有名字的局部变量和捕获（S103）
    std::vector<hir::Local *> owned_locals_;  // 类型有 deinit 的局部变量（S106）
    llvm::DenseMap<const NamedType *, NamedType *> outer_types_; // 套在类型里的类型 → 外面那个（Mutex.Guard → Mutex）
    std::vector<ReleaseDefer> release_defers_; // 作用域里活着的 defer x.deinit(…)（出块时截掉）

    // ------------------------------------------------------------ 模块：收集名字、import、别的模块的名字、命名约定（S107）、对外的入口和单元测试（check/module.cpp）

    void collect();
    void new_test(const TestDecl *t);
    void import(const ImportDecl *imp);
    void add_symbol(StringRef name, Span span, Symbol s);
    void add_symbol(llvm::StringMap<Symbol> &space, StringRef name, Span span, Symbol s);
    Symbol *own_symbol(StringRef name);
    Symbol *lookup_symbol(StringRef name, Span at = {});
    Symbol *pick_exported(llvm::ArrayRef<unsigned> units, StringRef name, Span at, const char *verb);
    std::string display_of(unsigned unit) const;
    Symbol *export_symbol(StringRef name, Span at, bool quiet, StringRef shown = {});
    Symbol *auto_symbol(StringRef name);
    void warn_imports();
    void warn_docs();
    void removed_forms();
    Diag *style(Span span, const llvm::Twine &message);
    void same_name_field(const InitItem &it);
    void same_type_twice(const VarDecl *v, Type *t);
    void unsupported(Span span, StringRef message); // S005：basalt 里没有的写法，message 说改成怎么写
    void resolve(Symbol &s);
    void resolve_symbol(Symbol &s);
    Symbol *module_named(const Node *n);
    bool is_builtin_module(const Node *n);
    hir::Expr *builtin_member(StringRef name, Span span, Span name_span);
    Type *builtin_type(StringRef name);
    Symbol *module_member(const Symbol &m, const Node *path, StringRef name, Span span, bool quiet = false);
    hir::Function *use(hir::Function *fn);
    hir::Global *use(hir::Global *g);
    std::string symbol_name(StringRef name, NamedType *owner) const;
    void note_error(StringRef name);
    void check_name(StringRef name, Span span, const char *what, bool pascal);
    bool looks_like_type(const Node *n); // 模块里 const X = 值 的值按写法像不像类型（查名字用）
    Diag *warn(StringRef code, Span span, const llvm::Twine &message); // 不报（同一个模板的后面的实例）时是空
    Diag *weak_warn(StringRef code, Span span, const llvm::Twine &message); // 弱警告（Severity::hint），规矩同 warn
    Span whole_lines(Span s) const; // s 所在的行里只有它时扩到整行（删掉的改法连换行一起删）
    std::pair<u32, std::string> next_line(Span s) const; // s 结尾那一行的下一行的开头、s 开头那一行的缩进（在后面插一句的改法用）
    void check_error_name(StringRef name, Span span);

    // ------------------------------------------------------------ 声明的解析：类型的字段 / 枚举成员 / 联合变体、类型里的声明、函数的签名、全局变量（check/resolve.cpp）

    ErrorSetType *error_set(const ErrorSetExpr *es, std::string display);
    NamedType *new_named(const ContainerTypeExpr *decl, StringRef name, Span name_span);
    void resolve_named(NamedType *t);
    static bool has_member(const NamedType *t, StringRef n);
    void resolve_decls(NamedType *t);
    void register_member_vars(NamedType *t);
    bool type_member_declared(NamedType *t, StringRef name);
    Symbol *type_member(NamedType *t, StringRef name);
    void resolve_member(NamedType *t, Symbol &s);
    Type *alias_type(const Node *n);
    bool literal_only(const Node *n); // 只解析声明时能算的编译期值：字面量、泛型实例绑的值和它们的运算
    static APInt to128(const APInt &v, const Type *t);
    void resolve_members(EnumType *et);
    void resolve_variants(UnionType *ut);
    void resolve_fields(StructType *st);
    void packed_layout(StructType *st);
    static unsigned packed_bits(const Type *t);
    bool contains_by_value(Type *t, NamedType *self);
    hir::Function *new_function(const FnDecl *f, NamedType *owner, bool listed = true);
    hir::Function *method_of(const NamedType *t, StringRef name);
    void resolve_signature(hir::Function *fn);
    void resolve_global(Symbol &s, NamedType *owner);

    // ------------------------------------------------------------ 泛型和接口：实例化、按实参推断、where 约束，接口的满足、接口值和函数表、默认实现（syntax.md 第 12 节）（check/generics.cpp）

    InterfaceType *new_interface(const InterfaceExpr *ie, StringRef name);
    FnType *iface_sig(InterfaceType *it, const InterfaceMethod &m, Type *t);
    FnType *sig_with_self(InterfaceType *it, const FnDecl *f, Type *t);
    Symbol *member_here(StringRef name);
    static bool same_sig(const FnType *have, const FnType *want);
    bool satisfies(Type *t, InterfaceType *it, std::string &why);
    static bool mentions_self(const Node *n);
    static std::string runtime_problem(const InterfaceType *it);
    hir::Expr *make_iface(hir::Expr *e, InterfaceType *it, const AsExpr *n);
    hir::Expr *make_iface_at(hir::Expr *e, InterfaceType *it, Span at, StringRef shown, Span value = {});
    hir::Function *iface_default(InterfaceType *it, size_t index, Type *t);
    hir::Function *default_for(Type *t, StringRef name);
    hir::Function *iface_static_call(InterfaceType *it, const Field *f, const Call *n, std::vector<hir::Expr *> &args);
    hir::Expr *iface_method_call(InterfaceType *it, hir::Expr *v, const Field *f, const Call *n);
    Binding *bound(StringRef name);
    static bool is_type_kw(const Node *n);
    static bool has_infer(const Node *n);
    static bool is_generic_fn(const FnDecl *f);
    static bool compile_time_param(const Param &p);
    std::string binding_text(const Binding &b, bool key);
    std::string args_text(const std::vector<Binding> &args, bool key);
    hir::Expr *comptime_value(hir::Expr *e, Span at);
    std::string const_text(const hir::Expr *e, bool key);
    Type *instantiate_type(Symbol &s, llvm::ArrayRef<Node *> args, Span at);
    Type *type_instance(const VarDecl *v, std::vector<Binding> given, Span at);
    void infer(const Node *pat, Type *t, Env &env, const std::set<std::string> &vars);
    static void infer_vars(const Node *n, std::vector<std::string> &out);
    Env *lookup_type_env(const NamedType *t) const;
    const VarDecl *instance_ctor(const NamedType *t) const;
    hir::Expr *generic_call(Symbol &s, const Call *n, std::vector<hir::Expr *> self_args);
    hir::Expr *generic_call(const FnDecl *f, unsigned unit, NamedType *owner, const Call *n, std::vector<hir::Expr *> self_args);
    const FnDecl *generic_method(const NamedType *t, StringRef name);
    hir::Expr *generic_method_call(NamedType *st, const FnDecl *f, const Call *n, hir::Expr *base, Span recv_span);
    Type *type_in(NamedType *owner, const Node *n);
    // seed：先放进绑定里的（占位的实例给推断变量 $T 的占位类型）
    hir::Function *fn_instance(const FnDecl *f, NamedType *owner, const std::vector<Binding> &fixed, const std::vector<hir::Expr *> &args, Span at,
                               llvm::function_ref<Type *(size_t, const std::vector<Type *> &)> lambda_ret = nullptr, const Env *seed = nullptr);
    Type *placeholder_type(StringRef name);
    Binding placeholder_binding(const Param &p, NamedType *owner);
    void placeholder_fn(const FnDecl *f, NamedType *owner);
    void force_members(NamedType *t, llvm::DenseSet<const NamedType *> &seen);
    Type *lambda_body_type(const Lambda *lam, const std::vector<Type *> &ps);
    void drop_trial_fns(size_t from);
    Type *type_of_expr(const BuiltinCall *b);
    hir::Expr *type_query(StringRef name, Type *t, Span s);
    hir::Expr *default_arg(hir::Function *fn, size_t index, Type *type);

    // ------------------------------------------------------------ 类型表达式、常量、隐式转换（coerce / unify）、能赋值能取地址的位置（check/types.cpp）

    Type *resolve_type(const Node *n);
    static bool is_constant(const hir::Expr *e);
    std::optional<APInt> const_int(const hir::Expr *e);
    static APInt min_of(const IntType *t);
    static APInt max_of(const IntType *t);
    static bool fits(const APInt &v128, const IntType *t);
    static bool int_widens(const IntType *from, const IntType *to);
    static bool int_fits_float(const IntType *from, const FloatType *to);
    hir::Expr *coerce(hir::Expr *e, Type *to);
    bool unify(hir::Expr *&a, hir::Expr *&b, Span op_span);
    static Type *unified_type(const hir::Expr *a, const hir::Expr *b);
    static bool is_place(const hir::Expr *e);
    static bool is_mutable(const hir::Expr *e);
    hir::Expr *addr_of(hir::Expr *place, Span span);

    // ------------------------------------------------------------ 函数体和语句：作用域和局部变量、赋值、解构、捕获、scope 变量和 take、io.print（check/stmts.cpp）

    hir::Local *find_local(StringRef name);
    hir::Local *declare_local(StringRef name, Span span, Type *type, bool is_mut);
    void mark_used_in(const Node *n);
    hir::Local *hidden_local(StringRef name, Type *type, Span span, bool is_mut);
    void check_body(hir::Function *fn);
    void check_body_inner(hir::Function *fn);
    void reach_stmt(hir::Stmt *s);
    void reach_expr(hir::Expr *e);
    void check_test(hir::Function *fn, const TestDecl *t, size_t index);
    u32 table_case(hir::Function *fn, const For *f, hir::Block *body);
    void finish_body(hir::Function *fn, Span body_span, StringRef name);
    void warn_locals(hir::Function *fn);
    void push_stmts(hir::Block *b, llvm::ArrayRef<Node *> stmts);
    void push_stmt(hir::Block *b, const Node *n);
    hir::Block *block(const Block *n);
    hir::Stmt *branch(const Node *n);
    hir::Stmt *stmt(const Node *n);
    hir::Stmt *make_return(Span span, hir::Expr *v);
    hir::Stmt *expr_stmt(hir::Expr *e, Span span);
    hir::Stmt *local_var(const VarDecl *v);
    static std::optional<hir::BinOp> compound_op(Tok k);
    hir::Stmt *assign(const Assign *a);
    hir::Expr *capture_subject(hir::Expr *o, const Node *cond, const Capture &c, hir::Block *pre, hir::Expr *&payload);
    hir::Expr *cond_capture(const Node *cond, const Capture *c, const Capture *else_c, hir::Block *pre, hir::Expr *&payload, hir::Expr *&err);
    void bind_capture(const Capture &c, hir::Expr *payload, hir::Block *into, bool mut = false);
    void type_hint(Span name, Type *t);
    void declare_failed(const Capture &c);
    void destructure(const Capture &c, hir::Expr *v, hir::Block *into, bool mut = false);
    void destructure_var(hir::Block *out, const VarDecl *v);
    hir::Stmt *destructure_assign(const AnonInit *pat, const Assign *a);
    hir::Block *capture_body(const Node *body, const Capture &c, hir::Expr *payload, const Node *cont = nullptr, hir::Stmt **cont_out = nullptr);
    hir::Stmt *print(const Call *c, const Field *f);

    // ------------------------------------------------------------ 控制流：while / for、switch（syntax.md 第 7、11 节）、break / continue 的去处、走不走得到（check/control.cpp）

    LoopEntry *find_loop(StringRef label, Span span, bool is_break);
    hir::Stmt *while_loop(const While *w);
    hir::Stmt *for_loop(const For *f);
    static bool ends_flow(const Node *n);
    hir::Expr *switch_value(const Switch *sw, Type *expected);
    std::optional<APInt> switch_const(const Node *n, Type *st, unsigned bits);
    static bool covers_all(std::vector<std::pair<APInt, APInt>> v, unsigned bits, bool sg);
    hir::Expr *capture_payload(const Capture &c, UnionType *ut, bool usable, const std::vector<unsigned> &variants, hir::Expr *subj);
    hir::Stmt *switch_lower(const Switch *sw, hir::Local *result, bool infer = false);
    bool diverges(const hir::Stmt *s);
    bool terminates(const hir::Stmt *s);
    bool has_break_in(const hir::Expr *e, const hir::WhileStmt *target);
    bool has_break(const hir::Stmt *s, const hir::WhileStmt *target);

    // ------------------------------------------------------------ 给 LSP 的：索引和补全的探针（check/index.cpp）

    void index_expr(const Node *n, const hir::Expr *e);
    void index_type(Span use, const Symbol *s);               // 名字指到一个类型 / 类型构造器（类型的位置、Vec2.zero() 的 Vec2、List(u8) 的 List）
    void index_member(Span use, Type *t, StringRef name, bool shorthand = false); // 字段 / 枚举成员 / 联合变体的名字（.x = 1、.red、Color.red、s.circle、模式里的 .x）
    void index_import(const Symbol &alias);                    // import .geo.{Vec2} 的 Vec2：指到目标模块里的声明
    void index_binding(Span use, StringRef name, const Binding &b); // 泛型里的 T、编译期参数 n：指到参数
    void index_builtin(Span use, std::string detail, SymbolKind kind, Span decl = {}); // 没有声明的名字（len、builtin.os、error.x）
    void index_iface_method(Span use, const InterfaceType *it, const InterfaceMethod &m);
    void index_param_decl(const Param &p, Binding &b);           // 编译期参数的声明：记下它在哪（b.decl）、着色
    void index_alias_decl(const VarDecl *v, Type *t);            // const Item = T; 的 Item：按别名的类型着色
    void name_instance(Type *t, StringRef name);                 // const RwLock = RwLockOf(true);：本模块的泛型实例记下这个名字（导出 C 用）
    // const dot = F.dot; / const area = geo.area;：右边写的是一个函数时给出它（模块里的给符号、类型里的给函数），不是给空（不报错）
    struct FnAlias {
        Symbol *sym = nullptr;
        hir::Function *fn = nullptr;
    };
    FnAlias alias_fn(const Node *n);
    void index_type_fn(const Node *callee, const FnDecl *fd);    // 调类型函数（CLong(true)、Item(J)）：名字指到函数
    Span name_in(Span span, StringRef name);                     // span 里的名字（在开头或末尾）
    // 编译期就知道走不到、不查的代码（别的平台、别的类型的那支）：里面的名字算用过；LSP 再试着查一遍只要索引（shadow_check）
    void skipped(const Node *n);
    // S031：局部的地址交出函数（safety.md 第 2 节，只认明显的）
    const hir::Local *escaping_local(const hir::Expr *e);
    const hir::Local *place_local(const hir::Expr *p);
    void check_escape(const hir::Expr *v, Span at, const hir::Expr *target);
    std::string escape_key(const hir::Expr *target);
    std::function<void(hir::Function *)> *reach_visit_ = nullptr; // 不空时 reach_* 只把走到的函数交给它（算运行时走得到的），不改按需检查的状态
    std::vector<ReleaseHint> release_hints_;
    void note_release_hints(llvm::ArrayRef<Node *> stmts);
    void warn_release_hints();
    bool resource_type(Type *t);                 // 有 deinit（S106 / S112 / S113）
    const char *copied_from(const hir::Expr *e); // 值是从别处（字段、元素、*p、全局、别的局部变量）复制来的：说是哪种；新拿到的给空
    void queue_body(hir::Function *fn); // 排进这个模块要查的体（试查时排的记进 W.shadow_fns）
    void make_versions(hir::Function *fn); // @target(.{ … })：造各个版本、排它们的体；fn 成了分派
    hir::Expr *builtin_receiver(hir::Expr *base, Span at);          // 内建类型的方法的接收者（切片；数组取成整个的切片）
    Symbol *builtin_method(const Type *recv, StringRef name);        // 内建类型的方法：std 固定的模块里的函数
    void method_form_style(const Symbol &s, const Call *n);          // str.trim(s) 写成 s.trim()（S114）
    void seq_chain_style(const Call *n, const Field *f);             // seq 的链能写成查询的（S114）
    static bool cpu_feature_known(StringRef name); // #cpu_supports、@target(.{ … }) 认的特性名（compiler-rt 的 __cpu_model 里有的）
    unsigned vector_bits() const;                  // 正在查的函数的目标上一个向量寄存器几位（#lanes）
    size_t version_mark_ = 0;                      // 多版本的体：查第一个版本前的诊断数（查完最后一个去掉重复的）
    void shadow_check(const Node *n, const std::vector<std::pair<const Capture *, Type *>> &captures = {});
    void shadow_expr(const Node *n); // 同 shadow_check，查的是一个表达式
    void index_callee(const Node *callee); // 出错的调用：被调的函数名（f、mod.f）照样指到声明
    unsigned fallback_depth_ = 0;          // check() 里出错的调用再试查实参套了几层
    bool probing(StringRef name) const; // 这个名字是补全的探针（还没碰到过）
    void probe_add(StringRef label, SymbolKind kind, std::string detail, Span decl = {});
    void probe_symbol(StringRef name, Symbol &s);
    void probe_names(bool types_only);
    void probe_module(const Symbol &m);
    void probe_type(Type *t, bool on_type);

    // ------------------------------------------------------------ 表达式：名字、字段、下标和切片、调用、try / catch / orelse、?. 链（第 9 节）、if 当值、字面量初始化（check/exprs.cpp）

    hir::Expr *expr(const Node *n, Type *expected);
    hir::Expr *error_expr(Span s);
    hir::Expr *check(const Node *n, Type *expected);
    hir::Expr *check_node(const Node *n, Type *expected);
    hir::Expr *int_lit(const IntLit *n, Type *expected);
    hir::Expr *ident(const Ident *n, Type *expected = nullptr);
    Type *as_type_name(const Node *n);
    Symbol *ctor_symbol(const Node *n);
    hir::Expr *field(const Field *n, Type *expected = nullptr);
    hir::Expr *member_of(hir::Expr *base, StringRef name, Span span, Span name_span);
    hir::Expr *enum_lit(const EnumLit *n, Type *expected);
    static NamedType *decl_target(Type *expected);
    static bool yields(Type *r, NamedType *nt);
    hir::Expr *decl_const(NamedType *nt, const EnumLit *n);
    hir::Function *decl_fn(const EnumLit *el, Type *expected);
    static std::string flag_names(const EnumType *et);
    hir::Expr *enum_member(EnumType *et, StringRef name, Span span);
    hir::Expr *union_void(UnionType *ut, StringRef name, Span span);
    hir::Expr *usize_index(const Node *n);
    hir::Expr *index(const Index *n);
    hir::Expr *slice(const SliceExpr *n);
    hir::Expr *call(const Call *n, Type *expected = nullptr);
    hir::Expr *try_expr(const Try *n, Type *expected = nullptr);
    hir::Expr *catch_expr(const Catch *n, Type *expected = nullptr);
    static bool is_fn_box(const Node *n) { return isa<BuiltinCall>(n) && cast<BuiltinCall>(n)->name == "fn_box"; }
    hir::Expr *orelse(const Binary *n);
    Type *peer_slice(Type *payload, const hir::Expr *rhs); // orelse / catch 的结果类型（[]T 和 []const T 合成 []const T）
    const Field *pending_opt_link(const Node *n) const;
    hir::Expr *opt_chain(const Node *n, const Field *link);
    hir::Expr *field_base(const Field *f);
    hir::Expr *if_expr(const If *n, Type *expected);
    hir::Expr *init(Type *t, llvm::ArrayRef<InitItem> items, Span span);
    llvm::SmallVector<InitItem, 8> shorthand(llvm::ArrayRef<InitItem> items);
    hir::Expr *untyped_constant(hir::Expr *e, Span at);
    hir::Expr *bound(const Node *n, hir::Expr *&base, hir::Block *pre);
    hir::Expr *global_ref(hir::Global *g, Span at);
    hir::Expr *src_value(Span s);
    hir::Expr *unwrap_error(const UnwrapError *n);
    hir::Expr *concat(const Binary *n);
    hir::Expr *where_mask(const BuiltinCall *b, Span s);
    struct MaskFrame {
        hir::Local *mask; // 这一层的掩码（和外层的与过）
        VectorType *vt;
    };
    std::vector<MaskFrame> masks_; // 正在查的 #where 的块（里面的赋值按掩码逐个分量地写）
    hir::Expr *swizzle(hir::Expr *base, VectorType *vt, StringRef name, Span name_span, Span span);
    hir::Expr *call_default(hir::Function *fn, size_t index, Type *type, Span call);

    // ------------------------------------------------------------ 运算符：算术、比较、移位、as、in，和运算符重载（syntax.md 第 6 节）（check/operators.cpp）

    static std::optional<hir::BinOp> arith_op(Tok k);
    static std::optional<hir::CmpOp> cmp_op(Tok k);
    bool arith_ok(hir::BinOp op, Type *t, Span span);
    hir::Expr *shift_amount(hir::Expr *e, Type *lhs, bool saturating = false);
    hir::Expr *fold_untyped(hir::BinOp op, hir::IntConst *a, hir::IntConst *b, Span span);
    static bool is_operator_name(StringRef name);
    static StringRef op_word(StringRef op, size_t nparams);
    void add_operator(NamedType *t, const FnDecl *f);
    void name_overloads(NamedType *t);
    bool converts(hir::Expr *e, Type *to);
    hir::Expr *self_arg(hir::Expr *base, Type *self_t, NamedType *st, Span at, StringRef what, bool *no_self);
    static NamedType *op_type(Type *t, std::initializer_list<StringRef> names);
    static bool ptr_to(Type *p, Type *t);
    hir::Function *pick_op(NamedType *t, StringRef name, llvm::ArrayRef<hir::Expr *> args);
    static Type *only_param(NamedType *t, StringRef name, size_t n, size_t i);
    static bool needs_type(const Node *n);
    hir::Expr *op_operand(const Node *n, NamedType *t, StringRef name, size_t nargs, size_t i);
    hir::Expr *call_op(hir::Function *f, llvm::ArrayRef<hir::Expr *> args, Span span);
    hir::Expr *no_op(NamedType *t, StringRef name, Span at, hir::Expr *other);
    hir::Expr *op_binary(StringRef name, hir::Expr *a, const Node *rhs, hir::Expr *b, Span span, Span op_span);
    hir::Expr *op_compare(Tok k, hir::Expr *a, const Node *rhs, Span span, Span op_span);
    hir::Expr *op_unary(StringRef name, NamedType *t, hir::Expr *e, Span span);
    hir::Expr *op_index(NamedType *t, hir::Expr *base, const Index *n);
    hir::Expr *op_slice(NamedType *t, hir::Expr *base, const SliceExpr *n);
    hir::Stmt *op_assign(const Assign *a, hir::Expr *lhs, NamedType *t);
    hir::Expr *in_expr(const InExpr *n);
    hir::Expr *binary(const Binary *n, Type *expected);
    hir::Expr *unary(const Unary *n, Type *expected);
    hir::Expr *slice_literal(const AnonInit *ai, SliceType *st, Span at);
    hir::Expr *as_expr(const AsExpr *n);

    // ------------------------------------------------------------ 向量和矩阵（syntax.md 第 6.2、6.3 节，check/vectors.cpp）

    Type *vector_type(const BuiltinCall *b);
    hir::Expr *splat(hir::Expr *x, VectorType *vt, Span s);
    hir::Expr *broadcast(hir::Expr *x, VectorType *vt);
    hir::Expr *vector_binary(hir::BinOp op, hir::Expr *a, hir::Expr *b, Span s, Span op_span);
    hir::Expr *mat_mul(hir::Expr *a, hir::Expr *b, Span s, Span op_span);
    hir::Expr *vector_compare(hir::CmpOp op, hir::Expr *a, hir::Expr *b, Span s, Span op_span);
    hir::Expr *vector_cast(hir::Expr *e, Type *to, Span s);
    hir::Expr *vector_index(hir::Expr *base, const Index *n);
    hir::Expr *vector_builtin(const BuiltinCall *b);

    // ------------------------------------------------------------ 属性和按字段生成（syntax.md 第 4.1、5.2、5.3、12.2 节）：@derive、@delegate、@flags、packed struct、@layout，元组和编译器造的结构体（check/attrs.cpp）

    static bool pure(const hir::Expr *e);
    hir::Expr *hoist(hir::Expr *e, hir::Block *pre, const char *name = "__tmp");
    hir::Expr *with_pre(hir::Block *pre, hir::Expr *e);
    hir::Expr *anon_literal(const AnonInit *a);
    hir::Expr *struct_eq(Tok k, hir::Expr *a, const Node *rhs, Span span, Span op_span);
    hir::Expr *value_eq(hir::Expr *x, hir::Expr *y, Span span);
    hir::Expr *fields_eq(StructType *st, hir::Expr *a, hir::Expr *b, Span span, llvm::function_ref<void(size_t)> bad);
    hir::Expr *value_lt(hir::Expr *x, hir::Expr *y, Span span);
    hir::Expr *fields_lt(StructType *st, hir::Expr *a, hir::Expr *b, Span span, llvm::function_ref<void(size_t)> bad);
    hir::Expr *hash_of(hir::Expr *x, Span span, hir::Block *pre);
    hir::Expr *fields_hash(StructType *st, hir::Expr *x, Span span, hir::Block *pre, llvm::function_ref<void(size_t)> bad);
    static bool known_attr(StringRef n);
    void other_attr(const Attr &a, const char *site);
    void allow_attr(const Attr &a);
    void collect_allows();
    bool allowed(StringRef code, Span span) const;
    std::optional<std::string> attr_string(const Attr &a);
    unsigned attr_align(const Attr &a);
    const std::string *deprecation(const Attr &a);
    void deprecated_use(const std::string *why, StringRef name, Span at);
    const std::string *deprecated_decl(const void *decl) const;
    const std::string *member_attrs(llvm::ArrayRef<Attr> attrs, const char *site);
    void fn_attrs(hir::Function *fn, const FnDecl *f);
    void global_attrs(hir::Global *g, const VarDecl *v);
    bool has_type_attr(const NamedType *t, StringRef name) const;
    void apply_type_attrs(NamedType *t);
    void derive(NamedType *t, const Attr &a, Span decl_span);
    void derive_deinit(StructType *st);
    void apply_delegates(StructType *st);
    void forward_fn(StructType *st, size_t fi, const std::string &name, hir::Function *target);
    hir::Function *synth_fn(NamedType *t, StringRef name, llvm::ArrayRef<std::pair<const char *, Type *>> params, Type *ret);
    hir::Expr *param_ref(hir::Function *fn, size_t i);
    void set_body(hir::Function *fn, hir::Block *pre, hir::Expr *value);
    static EnumType *flags_enum(Type *t);
    static StructType *packed_struct(Type *t);
    IntType *bits_type(Type *t);
    hir::Expr *uconst(IntType *w, const APInt &v, Span s);
    hir::Expr *uconst(IntType *w, u64 v, Span s);
    hir::Expr *bin(IntType *w, hir::BinOp op, hir::Expr *a, hir::Expr *b, Span s);
    hir::Expr *to_bits(hir::Expr *v, IntType *w);
    hir::Expr *from_bits(hir::Expr *x, Type *ft, unsigned off, Span s);
    hir::Expr *bits_back(hir::Expr *x, Type *t, Span s);
    hir::Expr *bit_read(hir::Expr *base, Type *ft, unsigned off, bool is_flag, Span s);
    hir::Stmt *bit_assign(const Assign *a, const BitField &bf);
    hir::Expr *packed_value(StructType *st, const std::vector<hir::Expr *> &fields, Span s);
    hir::Expr *flags_value(EnumType *et, llvm::ArrayRef<InitItem> items, Span s);
    void layout_attr(NamedType *t, const Attr &a, Span at);
    void gpu_layout_attr(StructType *st, u8 rule, Span at);
    static bool byte_packable(const Type *t);
    static bool unaligned_place(const hir::Expr *e);

    // ------------------------------------------------------------ 编译期（syntax.md 第 16 节）：comptime 求值（comptime.cpp 解释 HIR）、内建、反射、inline for、类型函数、#expect（check/meta.cpp）

    std::string source_text(Span s) const;
    // 索引里记一个声明（index.cpp）：span 是声明的那一段，名字在它开头（参数 x: T、字段）或结尾（捕获 *x）
    void index_decl(Span span, StringRef name, SymbolKind kind, bool is_mut = false);
    void index_decl(NamedType *t);
    // import 的路径：前面几段是模块（包、文件夹），最后一段和别名是模块时（last_is_module）也是；着成名字空间
    void index_import_path(const ImportDecl *imp, bool last_is_module, unsigned target = kNoUnit);
    // 位置 s 前面（跳过空白）紧挨着的 what：给改法找没进语法树的记号（'?.'、'*'、'take'）；没有时 file 是 0
    Span text_before(Span s, StringRef what) const;
    Type *expect_type();
    static hir::ExpectKind expect_kind(const Type *t);
    hir::Expr *expect(const BuiltinCall *b);
    hir::Expr *expect_error(const BuiltinCall *b);
    ComptimeHooks hooks();
    hir::Expr *fold(hir::Expr *e, Span at);
    static bool calls_function(const hir::Expr *e);
    bool ensure_body(hir::Function *fn);
    Suspended suspend();
    void resume(Suspended &s);
    hir::Expr *builtin(const BuiltinCall *b, Type *expected = nullptr);
    hir::Expr *builtin_inner(const BuiltinCall *b, Type *expected);
    hir::Expr *ir_builtin(const BuiltinCall *b);
    hir::Expr *atomic_builtin(const BuiltinCall *b);
    hir::Expr *zero_value(Type *t, Span s);
    void loop_attrs(hir::WhileStmt *w, llvm::ArrayRef<Attr> attrs);
    hir::Stmt *tail_return(const BuiltinCall *b, Span span);
    hir::Stmt *iter_for(const For *f, hir::Expr *src, hir::Block *outer);
    void async_fn(hir::Function *fn);
    void need_frames(Span at);
    StructType *stream_promise(Type *t, Type **item);
    hir::Stmt *await_for(const For *f, hir::Block *outer);
    Type *error_union_type(const Node *set_node, const Node *payload);
    static Type *body_ret(const hir::Function *fn);
    hir::Expr *await_expr(const Await *n);
    hir::Expr *await_awaiter(hir::Expr *x, const Await *n);
    hir::Expr *query_gen(const Query *q);
    unsigned live_defers_ = 0; // 这里出去时要跑的 defer / scope 的释放有几个（#tail 要它是 0）

    // ------------------------------------------------------------ 插值字符串：fmt.Interp、#write 展开、洞的格式（check/format.cpp）

    static bool is_interp(const Type *t);
    static bool takes_interp(const FnDecl *f);
    Symbol *std_decl(StringRef module, StringRef name);
    bool parse_spec(StringRef s, Span at, FmtSpec &out);
    hir::Expr *spec_value(const FmtSpec &ps, Span at);
    hir::Expr *format_hole(hir::Expr *v, const FmtSpec &ps, Span at, llvm::function_ref<hir::Expr *()> writer);
    hir::Expr *write_interp(const BuiltinCall *b);
    bool resolve_writer(hir::Expr *w, Span w_span, WriteChain &c);
    void open_chain(WriteChain &c, Span at);
    void chain_step(WriteChain &c, hir::Expr *call);
    void chain_text(WriteChain &c, StringRef text, Span s);
    void chain_bytes(WriteChain &c, hir::Expr *bytes);
    hir::Expr *chain_writer(WriteChain &c);
    void chain_hole(WriteChain &c, hir::Expr *v, const FmtSpec &ps, Span at);
    hir::Expr *close_chain(WriteChain &c);
    void derive_format(StructType *st, Span decl_span);

    // ------------------------------------------------------------ 查询写法：展开成循环、into list / map、orderby（check/query.cpp）

    Checker *std_mod(StringRef prefix);
    NamedType *std_instance(StringRef module, StringRef name, std::vector<Type *> args, Span at);
    hir::Expr *method_call(hir::Expr *recv, StringRef name, std::vector<hir::Expr *> args, Span at);
    bool query_source(QueryRun &r, const QueryClause &c, hir::Block *out, llvm::function_ref<void(hir::Block *)> inner);
    void query_clauses(QueryRun &r, size_t i, size_t last, hir::Block *out);
    hir::Expr *query_select(const Query *q);
    hir::Stmt *query_for(const For *f, const Query *q);
    hir::Expr *query_value(const Query *q);
    hir::Expr *query_aggregate(const Query *q);
    Symbol *glob_export(StringRef name, Span at);
    hir::Expr *c_vararg(const Node *n);
    hir::Expr *tuple_match(const Node *item, StructType *tt, hir::Expr *subj, std::vector<int> &variants);
    hir::Expr *tuple_capture(const Capture &c, StructType *tt, hir::Expr *subj, const std::vector<int> &variants);
    hir::Stmt *comptime_local(const VarDecl *v);
    hir::Stmt *comptime_assign(const Assign *a, hir::Local *l);
    hir::Stmt *comptime_block(const Block *b, Span at);
    void new_comptime_block(const Comptime *c);
    void run_comptime_block(hir::Function *fn, const Comptime *c);
    hir::Function *order_fn(const QueryClause &oc, StructType *rec_t, const std::vector<std::string> &names, const std::vector<Span> &spans);
    hir::Expr *type_value(Type *t, Span s);
    Type *type_of_value(hir::Expr *e, Span at);
    Type *value_type(const Node *n);
    bool in_type_fn() const;
    hir::Expr *ct_known(hir::Expr *e);
    bool ct_leaves(const hir::Expr *e);
    const hir::StrConst *ct_string(const Node *n, StringRef what);
    const hir::StrConst *ct_istring(const IString *is, StringRef what);
    StructType *struct_field_type();
    hir::Expr *fields_of(Type *t, Span s, Span arg);
    hir::Stmt *inline_for(const For *f);
    bool elements_of(hir::Expr *e, Span at, hir::Block *pre, std::vector<hir::Expr *> &out);
    hir::Local *bind_inline_capture(const Capture &c, hir::Expr *v, hir::Block *into);
    Symbol *type_fn_symbol(const Node *n);
    hir::Expr *type_fn_result(hir::Function *inst, Span at);
    hir::Expr *make_type(const BuiltinCall *b, hir::MakeKind k);

    // ------------------------------------------------------------ 函数值（syntax.md 第 13 节）：Fn 和 lambda、函数的 thunk，inline fn 和尾随块（check/lambdas.cpp）

    FnType *fn_sig(const FnTypeExpr *ft);
    FnType *with_ctx(FnType *sig);
    hir::Expr *local_ref(hir::Local *l, Span s);
    hir::Expr *place_in(hir::Local *l, unsigned frame, Span s);
    BodyState save_body();
    void restore_body(BodyState &s);
    hir::Expr *lambda(const Lambda *n, Type *expected, const std::vector<hir::Local *> *keep = nullptr, hir::Function **out_fn = nullptr, StructType **out_ctx = nullptr);
    hir::Expr *fn_box(const BuiltinCall *b, Type *expected);
    hir::Expr *fn_free(const BuiltinCall *b);
    hir::Expr *fn_value(Symbol &s, const Ident *n, Type *expected);
    hir::Expr *fn_value_of(hir::Function *f, StringRef name, Span span, Type *expected);
    hir::Function *thunk_for(hir::Function *f);
    hir::Expr *call_value(hir::Expr *c, const Call *n);
    PasteFrame *paste_target();
    static bool wants_paste(const hir::Function *fn, const Call *n, size_t self_n);
    hir::Expr *paste_call(hir::Function *fn, const Call *n, std::vector<hir::Expr *> self_args, const std::vector<hir::Expr *> *pre = nullptr);
    hir::Expr *paste_in(hir::Function *fn, const Call *n, PasteArgs args, Checker *caller);
    hir::Expr *paste_body(PasteFrame &pf, const PastedBody &pb, const Call *n);
    hir::Expr *paste_block(const PastedBody &pb, const std::vector<hir::Expr *> &vals, Span at);
    // 在调用处查（贴进来的块、插值的洞）：同一个模块时换回调用处的作用域、循环、绑定；别的模块时交给调用处的 Checker（它停在调用处）
    template <class F> auto in_caller(PasteFrame &pf, F f) -> decltype(f(*this)) {
        if (pf.caller) {
            DepthGuard rt(pf.caller->runtime_depth_); // 贴进来的块跑几次要看 inline fn，当运行时的
            return f(*pf.caller);
        }
        DepthGuard rt(runtime_depth_);
        auto inner_scopes = std::move(scopes_);
        auto inner_loops = std::move(loops_);
        Env *inner_env = env_;
        NamedType *inner_struct = cur_struct_;
        scopes_ = pf.caller_scopes;
        loops_ = pf.caller_loops;
        env_ = pf.caller_env;
        cur_struct_ = pf.caller_struct;
        pf.in_block = true;
        auto r = f(*this);
        pf.in_block = false;
        scopes_ = std::move(inner_scopes);
        loops_ = std::move(inner_loops);
        env_ = inner_env;
        cur_struct_ = inner_struct;
        return r;
    }
    hir::Stmt *paste_return(PasteFrame &pf, const Return *r, Span span);
    static bool in_frame(const hir::Expr *p);
};

} // namespace bs::sema
