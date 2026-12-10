// 验证"C++ 的东西两边经 C 接口互相包成强类型调用"（用户 2026-12-09 提的；结论在 docs/llvm.md 第 6 节）：
//   basalt 调 C++：clang 进程内读 C++ 头文件，按点名的类、函数、模板实例自动生成 extern "C" 的转接层（构造 / 析构 / 方法 / 重载 /
//                  std::string / 异常转成错误码 / 虚函数接口由 basalt 实现），转接层也进程内编成 IR；C++ 对象按 clang 给的大小放在
//                  basalt 的栈上；不抛异常的方法也能不经转接层、按 C++ 的调用约定直接调（修饰过的名字）
//   C++ 调 basalt：basalt 导出 C 接口，生成一个 C++ 头文件把它们包成类（构造 / 析构对上 init / deinit）、std::span、std::expected
//   cpp_interop run   <clang> <out_dir>   O0 编、链、跑全部检查
//   cpp_interop lto   <clang> <out_dir>   C++ 都编成 IR 和 basalt 的链成一个模块 O2：转接层、模板、C++ 方法、C++ 调 basalt 内联掉没有
//   cpp_interop debug <clang> <out_dir>   lldb：调用栈从 basalt 进 C++、从 C++ 进 basalt
#include "cimport.h"

#include <llvm/Linker/Linker.h>

#include <regex>
#include <sstream>

using namespace spike;

// ---- 测试用的源码（程序自己写进 out_dir） ----

static const char *kReportH = R"C(#pragma once
#ifdef __cplusplus
extern "C" {
#endif
void report_i(const char *name, long long got, long long want);
void report_f(const char *name, double got, double want);
int report_failures(void);
#ifdef __cplusplus
}
#endif
)C";

static const char *kReportC = R"C(#include "report.h"
#include <math.h>
#include <stdio.h>
static int failures;
void report_i(const char *name, long long got, long long want) {
    if (got == want) printf("ok   %-52s %lld\n", name, got);
    else { printf("FAIL %-52s %lld, want %lld\n", name, got, want); failures++; }
}
void report_f(const char *name, double got, double want) {
    if (fabs(got - want) < 1e-6) printf("ok   %-52s %g\n", name, got);
    else { printf("FAIL %-52s %g, want %g\n", name, got, want); failures++; }
}
int report_failures(void) { printf("cpp_interop: %d failures\n", failures); return failures; }
)C";

// 一个只有 C++ 接口的"库"：类、重载、模板、std::string、异常、虚函数接口
static const char *kPhysicsHpp = R"CPP(#pragma once
#include <cstddef>
#include <memory>
#include <string>
#include <vector>
namespace phys {
struct Vec3 { float x, y, z; };
extern int live_bodies; // 活着的 Body 个数（看析构跑没跑）
class Body {
public:
    Body(std::string name, Vec3 pos);
    ~Body();
    const std::string &name() const noexcept;
    Vec3 position() const noexcept;
    void move(Vec3 d) noexcept;
    void move(float dx, float dy, float dz) noexcept;
    float kinetic(float speed) const noexcept;
    float mass = 1.0f;
private:
    std::string name_;
    Vec3 pos_;
};
class Listener {
public:
    virtual ~Listener() = default;
    virtual void on_step(int step, float dt) = 0;
};
class World {
public:
    explicit World(float gravity);
    ~World();
    Body &add(const std::string &name, Vec3 pos);
    void step(float dt); // dt <= 0 时抛 std::invalid_argument
    int body_count() const noexcept;
    float gravity() const noexcept;
    void set_listener(Listener *l) noexcept;
private:
    float gravity_;
    int steps_ = 0;
    Listener *listener_ = nullptr;
    std::vector<std::unique_ptr<Body>> bodies_;
};
template <class T> T clamp_to(T v, T lo, T hi) { return v < lo ? lo : (hi < v ? hi : v); }
template <class T> class Stack {
public:
    void push(T v) { items_.push_back(v); }
    T pop() { T v = items_.back(); items_.pop_back(); return v; }
    std::size_t size() const noexcept { return items_.size(); }
private:
    std::vector<T> items_;
};
} // namespace phys
)CPP";

static const char *kPhysicsCpp = R"CPP(#include "physics.hpp"
#include <stdexcept>
namespace phys {
int live_bodies = 0;
Body::Body(std::string name, Vec3 pos) : name_(std::move(name)), pos_(pos) { live_bodies++; }
Body::~Body() { live_bodies--; }
const std::string &Body::name() const noexcept { return name_; }
Vec3 Body::position() const noexcept { return pos_; }
void Body::move(Vec3 d) noexcept { pos_.x += d.x; pos_.y += d.y; pos_.z += d.z; }
void Body::move(float dx, float dy, float dz) noexcept { move(Vec3{dx, dy, dz}); }
float Body::kinetic(float speed) const noexcept { return 0.5f * mass * speed * speed; }
World::World(float gravity) : gravity_(gravity) {}
World::~World() = default;
Body &World::add(const std::string &name, Vec3 pos) {
    bodies_.push_back(std::make_unique<Body>(name, pos));
    return *bodies_.back();
}
void World::step(float dt) {
    if (dt <= 0) throw std::invalid_argument("dt must be positive");
    steps_++;
    for (auto &b : bodies_) b->move(0, -gravity_ * dt, 0);
    if (listener_) listener_->on_step(steps_, dt);
}
int World::body_count() const noexcept { return (int)bodies_.size(); }
float World::gravity() const noexcept { return gravity_; }
void World::set_listener(Listener *l) noexcept { listener_ = l; }
} // namespace phys
)CPP";

// 用户自己的 C++ 代码：经生成的 geo.hpp 调 basalt，写起来和普通的 C++ 库一样
static const char *kUseGeoCpp = R"CPP(#include "geo.hpp"
#include "report.h"
extern "C" void cpp_use_geo(void) {
    report_f("C++ -> basalt: geo::dist", geo::dist({0, 0, 0}, {3, 4, 0}), 5);
    {
        geo::ListU32 xs;
        for (uint32_t i = 1; i <= 100; i++)
            if (!xs.push(i)) report_i("C++ -> basalt: push failed", 1, 0);
        uint64_t sum = 0;
        for (uint32_t v : xs.items()) sum += v;
        report_i("C++ -> basalt: ListU32 sum over std::span", (long long)sum, 5050);
        report_i("C++ -> basalt: one basalt List alive inside the scope", bs_geo_live_lists, 1);
    }
    report_i("C++ -> basalt: ~ListU32 ran the basalt deinit", bs_geo_live_lists, 0);
    auto d = geo::parse_digit('7');
    report_i("C++ -> basalt: parse_digit('7') via std::expected", d ? *d : -1, 7);
    auto e = geo::parse_digit('x');
    report_i("C++ -> basalt: parse_digit('x') is Error::not_a_digit", !e && e.error() == geo::Error::not_a_digit, 1);
}
extern "C" float cpp_probe_dist(void) { return geo::dist({0, 0, 0}, {3, 4, 0}); }
)CPP";

// basalt 这边的源码：只给调试器看行号，IR 由下面直接生成
static const char *kCppBsl = R"BSL(// cpp_interop 的 basalt 源码：只给调试器看行号，IR 由 cpp_interop.cpp 直接生成
const phys = import cpp "physics.hpp" { Vec3, World, Body, Listener, Stack(i32), clamp_to(f32), clamp_to(i32), live_bodies };

pub export fn dist(a: Vec3, b: Vec3) f32 {
    const d = Vec3{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
    return #sqrt(d.x * d.x + d.y * d.y + d.z * d.z);
}

pub fn main() i32 {
    scope w = try phys.World.init(9.5);
    const ball = try w.add("ball", .{ .x = 0, .y = 10, .z = 0 });
    try w.step(1.0 / 60.0);
    w.step(-1.0) catch |e| report(e, phys.last_error());
    cpp_use_geo();
    return report_failures();
}
)BSL";

static const std::vector<std::string> kCxxDev = {"-O0", "-g", "-std=c++23"};
static const std::vector<std::string> kCxxRelease = {"-O2", "-std=c++23"};

// ---- 第一趟：读 C++ 头文件，生成转接层 ----

enum class What { pod, klass, iface, func, global, method };
struct CppImport {
    What what;
    std::string cpp; // C++ 里的名字；模板实例写下面 kInstantiations 里起的别名
    std::string bs;  // basalt 这边的名字（转接函数的前缀 bs_<bs>_）
};

// 相当于 basalt 的 `import cpp "physics.hpp" { … }`
static const std::vector<CppImport> kImports = {
    {What::pod, "phys::Vec3", "phys_Vec3"},
    {What::klass, "phys::World", "phys_World"},
    {What::klass, "phys::Body", "phys_Body"},
    {What::klass, "bs_inst_Stack_i32", "phys_Stack_i32"},
    {What::iface, "phys::Listener", "phys_Listener"},
    {What::func, "bs_inst_clamp_to_f32", "phys_clamp_to_f32"},
    {What::func, "bs_inst_clamp_to_i32", "phys_clamp_to_i32"},
    {What::global, "phys::live_bodies", ""},
    {What::method, "phys::World::gravity", ""}, // 不经转接层，按 C++ 的调用约定直接调
};

// import 里写的模板实例（Stack(i32)、clamp_to(f32)）转成 C++ 的点名，让 clang 实例化
static const char *kInstantiations = R"CPP(using bs_inst_Stack_i32 = phys::Stack<int>;
static_assert(sizeof(bs_inst_Stack_i32) > 0, "instantiate");
inline constexpr auto bs_inst_clamp_to_f32 = &phys::clamp_to<float>;
inline constexpr auto bs_inst_clamp_to_i32 = &phys::clamp_to<int>;
)CPP";

// 转接层的开头：错误码、字符串视图、最近一次异常的消息
static const char *kThunkPrelude = R"CPP(#include <cstddef>
#include <cstdint>
#include <exception>
#include <memory>
#include <new>
#include <string>
extern "C" {
typedef struct bs_str { const char *ptr; size_t len; } bs_str;
}
static std::string bs_cpp_error;
static void bs_set_error(const char *m) { bs_cpp_error = m; }
extern "C" bs_str bs_cpp_last_error(void) noexcept { return bs_str{bs_cpp_error.data(), bs_cpp_error.size()}; }
#define BS_CATCH                                                                                                \
    catch (const std::exception &e) { bs_set_error(e.what()); return 1; }                                      \
    catch (...) { bs_set_error("unknown C++ exception"); return 2; }
)CPP";

struct Generated {
    std::string text;         // physics_bs.cpp 的正文（转接层）
    ImportRequest req;        // 第二趟要拿的：转接函数、布局、函数指针类型、全局变量、直接调的方法
    std::vector<std::string> notes;
};

class ThunkGen : public clang::ASTConsumer {
public:
    explicit ThunkGen(Generated &out) : out_(out) {}

    void HandleTranslationUnit(clang::ASTContext &ctx) override {
        ctx_ = &ctx;
        std::map<std::string, clang::NamedDecl *> by_name;
        collect_decls(ctx.getTranslationUnitDecl(), by_name);
        for (const CppImport &imp : kImports) {
            clang::NamedDecl *nd = by_name[imp.cpp];
            if (!nd) {
                out_.notes.push_back("not found: " + imp.cpp);
                continue;
            }
            switch (imp.what) {
            case What::pod: out_.req.records.push_back(imp.cpp); break;
            case What::klass: klass(imp, record_of(nd)); break;
            case What::iface: iface(imp, record_of(nd)); break;
            case What::func: func(imp, nd); break;
            case What::global: out_.req.globals.push_back(imp.cpp); break;
            case What::method: out_.req.methods.push_back(imp.cpp); break;
            }
        }
        out_.text = os_.str();
    }

private:
    // ---- 类型怎么过 C 这一层 ----
    enum class TK { void_, builtin, pod, string, obj_ref, obj_ptr, unsupported };
    struct TInfo {
        TK k = TK::unsupported;
        std::string spelled; // C++ 里的写法（全限定）
        bool is_const = false;
    };

    static bool is_string(const clang::CXXRecordDecl *rd) { return rd->isInStdNamespace() && rd->getName() == "basic_string"; }
    static bool is_pod(const clang::CXXRecordDecl *rd) {
        return rd->hasDefinition() && rd->isTriviallyCopyable() && rd->isStandardLayout() && !rd->isPolymorphic();
    }
    std::string spell(clang::QualType t) {
        clang::PrintingPolicy pp = ctx_->getPrintingPolicy();
        pp.SuppressTagKeyword = true;
        clang::QualType c = ctx_->getCanonicalType(t);
        return c.getUnqualifiedType().getAsString(pp);
    }
    static const clang::CXXRecordDecl *record_of(clang::NamedDecl *nd) {
        if (auto *td = llvm::dyn_cast<clang::TypedefNameDecl>(nd)) return td->getUnderlyingType()->getAsCXXRecordDecl();
        return llvm::dyn_cast<clang::CXXRecordDecl>(nd);
    }

    TInfo classify(clang::QualType t) {
        t = t.getCanonicalType();
        if (t->isVoidType()) return {TK::void_};
        if (t->isReferenceType() || t->isPointerType()) {
            bool ref = t->isReferenceType();
            clang::QualType pt = t->getPointeeType();
            bool c = pt.isConstQualified();
            if (auto *rd = pt->getAsCXXRecordDecl()) {
                if (is_string(rd)) return ref && c ? TInfo{TK::string} : TInfo{};
                if (is_pod(rd) && ref && c) return {TK::pod, spell(pt)}; // const Vec3& 当按值传
                return {ref ? TK::obj_ref : TK::obj_ptr, spell(pt), c};
            }
            return {};
        }
        if (auto *rd = t->getAsCXXRecordDecl()) {
            if (is_string(rd)) return {TK::string};
            if (is_pod(rd)) return {TK::pod, spell(t)};
            return {}; // 按值传的非平凡对象：以后放进 basalt 给的内存，这里没做
        }
        if (t->isBuiltinType() || t->isEnumeralType()) return {TK::builtin, spell(t)};
        return {};
    }

    // 重载按参数类型起后缀：move(Vec3) → move__Vec3，move(float, float, float) → move__f32_f32_f32
    std::string short_name(clang::QualType t) {
        t = t.getCanonicalType().getNonReferenceType().getUnqualifiedType();
        if (auto *bt = t->getAs<clang::BuiltinType>()) {
            switch (bt->getKind()) {
            case clang::BuiltinType::Float: return "f32";
            case clang::BuiltinType::Double: return "f64";
            case clang::BuiltinType::Bool: return "bool";
            default: break;
            }
            uint64_t bits = ctx_->getTypeSize(t);
            return std::string(bt->isSignedInteger() ? "i" : "u") + std::to_string(bits);
        }
        if (auto *rd = t->getAsCXXRecordDecl()) return is_string(rd) ? "str" : rd->getName().str();
        if (t->isPointerType()) return "p" + short_name(t->getPointeeType());
        return "x";
    }

    // 参数：C 那边的声明、转接函数里传给 C++ 的表达式
    bool param(clang::QualType t, const std::string &name, std::vector<std::string> &decls, std::vector<std::string> &args) {
        TInfo ti = classify(t);
        switch (ti.k) {
        case TK::builtin:
        case TK::pod:
            decls.push_back(ti.spelled + " " + name);
            args.push_back(name);
            return true;
        case TK::string: // std::string / const std::string& ← basalt 的 []const u8（指针 + 长度）
            decls.push_back("const char *" + name + "_ptr");
            decls.push_back("size_t " + name + "_len");
            args.push_back("std::string(" + name + "_ptr, " + name + "_len)");
            return true;
        case TK::obj_ref:
        case TK::obj_ptr: {
            std::string c = ti.is_const ? "const " : "";
            decls.push_back(c + "void *" + name);
            args.push_back(std::string(ti.k == TK::obj_ref ? "*" : "") + "static_cast<" + c + ti.spelled + " *>(" + name + ")");
            return true;
        }
        default:
            return false;
        }
    }

    // 返回值：C 那边的类型、把 C++ 的结果转过去的表达式（空的 c_type 是 void）
    bool result(clang::QualType t, std::string &c_type, std::function<std::string(const std::string &)> &wrap) {
        TInfo ti = classify(t);
        switch (ti.k) {
        case TK::void_:
            c_type.clear();
            wrap = [](const std::string &e) { return e; };
            return true;
        case TK::builtin:
        case TK::pod:
            c_type = ti.spelled;
            wrap = [](const std::string &e) { return e; };
            return true;
        case TK::string: // 只收 const std::string&（指着对象里的字符串）；按值返回的要拷进 basalt 的分配器，这里没做
            if (!t->isReferenceType()) return false;
            c_type = "bs_str";
            wrap = [](const std::string &e) {
                return "[&]() -> bs_str { const std::string &s = " + e + "; return bs_str{s.data(), s.size()}; }()";
            };
            return true;
        case TK::obj_ref:
        case TK::obj_ptr: {
            c_type = std::string(ti.is_const ? "const " : "") + "void *";
            bool ref = ti.k == TK::obj_ref;
            wrap = [ref](const std::string &e) { return ref ? "&(" + e + ")" : e; };
            return true;
        }
        default:
            return false;
        }
    }

    // 一个转接函数：不抛异常的直接返回；会抛的接住异常，返回错误码（0 是成功），结果写进最后一个参数
    void thunk(const std::string &name, std::vector<std::string> decls, const std::string &call, clang::QualType ret,
               bool nothrow, const char *what) {
        std::string c_type;
        std::function<std::string(const std::string &)> wrap;
        if (!result(ret, c_type, wrap)) {
            out_.notes.push_back(std::string("skipped ") + what + " " + name + ": return type " + spell(ret));
            return;
        }
        auto join = [](const std::vector<std::string> &v) {
            std::string s;
            for (auto &x : v) s += (s.empty() ? "" : ", ") + x;
            return s.empty() ? std::string("void") : s;
        };
        if (nothrow) {
            os_ << "extern \"C\" " << (c_type.empty() ? "void" : c_type) << " " << name << "(" << join(decls)
                << ") noexcept { " << (c_type.empty() ? "" : "return ") << wrap(call) << "; }\n";
        } else {
            if (!c_type.empty()) decls.push_back(c_type + " *out");
            os_ << "extern \"C\" uint16_t " << name << "(" << join(decls) << ") noexcept {\n    try { "
                << (c_type.empty() ? call : "*out = " + wrap(call)) << "; return 0; } BS_CATCH\n}\n";
        }
        out_.req.fns.push_back(name);
    }

    static bool nothrow(const clang::FunctionDecl *fd) {
        return fd->getType()->castAs<clang::FunctionProtoType>()->isNothrow();
    }

    void klass(const CppImport &imp, const clang::CXXRecordDecl *rd) {
        if (!rd || !rd->hasDefinition()) {
            out_.notes.push_back("not a complete class: " + imp.cpp);
            return;
        }
        rd = rd->getDefinition();
        out_.req.records.push_back(imp.cpp);
        const std::string self_t = imp.cpp, pre = "bs_" + imp.bs + "_";
        // 构造：在 basalt 给的内存上 placement new（对象按 clang 给的大小放在 basalt 的栈上、结构体里）
        bool any_ctor = false;
        for (const clang::CXXConstructorDecl *c : rd->ctors()) {
            if (c->isImplicit() || c->isDeleted() || c->isCopyOrMoveConstructor() || c->getAccess() != clang::AS_public) continue;
            std::vector<std::string> decls = {"void *self"}, args;
            bool ok = true;
            for (unsigned i = 0; i < c->getNumParams(); i++) ok &= param(c->getParamDecl(i)->getType(), "a" + std::to_string(i), decls, args);
            if (!ok) continue;
            std::string call = "new (self) " + self_t + "(";
            for (size_t i = 0; i < args.size(); i++) call += (i ? ", " : "") + args[i];
            thunk(pre + "init" + (any_ctor ? "_" + std::to_string(c->getNumParams()) : ""), decls, call + ")",
                  ctx_->VoidTy, nothrow(c), "constructor");
            any_ctor = true;
        }
        if (!rd->hasUserDeclaredConstructor() && rd->hasDefaultConstructor())
            thunk(pre + "init", {"void *self"}, "new (self) " + self_t + "()", ctx_->VoidTy, false, "constructor");
        os_ << "extern \"C\" void " << pre << "deinit(void *self) noexcept { std::destroy_at(static_cast<" << self_t
            << " *>(self)); }\n";
        out_.req.fns.push_back(pre + "deinit");
        // 方法：this 当第一个参数；同名的按参数类型起后缀
        std::map<std::string, int> count;
        for (const clang::CXXMethodDecl *md : rd->methods())
            if (wanted(md)) count[md->getNameAsString()]++;
        for (const clang::CXXMethodDecl *md : rd->methods()) {
            if (!wanted(md)) continue;
            std::string name = md->getNameAsString();
            std::vector<std::string> decls = {md->isConst() ? "const void *self" : "void *self"}, args;
            bool ok = true;
            std::string suffix;
            for (unsigned i = 0; i < md->getNumParams(); i++) {
                ok &= param(md->getParamDecl(i)->getType(), "a" + std::to_string(i), decls, args);
                suffix += (i ? "_" : "") + short_name(md->getParamDecl(i)->getType());
            }
            if (!ok) {
                out_.notes.push_back("skipped method " + imp.cpp + "::" + name + ": parameter type");
                continue;
            }
            if (count[name] > 1) name += "__" + suffix;
            std::string call = std::string("static_cast<") + (md->isConst() ? "const " : "") + self_t + " *>(self)->" +
                               md->getNameAsString() + "(";
            for (size_t i = 0; i < args.size(); i++) call += (i ? ", " : "") + args[i];
            thunk(pre + name, decls, call + ")", md->getReturnType(), nothrow(md), "method");
        }
    }

    static bool wanted(const clang::CXXMethodDecl *md) {
        return !md->isImplicit() && !md->isDeleted() && !md->isStatic() && md->getAccess() == clang::AS_public &&
               !llvm::isa<clang::CXXConstructorDecl, clang::CXXDestructorDecl, clang::CXXConversionDecl>(md) &&
               !md->isOverloadedOperator();
    }

    // 虚函数接口由 basalt 实现：生成一个子类，每个纯虚函数转发到 basalt 给的函数指针（带上下文）
    void iface(const CppImport &imp, const clang::CXXRecordDecl *rd) {
        if (!rd || !rd->hasDefinition()) return;
        rd = rd->getDefinition();
        const std::string impl = "bs_" + imp.bs + "_impl", pre = "bs_" + imp.bs + "_";
        std::ostringstream body, init_params, init_sets;
        for (const clang::CXXMethodDecl *md : rd->methods()) {
            if (!md->isPureVirtual()) continue;
            std::string m = md->getNameAsString(), fn_t = pre + m + "_fn";
            std::string c_ret;
            std::function<std::string(const std::string &)> wrap;
            std::vector<std::string> decls = {"void *ctx"}, args = {"ctx"}, over;
            bool ok = result(md->getReturnType(), c_ret, wrap);
            for (unsigned i = 0; i < md->getNumParams(); i++) {
                std::vector<std::string> d1, a1;
                std::string pn = "a" + std::to_string(i);
                ok &= param(md->getParamDecl(i)->getType(), pn, d1, a1) && classify(md->getParamDecl(i)->getType()).k == TK::builtin;
                decls.insert(decls.end(), d1.begin(), d1.end());
                args.push_back(pn);
                over.push_back(spell(md->getParamDecl(i)->getType()) + " " + pn);
            }
            if (!ok) {
                out_.notes.push_back("skipped virtual " + imp.cpp + "::" + m);
                continue;
            }
            std::string ret = c_ret.empty() ? "void" : c_ret, d, a, o;
            for (auto &x : decls) d += (d.empty() ? "" : ", ") + x;
            for (auto &x : args) a += (a.empty() ? "" : ", ") + x;
            for (auto &x : over) o += (o.empty() ? "" : ", ") + x;
            os_ << "typedef " << ret << " (*" << fn_t << ")(" << d << ");\n";
            body << "    " << fn_t << " fn_" << m << ";\n    " << ret << " " << m << "(" << o << ") override { "
                 << (c_ret.empty() ? "" : "return ") << "fn_" << m << "(" << a << "); }\n";
            init_params << ", " << fn_t << " fn_" << m;
            init_sets << " p->fn_" << m << " = fn_" << m << ";";
            out_.req.fn_types.push_back(fn_t);
        }
        os_ << "struct " << impl << " final : " << imp.cpp << " {\n    void *ctx;\n" << body.str() << "};\n";
        os_ << "extern \"C\" void " << pre << "impl_init(void *self, void *ctx" << init_params.str() << ") noexcept { auto *p = new (self) "
            << impl << "; p->ctx = ctx;" << init_sets.str() << " }\n";
        os_ << "extern \"C\" void " << pre << "impl_deinit(void *self) noexcept { std::destroy_at(static_cast<" << impl << " *>(self)); }\n";
        // 交给 C++ 的是基类指针（多继承时地址会调整，所以经 C++ 转一下）
        os_ << "extern \"C\" void *" << pre << "impl_as_base(void *self) noexcept { return static_cast<" << imp.cpp
            << " *>(static_cast<" << impl << " *>(self)); }\n";
        for (const char *s : {"impl_init", "impl_deinit", "impl_as_base"}) out_.req.fns.push_back(pre + s);
        out_.req.records.push_back(impl);
    }

    // 函数（模板实例经 constexpr 的函数指针点名，调用折成直接调用）
    void func(const CppImport &imp, clang::NamedDecl *nd) {
        const clang::FunctionDecl *fd = llvm::dyn_cast<clang::FunctionDecl>(nd);
        if (auto *vd = llvm::dyn_cast<clang::VarDecl>(nd))
            if (const clang::Expr *init = vd->getInit())
                if (auto *uo = llvm::dyn_cast<clang::UnaryOperator>(init->IgnoreParenImpCasts()))
                    if (auto *dre = llvm::dyn_cast<clang::DeclRefExpr>(uo->getSubExpr()->IgnoreParenImpCasts()))
                        fd = llvm::dyn_cast<clang::FunctionDecl>(dre->getDecl());
        if (!fd) {
            out_.notes.push_back("not a function: " + imp.cpp);
            return;
        }
        std::vector<std::string> decls, args;
        for (unsigned i = 0; i < fd->getNumParams(); i++)
            if (!param(fd->getParamDecl(i)->getType(), "a" + std::to_string(i), decls, args)) return;
        std::string call = imp.cpp + "(";
        for (size_t i = 0; i < args.size(); i++) call += (i ? ", " : "") + args[i];
        thunk("bs_" + imp.bs, decls, call + ")", fd->getReturnType(), nothrow(fd), "function");
    }

    Generated &out_;
    clang::ASTContext *ctx_ = nullptr;
    std::ostringstream os_;
};

class GenAction : public clang::ASTFrontendAction {
public:
    explicit GenAction(Generated &out) : out_(out) {}
    std::unique_ptr<clang::ASTConsumer> CreateASTConsumer(clang::CompilerInstance &, llvm::StringRef) override {
        return std::make_unique<ThunkGen>(out_);
    }

private:
    Generated &out_;
};

// ---- 反方向：basalt 导出的东西生成一个 C++ 头文件 ----
// 真编译器里从 basalt 的 `pub export` 声明来；这里手写描述：结构体、函数、带错误的函数（E!T）、带 init / deinit 的类型（List(u32)）
static std::string geo_hpp() {
    std::ostringstream h;
    h << "// 由 basalt 生成：geo 包导出给 C / C++ 的接口（C 的那层）和 C++ 的强类型包装\n"
         "#pragma once\n#include <cstddef>\n#include <cstdint>\n#include <expected>\n#include <span>\n"
         "extern \"C\" {\n"
         "typedef struct bs_geo_Vec3 { float x; float y; float z; } bs_geo_Vec3;\n"
         "typedef struct bs_geo_List_u32 { uint32_t *ptr; size_t len; size_t cap; } bs_geo_List_u32;\n"
         "typedef struct bs_slice_u32 { uint32_t *ptr; size_t len; } bs_slice_u32;\n"
         "float bs_geo_dist(bs_geo_Vec3 a, bs_geo_Vec3 b);\n"
         "void bs_geo_List_u32_init(bs_geo_List_u32 *self);\n"
         "void bs_geo_List_u32_deinit(bs_geo_List_u32 *self);\n"
         "uint16_t bs_geo_List_u32_push(bs_geo_List_u32 *self, uint32_t x);\n"
         "bs_slice_u32 bs_geo_List_u32_items(const bs_geo_List_u32 *self);\n"
         "uint16_t bs_geo_parse_digit(uint8_t c, int32_t *out);\n"
         "extern int32_t bs_geo_live_lists;\n"
         "}\n"
         "namespace geo {\n"
         "using Vec3 = bs_geo_Vec3;\n"
         "enum class Error : uint16_t { out_of_memory = 1, not_a_digit = 2 }; // basalt 的错误集\n"
         "inline float dist(Vec3 a, Vec3 b) { return bs_geo_dist(a, b); }\n"
         "// basalt 的 List(u32)：构造 / 析构对上 init / deinit；basalt 没有拷贝构造，这里也不许拷贝\n"
         "class ListU32 {\n"
         "public:\n"
         "    ListU32() noexcept { bs_geo_List_u32_init(&raw_); }\n"
         "    ~ListU32() { bs_geo_List_u32_deinit(&raw_); }\n"
         "    ListU32(const ListU32 &) = delete;\n"
         "    ListU32 &operator=(const ListU32 &) = delete;\n"
         "    std::expected<void, Error> push(uint32_t x) noexcept {\n"
         "        if (uint16_t e = bs_geo_List_u32_push(&raw_, x)) return std::unexpected(Error(e));\n"
         "        return {};\n"
         "    }\n"
         "    std::span<uint32_t> items() const noexcept { bs_slice_u32 s = bs_geo_List_u32_items(&raw_); return {s.ptr, s.len}; }\n"
         "private:\n"
         "    bs_geo_List_u32 raw_;\n"
         "};\n"
         "inline std::expected<int32_t, Error> parse_digit(char c) noexcept {\n"
         "    int32_t v;\n"
         "    if (uint16_t e = bs_geo_parse_digit((uint8_t)c, &v)) return std::unexpected(Error(e));\n"
         "    return v;\n"
         "}\n"
         "} // namespace geo\n";
    return h.str();
}

// ---- 两趟都跑：写源码、生成转接层、编转接层拿到计划和 IR ----

struct Interop {
    Generated gen;
    Imported im;
    double gen_ms = 0;
};

static bool prepare(llvm::LLVMContext &lc, Interop &io, const std::vector<std::string> &flags) {
    write_text(path_of("report.h"), kReportH);
    write_text(path_of("report.c"), kReportC);
    write_text(path_of("physics.hpp"), kPhysicsHpp);
    write_text(path_of("physics.cpp"), kPhysicsCpp);
    write_text(path_of("use_geo.cpp"), kUseGeoCpp);
    write_text(path_of("cpp.bsl"), kCppBsl);
    write_text(path_of("geo.hpp"), geo_hpp());
    // 第一趟：头文件 + 模板实例的点名 → AST → 转接层的源码
    write_text(path_of("physics_req.cpp"), std::string("#include \"physics.hpp\"\n") + kInstantiations);
    double t0 = now_ms();
    {
        auto vfs = llvm::vfs::getRealFileSystem();
        Diags d(*vfs);
        auto inv = make_invocation(path_of("physics_req.cpp"), d, vfs, flags);
        GenAction act(io.gen);
        if (!inv || !run_action(std::move(inv), d, vfs, act)) return false;
    }
    io.gen_ms = now_ms() - t0;
    std::string thunks = std::string("// 由 basalt 生成：physics.hpp 的转接层（extern \"C\"）\n#include \"physics.hpp\"\n#include \"report.h\"\n"
                                     "#include \"geo.hpp\"\n") +
                         kInstantiations + kThunkPrelude + "extern \"C\" void cpp_use_geo(void);\n" + io.gen.text;
    write_text(path_of("physics_bs.cpp"), thunks);
    // 第二趟：编转接层，拿到各个函数的调用约定（也包括 basalt 自己导出的，按 geo.hpp 里的声明）、布局、IR
    ImportRequest req = io.gen.req;
    for (const char *f : {"bs_cpp_last_error", "report_i", "report_f", "report_failures", "cpp_use_geo", "bs_geo_dist",
                          "bs_geo_List_u32_init", "bs_geo_List_u32_deinit", "bs_geo_List_u32_push", "bs_geo_List_u32_items",
                          "bs_geo_parse_digit"})
        req.fns.push_back(f);
    for (const char *r : {"bs_str", "bs_geo_Vec3", "bs_geo_List_u32", "bs_slice_u32"}) req.records.push_back(r);
    return import_file(lc, path_of("physics_bs.cpp"), flags, req, io.im);
}

static void print_prepare(const Interop &io) {
    std::printf("read physics.hpp and generated the shim: %.1f ms, %zu shim functions (physics_bs.cpp)\n", io.gen_ms,
                io.gen.req.fns.size());
    std::printf("compiled the shim in-process and took its calling conventions / layouts: %.1f ms\n", io.im.ms);
    for (auto &n : io.gen.notes) std::printf("  %s\n", n.c_str());
    for (auto &n : io.im.notes) std::printf("  %s\n", n.c_str());
    for (const char *r : {"phys::World", "phys::Body", "bs_inst_Stack_i32", "bs_phys_Listener_impl"})
        if (io.im.records.count(r))
            std::printf("  C++ object %-22s size %3llu, align %llu (basalt keeps it on its own stack)\n", r,
                        (unsigned long long)io.im.records.at(r).size, (unsigned long long)io.im.records.at(r).align);
    if (io.im.fns.count("phys::World::gravity"))
        std::printf("  phys::World::gravity called directly as %s\n", io.im.fns.at("phys::World::gravity").symbol.c_str());
}

// ---- basalt 这边：导出给 C++ 的函数、main ----

struct Basalt {
    Emitter &e;
    llvm::IRBuilder<> &b;
    std::optional<Dbg> dbg;
    llvm::DISubprogram *sp = nullptr;
    llvm::Type *i8, *i16, *i32, *i64, *f32, *ptr;
    Basalt(Emitter &em, bool debug) : e(em), b(em.b) {
        i8 = b.getInt8Ty();
        i16 = b.getInt16Ty();
        i32 = b.getInt32Ty();
        i64 = b.getInt64Ty();
        f32 = b.getFloatTy();
        ptr = b.getPtrTy();
        if (debug) dbg.emplace(e.m, "cpp.bsl");
    }
    void at(unsigned line) {
        if (sp) b.SetCurrentDebugLocation(llvm::DILocation::get(e.lc, line, 5, sp));
    }
    llvm::Value *load(llvm::Type *t, llvm::Value *p) { return b.CreateLoad(t, p); }
    llvm::Value *str(const char *s) { return e.ptr(b.CreateGlobalString(s)); }
    llvm::Value *u64(uint64_t v) { return e.scalar(i64, b.getInt64(v)); }

    // basalt 导出给 C++ 的（调用约定按 geo.hpp 里的声明，clang 算的）
    void exports() {
        auto *live = new llvm::GlobalVariable(e.m, i32, false, llvm::GlobalValue::ExternalLinkage, b.getInt32(0),
                                              "bs_geo_live_lists");
        // pub export fn dist(a: Vec3, b: Vec3) f32：cpp.bsl 第 4～7 行
        const CallPlan &dp = e.im.fns.at("bs_geo_dist");
        // clang 读 geo.hpp 时已经生成了它的声明（对照调用约定用的），在那个声明上补定义
        llvm::Function *df = e.m.getFunction("bs_geo_dist");
        if (!df) df = llvm::Function::Create(dp.fty, llvm::Function::ExternalLinkage, "bs_geo_dist", e.m);
        if (dbg) {
            llvm::DIType *t_f32 = dbg->basic("f32", 32, llvm::dwarf::DW_ATE_float);
            sp = dbg->function(df, "geo.dist", 4, {t_f32});
        }
        e.define("bs_geo_dist", dp, [&](std::vector<llvm::Value *> &a) {
            at(5);
            llvm::Value *s = nullptr;
            for (const char *f : {"x", "y", "z"}) {
                llvm::Value *d = b.CreateFSub(e.load_f32(e.field("bs_geo_Vec3", a[0], f)), e.load_f32(e.field("bs_geo_Vec3", a[1], f)));
                s = s ? b.CreateFAdd(s, b.CreateFMul(d, d)) : b.CreateFMul(d, d);
            }
            at(6);
            return e.scalar(f32, b.CreateUnaryIntrinsic(llvm::Intrinsic::sqrt, s));
        });
        if (dbg) dbg->di.finalizeSubprogram(sp);
        sp = nullptr;
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        // List(u32)：{ ptr, len, cap }
        const char *L = "bs_geo_List_u32";
        auto fld = [&](llvm::Value *self, const char *f) { return e.field(L, self, f); };
        llvm::FunctionCallee realloc_fn = e.m.getOrInsertFunction("realloc", llvm::FunctionType::get(ptr, {ptr, i64}, false));
        llvm::FunctionCallee free_fn = e.m.getOrInsertFunction("free", llvm::FunctionType::get(b.getVoidTy(), {ptr}, false));
        e.define("bs_geo_List_u32_init", e.im.fns.at("bs_geo_List_u32_init"), [&](std::vector<llvm::Value *> &a) {
            llvm::Value *self = load(ptr, a[0]);
            b.CreateStore(llvm::ConstantPointerNull::get(b.getPtrTy()), fld(self, "ptr"));
            b.CreateStore(b.getInt64(0), fld(self, "len"));
            b.CreateStore(b.getInt64(0), fld(self, "cap"));
            b.CreateStore(b.CreateAdd(load(i32, live), b.getInt32(1)), live);
            return nullptr;
        });
        e.define("bs_geo_List_u32_deinit", e.im.fns.at("bs_geo_List_u32_deinit"), [&](std::vector<llvm::Value *> &a) {
            llvm::Value *self = load(ptr, a[0]);
            b.CreateCall(free_fn, {load(ptr, fld(self, "ptr"))});
            b.CreateStore(b.CreateSub(load(i32, live), b.getInt32(1)), live);
            return nullptr;
        });
        e.define("bs_geo_List_u32_push", e.im.fns.at("bs_geo_List_u32_push"), [&](std::vector<llvm::Value *> &a) {
            llvm::Function *f = b.GetInsertBlock()->getParent();
            llvm::Value *res = e.scalar(i16, b.getInt16(0));
            llvm::Value *self = load(ptr, a[0]), *x = load(i32, a[1]);
            llvm::BasicBlock *grow = llvm::BasicBlock::Create(e.lc, "grow", f), *put = llvm::BasicBlock::Create(e.lc, "put", f),
                             *oom = llvm::BasicBlock::Create(e.lc, "oom", f), *done = llvm::BasicBlock::Create(e.lc, "done", f);
            llvm::Value *len = load(i64, fld(self, "len")), *cap = load(i64, fld(self, "cap"));
            b.CreateCondBr(b.CreateICmpEQ(len, cap), grow, put);
            b.SetInsertPoint(grow);
            llvm::Value *ncap = b.CreateSelect(b.CreateICmpEQ(cap, b.getInt64(0)), b.getInt64(4), b.CreateMul(cap, b.getInt64(2)));
            llvm::Value *np = b.CreateCall(realloc_fn, {load(ptr, fld(self, "ptr")), b.CreateMul(ncap, b.getInt64(4))});
            llvm::BasicBlock *grown = llvm::BasicBlock::Create(e.lc, "grown", f);
            b.CreateCondBr(b.CreateIsNull(np), oom, grown);
            b.SetInsertPoint(grown);
            b.CreateStore(np, fld(self, "ptr"));
            b.CreateStore(ncap, fld(self, "cap"));
            b.CreateBr(put);
            b.SetInsertPoint(put);
            llvm::Value *len2 = load(i64, fld(self, "len"));
            b.CreateStore(x, b.CreateInBoundsGEP(i32, load(ptr, fld(self, "ptr")), {len2}));
            b.CreateStore(b.CreateAdd(len2, b.getInt64(1)), fld(self, "len"));
            b.CreateBr(done);
            b.SetInsertPoint(oom);
            b.CreateStore(b.getInt16(1), res); // error.out_of_memory
            b.CreateBr(done);
            b.SetInsertPoint(done);
            return res;
        });
        e.define("bs_geo_List_u32_items", e.im.fns.at("bs_geo_List_u32_items"), [&](std::vector<llvm::Value *> &a) {
            llvm::Value *self = load(ptr, a[0]), *s = e.record("bs_slice_u32");
            b.CreateStore(load(ptr, fld(self, "ptr")), e.field("bs_slice_u32", s, "ptr"));
            b.CreateStore(load(i64, fld(self, "len")), e.field("bs_slice_u32", s, "len"));
            return s;
        });
        // pub export fn parse_digit(c: u8) Error!i32
        e.define("bs_geo_parse_digit", e.im.fns.at("bs_geo_parse_digit"), [&](std::vector<llvm::Value *> &a) {
            llvm::Function *f = b.GetInsertBlock()->getParent();
            llvm::Value *res = e.scalar(i16, b.getInt16(2)); // error.not_a_digit
            llvm::Value *d = b.CreateSub(load(i8, a[0]), b.getInt8('0'));
            llvm::BasicBlock *ok = llvm::BasicBlock::Create(e.lc, "ok", f), *done = llvm::BasicBlock::Create(e.lc, "done", f);
            b.CreateCondBr(b.CreateICmpULT(d, b.getInt8(10)), ok, done);
            b.SetInsertPoint(ok);
            b.CreateStore(b.CreateZExt(d, i32), load(ptr, a[1]));
            b.CreateStore(b.getInt16(0), res);
            b.CreateBr(done);
            b.SetInsertPoint(done);
            return res;
        });
    }

    // pub fn main() i32：cpp.bsl 第 9～16 行
    void main_fn() {
        auto *steps = new llvm::GlobalVariable(e.m, i32, false, llvm::GlobalValue::InternalLinkage, b.getInt32(0), "bs.steps_seen");
        // 实现 phys::Listener 的 on_step（经生成的子类转过来）：数一下调了几次
        llvm::Function *on_step = e.define("bs.on_step", e.im.fn_types.at("bs_phys_Listener_on_step_fn"),
                                           [&](std::vector<llvm::Value *> &a) {
                                               llvm::Value *counter = load(ptr, a[0]);
                                               b.CreateStore(b.CreateAdd(load(i32, counter), b.getInt32(1)), counter);
                                               return nullptr;
                                           });
        on_step->setLinkage(llvm::GlobalValue::InternalLinkage);
        auto *mainf = llvm::Function::Create(llvm::FunctionType::get(i32, false), llvm::Function::ExternalLinkage, "main", e.m);
        if (dbg) sp = dbg->function(mainf, "main", 9, {dbg->basic("i32", 32, llvm::dwarf::DW_ATE_signed)});
        b.SetInsertPoint(llvm::BasicBlock::Create(e.lc, "entry", mainf));
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        auto err = [&](llvm::Value *slot) { return load(i16, slot); };

        at(10); // scope w = try phys.World.init(9.5);
        llvm::Value *w = e.record("phys::World");
        e.report_i("basalt -> C++: World.init (placement new on basalt's stack)", err(e.call("bs_phys_World_init", {e.ptr(w), e.f32(9.5f)})), 0);
        e.report_f("basalt -> C++: World.gravity() called directly (mangled name)", e.load_f32(e.call("phys::World::gravity", {e.ptr(w)})), 9.5);

        at(11); // const ball = try w.add("ball", …);
        llvm::Value *ball_slot = e.slot(ptr);
        e.report_i("basalt -> C++: w.add(\"ball\") (slice -> std::string)",
                   err(e.call("bs_phys_World_add", {e.ptr(w), str("ball"), u64(4), e.vec3(0, 10, 0, "phys::Vec3"), e.ptr(ball_slot)})), 0);
        llvm::Value *ball = load(ptr, ball_slot);
        e.report_i("basalt -> C++: w.body_count()", load(i32, e.call("bs_phys_World_body_count", {e.ptr(w)})), 1);
        e.report_i("basalt reads the C++ global phys::live_bodies", load(i32, e.global("phys::live_bodies")), 1);
        e.call("bs_phys_Body_move__Vec3", {e.ptr(ball), e.vec3(1, 2, 3, "phys::Vec3")});
        e.call("bs_phys_Body_move__f32_f32_f32", {e.ptr(ball), e.f32(1), e.f32(1), e.f32(1)});
        llvm::Value *pos = e.call("bs_phys_Body_position", {e.ptr(ball)});
        e.report_f("basalt -> C++: two overloads of move, then position().x", e.load_f32(e.field("phys::Vec3", pos, "x")), 2);
        e.report_f("basalt -> C++: position().y", e.load_f32(e.field("phys::Vec3", pos, "y")), 13);
        llvm::Value *nm = e.call("bs_phys_Body_name", {e.ptr(ball)});
        e.report_i("basalt -> C++: name() as a []const u8 view: len", load(i64, e.field("bs_str", nm, "len")), 4);
        e.report_i("basalt -> C++: name()[0]", b.CreateZExt(load(i8, load(ptr, e.field("bs_str", nm, "ptr"))), i32), 'b');
        b.CreateStore(llvm::ConstantFP::get(f32, 2.5), e.field("phys::Body", ball, "mass")); // 公开字段按 clang 的布局直接写
        e.report_f("basalt writes field mass, C++ kinetic(2) reads it", e.load_f32(e.call("bs_phys_Body_kinetic", {e.ptr(ball), e.f32(2)})), 5);
        // phys::Listener 由 basalt 实现
        llvm::Value *lis = e.record("bs_phys_Listener_impl");
        e.call("bs_phys_Listener_impl_init", {e.ptr(lis), e.ptr(steps), e.ptr(on_step)});
        llvm::Value *base = load(ptr, e.call("bs_phys_Listener_impl_as_base", {e.ptr(lis)}));
        e.call("bs_phys_World_set_listener", {e.ptr(w), e.ptr(base)});
        // 模板实例
        llvm::Value *out_f = e.slot(f32), *out_i = e.slot(i32);
        e.call("bs_phys_clamp_to_f32", {e.f32(5), e.f32(0), e.f32(1), e.ptr(out_f)});
        e.report_f("basalt -> C++ template: clamp_to<float>(5, 0, 1)", e.load_f32(out_f), 1);
        e.call("bs_phys_clamp_to_i32", {e.i32(-3), e.i32(0), e.i32(10), e.ptr(out_i)});
        e.report_i("basalt -> C++ template: clamp_to<int>(-3, 0, 10)", load(i32, out_i), 0);
        llvm::Value *stack = e.record("bs_inst_Stack_i32");
        e.call("bs_phys_Stack_i32_init", {e.ptr(stack)});
        for (int v : {1, 2, 3}) e.call("bs_phys_Stack_i32_push", {e.ptr(stack), e.i32(v)});
        e.call("bs_phys_Stack_i32_pop", {e.ptr(stack), e.ptr(out_i)});
        e.report_i("basalt -> C++ template: Stack<int> push 1 2 3, pop", load(i32, out_i), 3);
        e.report_i("basalt -> C++ template: Stack<int>.size()", load(i64, e.call("bs_phys_Stack_i32_size", {e.ptr(stack)})), 2);
        e.call("bs_phys_Stack_i32_deinit", {e.ptr(stack)});

        at(12); // try w.step(1.0 / 60.0);
        e.report_i("basalt -> C++: w.step(1/60) ok", err(e.call("bs_phys_World_step", {e.ptr(w), e.f32(1.0f / 60)})), 0);
        e.report_i("C++ -> basalt: virtual on_step reached the basalt function", load(i32, steps), 1);

        at(13); // w.step(-1.0) catch |e| …
        e.report_i("basalt -> C++: w.step(-1) threw, caught in the shim -> error", err(e.call("bs_phys_World_step", {e.ptr(w), e.f32(-1)})), 1);
        llvm::Value *msg = e.call("bs_cpp_last_error", {});
        e.report_i("  the exception message: len(\"dt must be positive\")", load(i64, e.field("bs_str", msg, "len")), 19);

        at(14);
        e.call("cpp_use_geo", {});

        at(15);
        e.call("bs_phys_World_deinit", {e.ptr(w)});
        e.report_i("scope end: World.deinit ran ~World, bodies freed", load(i32, e.global("phys::live_bodies")), 0);
        e.call("bs_phys_Listener_impl_deinit", {e.ptr(lis)});
        b.CreateRet(load(i32, e.call("report_failures", {})));
        if (dbg) dbg->di.finalizeSubprogram(sp);
    }

    // O2 看内联用的几个探针
    void probes() {
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        auto probe = [&](const char *name, llvm::Type *ret, llvm::ArrayRef<llvm::Type *> params,
                         const std::function<llvm::Value *(llvm::Function *)> &body) {
            auto *f = llvm::Function::Create(llvm::FunctionType::get(ret, params, false), llvm::Function::ExternalLinkage, name, e.m);
            b.SetInsertPoint(llvm::BasicBlock::Create(e.lc, "entry", f));
            b.CreateRet(body(f));
        };
        probe("bs.probe_clamp", f32, {f32}, [&](llvm::Function *f) {
            llvm::Value *out = e.slot(f32);
            e.call("bs_phys_clamp_to_f32", {e.scalar(f32, f->getArg(0)), e.f32(0), e.f32(1), e.ptr(out)});
            return e.load_f32(out);
        });
        probe("bs.probe_kinetic", f32, {ptr, f32}, [&](llvm::Function *f) {
            return e.load_f32(e.call("bs_phys_Body_kinetic", {e.ptr(f->getArg(0)), e.scalar(f32, f->getArg(1))}));
        });
        probe("bs.probe_gravity", f32, {ptr}, [&](llvm::Function *f) {
            return e.load_f32(e.call("phys::World::gravity", {e.ptr(f->getArg(0))}));
        });
    }
};

// 转接层里少了哪个要用的函数，先报出来（不然 map.at 直接抛）
static int missing_names(const Imported &im) {
    int n = 0;
    for (const char *f : {"bs_phys_World_init", "bs_phys_World_add", "bs_phys_World_body_count", "bs_phys_World_step",
                          "bs_phys_World_set_listener", "bs_phys_World_deinit", "bs_phys_Body_move__Vec3",
                          "bs_phys_Body_move__f32_f32_f32", "bs_phys_Body_position", "bs_phys_Body_name", "bs_phys_Body_kinetic",
                          "bs_phys_Listener_impl_init", "bs_phys_Listener_impl_as_base", "bs_phys_Listener_impl_deinit",
                          "bs_phys_clamp_to_f32", "bs_phys_clamp_to_i32", "bs_phys_Stack_i32_init", "bs_phys_Stack_i32_push",
                          "bs_phys_Stack_i32_pop", "bs_phys_Stack_i32_size", "bs_phys_Stack_i32_deinit", "phys::World::gravity"})
        if (!im.fns.count(f)) {
            std::fprintf(stderr, "missing shim function %s\n", f);
            n++;
        }
    return n;
}

static bool cxx_object(const char *src, const std::vector<std::string> &flags, const std::string &obj) {
    llvm::SmallVector<char, 0> out;
    if (!compile_c(path_of(src), out, flags)) return false;
    return write_bytes(path_of(obj), out);
}

static int link_and_run(const std::string &bs_obj, const char *tag, const std::vector<std::string> &cxx_objs) {
    std::vector<std::string> objs = {bs_obj, path_of("report.o")};
    for (auto &o : cxx_objs) objs.push_back(path_of(o));
    std::string exe = path_of(std::string("cpp_interop_") + tag + kExeExt);
    ToolResult link = link_exe(objs, exe, true);
    if (link.rc != 0) {
        std::fprintf(stderr, "link failed:\n%s\n", link.text.c_str());
        return -1;
    }
    ToolResult run = run_tool(exe, {}, std::string("cpp_interop_") + tag + ".run");
    std::printf("%s", run.text.c_str());
    return run.rc;
}

static int cmd_run(bool debug_build, std::string *exe_out = nullptr) {
    llvm::LLVMContext lc;
    Interop io;
    if (!prepare(lc, io, kCxxDev)) return 1;
    print_prepare(io);
    if (missing_names(io.im)) return 1;
    llvm::Module &m = *io.im.module;
    Emitter e(m, io.im);
    Basalt bs(e, debug_build);
    bs.exports();
    bs.main_fn();
    if (bs.dbg) bs.dbg->di.finalize();
    std::string why;
    if (!verify(m, &why)) {
        std::fprintf(stderr, "verify failed:\n%s\n", why.c_str());
        return 1;
    }
    auto tm = make_tm();
    // O0 也要跑 O0 的管线（同 clang）：libstdc++ 的 allocator<char>::allocate 这类是 always_inline + extern template，
    // clang 不生成定义、靠 AlwaysInliner 内联掉；不跑的话链接时找不到（libc++ 不靠这个，Windows 上碰不到）
    optimize(m, *tm, llvm::OptimizationLevel::O0);
    llvm::SmallVector<char, 0> obj;
    if (!emit_object(m, *tm, obj)) return 1;
    std::string bs_obj = path_of("cpp_bs.o");
    write_bytes(bs_obj, obj);
    if (!compile_c(path_of("report.c"), obj, {"-O0", "-g", "-std=gnu23"}) || !write_bytes(path_of("report.o"), obj)) return 1;
    if (!cxx_object("physics.cpp", kCxxDev, "physics.o") || !cxx_object("use_geo.cpp", kCxxDev, "use_geo.o")) return 1;
    if (exe_out) {
        *exe_out = path_of(std::string("cpp_interop_debug") + kExeExt);
        std::vector<std::string> objs = {bs_obj, path_of("report.o"), path_of("physics.o"), path_of("use_geo.o")};
        ToolResult link = link_exe(objs, *exe_out, true);
        if (link.rc != 0) std::fprintf(stderr, "link failed:\n%s\n", link.text.c_str());
        return link.rc;
    }
    int rc = link_and_run(bs_obj, "O0", {"physics.o", "use_geo.o"});
    std::printf("cpp_interop run: %s (exit %d)\n", rc == 0 ? "all as expected" : "FAILED", rc);
    return rc == 0 ? 0 : 1;
}

static std::unique_ptr<llvm::Module> cxx_ir(llvm::LLVMContext &lc, const char *src) {
    auto vfs = llvm::vfs::getRealFileSystem();
    Diags d(*vfs);
    auto inv = make_invocation(path_of(src), d, vfs, kCxxRelease);
    clang::EmitLLVMOnlyAction act(&lc);
    if (!inv || !run_action(std::move(inv), d, vfs, act)) return nullptr;
    return act.takeModule();
}

static int cmd_lto() {
    int problems = 0;
    llvm::LLVMContext lc;
    Interop io;
    if (!prepare(lc, io, kCxxRelease)) return 1; // 转接层也按 O2 读（O0 时 clang 加 optnone / noinline，内联不进来）
    if (missing_names(io.im)) return 1;
    llvm::Module &m = *io.im.module;
    Emitter e(m, io.im);
    Basalt bs(e, false);
    bs.exports();
    bs.main_fn();
    bs.probes();
    double t0 = now_ms();
    for (const char *src : {"physics.cpp", "use_geo.cpp"}) {
        std::unique_ptr<llvm::Module> cm = cxx_ir(lc, src);
        if (!cm || llvm::Linker::linkModules(m, std::move(cm))) {
            std::fprintf(stderr, "link of %s's IR failed\n", src);
            return 1;
        }
    }
    double t_link = now_ms() - t0;
    auto tm = make_tm(llvm::CodeGenOptLevel::Default);
    t0 = now_ms();
    optimize(m, *tm, llvm::OptimizationLevel::O2);
    std::printf("C++ to IR + link into the basalt module %.1f ms, O2 %.1f ms\n", t_link, now_ms() - t0);
    std::string why;
    if (!verify(m, &why)) {
        std::fprintf(stderr, "verify failed:\n%s\n", why.c_str());
        return 1;
    }
    struct Probe {
        const char *fn, *what;
    } probes[] = {
        {"bs.probe_clamp", "basalt -> shim -> C++ template clamp_to<float>"},
        {"bs.probe_kinetic", "basalt -> shim -> Body::kinetic (another C++ file)"},
        {"bs.probe_gravity", "basalt -> World::gravity called directly"},
        {"cpp_probe_dist", "C++ -> geo::dist wrapper -> basalt dist"},
    };
    for (auto &p : probes) {
        llvm::Function *f = m.getFunction(p.fn);
        int calls = f ? count_calls(*f) : -1;
        std::printf("%s %s: %d calls left\n%s", calls == 0 ? "ok  " : "FAIL", p.what, calls, f ? ir_text(*f).c_str() : "");
        if (calls != 0) problems++;
    }
    int shim_calls = 0;
    if (llvm::Function *mf = m.getFunction("main"))
        for (auto &bb : *mf)
            for (auto &inst : bb)
                if (auto *cb = llvm::dyn_cast<llvm::CallBase>(&inst))
                    if (cb->getCalledFunction() && cb->getCalledFunction()->getName().starts_with("bs_phys_")) shim_calls++;
    std::printf("calls to shim functions left in main after O2: %d\n", shim_calls);
    llvm::SmallVector<char, 0> obj;
    if (!emit_object(m, *tm, obj)) return 1;
    std::string bs_obj = path_of("cpp_lto.o");
    write_bytes(bs_obj, obj);
    if (!compile_c(path_of("report.c"), obj, {"-O2", "-std=gnu23"}) || !write_bytes(path_of("report.o"), obj)) return 1;
    int rc = link_and_run(bs_obj, "O2", {});
    if (rc != 0) problems++;
    std::printf("cpp_interop lto: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

static int cmd_debug() {
    std::string exe;
    if (cmd_run(true, &exe) != 0) return 1;
    std::vector<std::string> cmds = {"b phys::World::step", "b cpp.bsl:6", "run", "bt", "breakpoint disable 1", "continue", "bt", "kill"};
    std::vector<std::string> args = {"-b"};
    for (auto &c : cmds) {
        args.push_back("-o");
        args.push_back(c);
    }
    args.push_back(exe);
    ToolResult r = run_tool(tool_path("lldb"), args, "cpp_interop.lldb");
    struct Check {
        const char *what, *pattern;
    } checks[] = {
        {"stack basalt -> C++: World::step <- shim (physics_bs.cpp) <- main (cpp.bsl:12)",
         R"(frame #0: [^\n]*phys::World::step[\s\S]*?frame #1: [^\n]*bs_phys_World_step[^\n]*physics_bs\.cpp[\s\S]*?frame #2: [^\n]*main at cpp\.bsl:12)"},
        {"stack C++ -> basalt: dist (cpp.bsl:6) <- geo::dist (geo.hpp) <- cpp_use_geo (use_geo.cpp) <- main (cpp.bsl:14)",
         R"(frame #0: [^\n]*(bs_geo_dist|geo\.dist)[^\n]*cpp\.bsl:6[\s\S]*?frame #1: [^\n]*geo::dist[^\n]*geo\.hpp[\s\S]*?frame #2: [^\n]*cpp_use_geo[^\n]*use_geo\.cpp[\s\S]*?frame #3: [^\n]*main at cpp\.bsl:14)"},
    };
    int problems = 0;
    for (auto &c : checks) {
        bool ok = std::regex_search(r.text, std::regex(c.pattern));
        std::printf("%s %s\n", ok ? "ok  " : "FAIL", c.what);
        if (!ok) problems++;
    }
    if (problems) std::printf("  full lldb output: %s\n", path_of("cpp_interop.lldb.out.txt").c_str());
    std::printf("cpp_interop debug: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        std::fprintf(stderr, "usage: cpp_interop run|lto|debug <clang> <out_dir>\n");
        return 2;
    }
    std::string cmd = argv[1];
    g_clang = argv[2];
    g_out_dir = argv[3];
    init_llvm();
    if (cmd == "run") return cmd_run(false);
    if (cmd == "lto") return cmd_lto();
    if (cmd == "debug") return cmd_debug();
    std::fprintf(stderr, "unknown command %s\n", cmd.c_str());
    return 2;
}
