// 验证"直接出 LLVM IR"的路线（不经 C）：常驻进程里生成 IR、编成目标文件；调试信息指向 .bsl；
// 按 clang 算的 C 调用约定调 C、给 C 回调；C 和 basalt 的 IR 合成一个模块一起优化。结论和数字在 docs/daemon.md 第 2.2 节。
//   ir_route codegen <clang> <out_dir>   生成 IR 编目标文件：和 clang 编同样的 C 比、O2、一个函数一个模块、并行和确定性、
//                                        热补丁大小的模块、坏 IR 被校验挡住、长跑看内存
//   ir_route debug   <clang> <out_dir>   调试信息：DIBuilder 指向 main.bsl，链成 exe，lldb 断点、单步、看变量、调用栈
//   ir_route interop <clang> <out_dir>   调 C：clang 进程内读头文件（不生成 C），按它算的调用约定传结构体、回调、
//                                        static inline、宏、全局变量；结构体布局对照
//   ir_route lto     <clang> <out_dir>   C 编成 IR 和 basalt 的模块链在一起 O2：C 函数内联进 basalt、经函数指针回调 basalt 也内联
//   ir_route hot     <clang> <out_dir>   热补丁：一个函数的模块 → 目标文件 → DLL / .so → 装进在跑的进程
#include "cimport.h"

#include <llvm/Linker/Linker.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <map>
#include <regex>
#include <thread>

using namespace spike;

// ---- codegen：和 big.c 一一对应的 400 个函数 ----

// fn total_N(xs: []const Vec3) !f32 { var sum: f32 = 0; for (xs) |v| sum += v.x*v.x + v.y*v.y + v.z*v.z + N;
//                                    if (sum > 1e9) return error.Big; return sum; }
// 按 -O0 的样子生成（局部变量都在栈上）；debug 时带调试信息（每条语句一个行号，局部变量有名字），和 clang -O0 -g 对得上
static std::unique_ptr<llvm::Module> build_big(llvm::LLVMContext &ctx, const llvm::TargetMachine &tm, bool debug,
                                               int first = 0, int count = 400) {
    auto m = new_module(ctx, "geo", tm);
    llvm::IRBuilder<> b(ctx);
    llvm::Type *f32 = b.getFloatTy(), *i64 = b.getInt64Ty(), *i16 = b.getInt16Ty(), *ptr = b.getPtrTy();
    auto *vec3 = llvm::StructType::create(ctx, {f32, f32, f32}, "geo.Vec3");
    auto *slice = llvm::StructType::create(ctx, {ptr, i64}, "bs.Slice.geo.Vec3");
    auto *result = llvm::StructType::create(ctx, {f32, i16}, "bs.Result.f32");
    auto *fty = llvm::FunctionType::get(result, {slice}, false);

    std::optional<Dbg> dbg;
    llvm::DIType *t_f32 = nullptr, *t_usize = nullptr, *t_vec3 = nullptr, *t_slice = nullptr, *t_result = nullptr;
    if (debug) {
        dbg.emplace(*m, "geo.bsl");
        t_f32 = dbg->basic("f32", 32, llvm::dwarf::DW_ATE_float);
        t_usize = dbg->basic("usize", 64, llvm::dwarf::DW_ATE_unsigned);
        auto *t_u16 = dbg->basic("u16", 16, llvm::dwarf::DW_ATE_unsigned);
        t_vec3 = dbg->record("geo.Vec3", 96, 32, {{"x", t_f32, 0}, {"y", t_f32, 32}, {"z", t_f32, 64}});
        auto *t_ptr = dbg->di.createPointerType(t_vec3, 64);
        t_slice = dbg->record("[]const geo.Vec3", 128, 64, {{"ptr", t_ptr, 0}, {"len", t_usize, 64}});
        t_result = dbg->record("!f32", 64, 32, {{"value", t_f32, 0}, {"err", t_u16, 32}});
    }
    llvm::Constant *zero = llvm::ConstantFP::get(f32, 0.0);
    for (int n = first; n < first + count; n++) {
        std::string name = "geo.total_" + std::to_string(n);
        auto *f = llvm::Function::Create(fty, llvm::Function::ExternalLinkage, name, *m);
        unsigned line = 10 + (unsigned)n * 9; // 每个函数在 geo.bsl 里占 9 行
        llvm::DISubprogram *sp = dbg ? dbg->function(f, name, line, {t_result, t_slice}) : nullptr;
        auto at = [&](unsigned l) {
            if (sp) b.SetCurrentDebugLocation(llvm::DILocation::get(ctx, l, 5, sp));
        };
        auto block = [&](const char *label) { return llvm::BasicBlock::Create(ctx, label, f); };
        llvm::BasicBlock *entry = block("entry"), *cond = block("for.cond"), *body = block("for.body"),
                         *step = block("for.step"), *done = block("for.end"), *err = block("ret.err"),
                         *ok = block("ret.ok");
        b.SetInsertPoint(entry);
        b.SetCurrentDebugLocation(llvm::DebugLoc()); // 序言不带位置（见 build_main）
        llvm::Value *xs = b.CreateAlloca(slice, nullptr, "xs"), *sum = b.CreateAlloca(f32, nullptr, "sum"),
                    *i = b.CreateAlloca(i64, nullptr, "i"), *v = b.CreateAlloca(vec3, nullptr, "v");
        b.CreateStore(f->getArg(0), xs);
        if (dbg) {
            dbg->local(b, sp, xs, "xs", t_slice, line, 1);
            dbg->local(b, sp, sum, "sum", t_f32, line + 1);
            dbg->local(b, sp, i, "i", t_usize, line + 2);
            dbg->local(b, sp, v, "v", t_vec3, line + 2);
        }
        at(line + 1);
        b.CreateStore(zero, sum);
        at(line + 2);
        b.CreateStore(b.getInt64(0), i);
        b.CreateBr(cond);

        b.SetInsertPoint(cond);
        at(line + 2);
        llvm::Value *len = b.CreateLoad(i64, b.CreateStructGEP(slice, xs, 1));
        b.CreateCondBr(b.CreateICmpULT(b.CreateLoad(i64, i), len), body, done);

        b.SetInsertPoint(body);
        at(line + 2);
        llvm::Value *base = b.CreateLoad(ptr, b.CreateStructGEP(slice, xs, 0));
        b.CreateMemCpy(v, llvm::Align(4), b.CreateInBoundsGEP(vec3, base, {b.CreateLoad(i64, i)}), llvm::Align(4), 12);
        at(line + 3);
        auto field = [&](unsigned k) { return b.CreateLoad(f32, b.CreateStructGEP(vec3, v, k)); };
        llvm::Value *x = field(0), *y = field(1), *z = field(2);
        llvm::Value *acc = b.CreateFAdd(b.CreateFAdd(b.CreateFMul(x, x), b.CreateFMul(y, y)), b.CreateFMul(z, z));
        acc = b.CreateFAdd(acc, llvm::ConstantFP::get(f32, (double)n));
        b.CreateStore(b.CreateFAdd(b.CreateLoad(f32, sum), acc), sum);
        b.CreateBr(step);

        b.SetInsertPoint(step);
        at(line + 2);
        b.CreateStore(b.CreateAdd(b.CreateLoad(i64, i), b.getInt64(1)), i);
        b.CreateBr(cond);

        b.SetInsertPoint(done);
        at(line + 5);
        llvm::Value *s = b.CreateLoad(f32, sum);
        b.CreateCondBr(b.CreateFCmpOGT(s, llvm::ConstantFP::get(f32, 1e9)), err, ok);
        b.SetInsertPoint(err);
        at(line + 5);
        b.CreateRet(llvm::ConstantStruct::get(result, {zero, b.getInt16(1)}));
        b.SetInsertPoint(ok);
        at(line + 6);
        b.CreateRet(b.CreateInsertValue(llvm::ConstantStruct::get(result, {zero, b.getInt16(0)}), s, 0));
        if (dbg) dbg->di.finalizeSubprogram(sp);
    }
    if (dbg) dbg->di.finalize();
    return m;
}

// 生成 → 校验 → 出目标文件，一趟用一个新的 LLVMContext（和常驻进程里一个任务一个上下文一样）
static bool big_to_object(llvm::TargetMachine &tm, bool debug, llvm::SmallVectorImpl<char> &obj, int first = 0,
                          int count = 400, double *t_gen = nullptr, double *t_verify = nullptr,
                          double *t_codegen = nullptr) {
    llvm::LLVMContext ctx;
    double t0 = now_ms();
    auto m = build_big(ctx, tm, debug, first, count);
    double t1 = now_ms();
    if (!verify(*m)) return false;
    double t2 = now_ms();
    bool ok = emit_object(*m, tm, obj);
    double t3 = now_ms();
    if (t_gen) *t_gen = t1 - t0;
    if (t_verify) *t_verify = t2 - t1;
    if (t_codegen) *t_codegen = t3 - t2;
    return ok;
}

static int cmd_codegen() {
    int problems = 0;
    llvm::SmallVector<char, 0> obj;
    write_text(path_of("big.c"), big_source());

    double t0 = now_ms();
    auto tm = make_tm();
    std::printf("create TargetMachine: %.1f ms\n", now_ms() - t0);

    // 1. 对照：clang 进程内编同样的 C
    bench("big.c via clang -O0 -g", 5, [&] { return compile_c(path_of("big.c"), obj); });
    size_t c_size = obj.size();
    bench("big.c via clang -O0 (no -g)", 5,
          [&] { return compile_c(path_of("big.c"), obj, {"-O0", "-std=gnu23", "-fwrapv", "-fno-strict-aliasing"}); });

    // 2. 直接生成 IR：分开量 生成 / 校验 / 后端
    for (bool debug : {false, true}) {
        std::printf("IR -O0%s: gen / verify / codegen / total ms\n", debug ? " -g" : "");
        for (int r = 0; r < 5; r++) {
            double g, v, c;
            if (!big_to_object(*tm, debug, obj, 0, 400, &g, &v, &c)) problems++;
            std::printf("   %6.1f %6.1f %6.1f %6.1f  (%zu bytes)\n", g, v, c, g + v + c, obj.size());
        }
    }
    std::printf("  object size: clang -O0 -g %zu bytes, IR -O0 -g %zu bytes\n", c_size, obj.size());

    // 3. O2：优化 + 后端
    auto tm2 = make_tm(llvm::CodeGenOptLevel::Default);
    bench("IR -O2 -g (optimize + codegen)", 5, [&] {
        llvm::LLVMContext ctx;
        auto m = build_big(ctx, *tm2, true);
        optimize(*m, *tm2, llvm::OptimizationLevel::O2);
        return verify(*m) && emit_object(*m, *tm2, obj);
    });
    bench("big.c via clang -O2 -g", 3,
          [&] { return compile_c(path_of("big.c"), obj, {"-O2", "-g", "-std=gnu23", "-fwrapv", "-fno-strict-aliasing"}); });

    // 4. 一个函数一个模块：400 个模块各编一次，比一个模块装 400 个函数
    {
        double t = now_ms();
        size_t total = 0;
        for (int n = 0; n < 400; n++) {
            if (!big_to_object(*tm, true, obj, n, 1)) problems++;
            total += obj.size();
        }
        std::printf("400 modules x 1 function, -O0 -g: %.1f ms total, %.2f ms each, %zu bytes total\n", now_ms() - t,
                    (now_ms() - t) / 400, total);
    }

    // 5. 热补丁那么大的模块：一个函数
    bench("1 function module -O0 -g", 10, [&] { return big_to_object(*tm, true, obj, 7, 1); });

    // 6. 并行：每个线程自己的 LLVMContext 和 TargetMachine；同一份输入产物要一个字节都不差
    for (int threads : {1, 8, 32}) {
        int per = threads == 1 ? 6 : 4;
        std::atomic<int> fails{0};
        std::atomic<uint64_t> first{0};
        double t = now_ms();
        std::vector<std::thread> pool;
        for (int k = 0; k < threads; k++)
            pool.emplace_back([&] {
                auto my_tm = make_tm();
                llvm::SmallVector<char, 0> o;
                for (int i = 0; i < per; i++) {
                    if (!big_to_object(*my_tm, true, o)) {
                        fails++;
                        continue;
                    }
                    uint64_t expect = 0, h = fnv1a(o);
                    first.compare_exchange_strong(expect, h);
                    if (h != first.load()) fails++;
                }
            });
        for (auto &th : pool) th.join();
        double wall = now_ms() - t;
        std::printf("IR -O0 -g %2d threads x %d: wall %7.1f ms, %6.1f ms/job, fails %d\n", threads, per, wall,
                    wall / (threads * per), fails.load());
        problems += fails.load();
    }

    // 7. 坏 IR：返回类型对不上；校验报错、不进后端，之后接着编正常的
    {
        llvm::LLVMContext ctx;
        auto m = new_module(ctx, "bad", *tm);
        llvm::IRBuilder<> b(ctx);
        auto *f = llvm::Function::Create(llvm::FunctionType::get(b.getInt32Ty(), false), llvm::Function::ExternalLinkage,
                                         "bad", *m);
        b.SetInsertPoint(llvm::BasicBlock::Create(ctx, "entry", f));
        b.CreateRet(llvm::ConstantFP::get(b.getFloatTy(), 1.0));
        std::string why;
        bool ok = verify(*m, &why);
        std::string first_line = why.substr(0, why.find('\n'));
        std::printf("bad IR rejected by the verifier: %s (%s)\n", ok ? "NO" : "yes", first_line.c_str());
        if (ok) problems++;
        if (!big_to_object(*tm, true, obj)) problems++;
    }

    // 8. 长跑：300 次生成 + 出目标文件，看内存
    std::printf("long run (300 x IR -O0 -g), private memory:\n  start %.1f MB", mb(private_bytes()));
    uint64_t h0 = 0;
    int changed = 0;
    for (int i = 1; i <= 300; i++) {
        if (!big_to_object(*tm, true, obj)) problems++;
        uint64_t h = fnv1a(obj);
        if (!h0) h0 = h;
        else if (h != h0) changed++;
        if (i % 50 == 0) std::printf(" | %d: %.1f MB", i, mb(private_bytes()));
    }
    std::printf("\n  outputs differing from the first: %d\n", changed);
    problems += changed;
    std::printf("codegen: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

// ---- debug：生成带调试信息的程序，lldb 按 main.bsl 的行断点、单步 ----

static const char *kMainBsl = R"(// ir_route debug 的源码：只给调试器看行号和变量名，IR 由 ir_route 直接生成
const Point = struct { x: i32, y: i32 };

fn add(a: i32, b: i32) i32 {
    const s = a + b;
    return s;
}

pub fn main() i32 {
    var p = Point{ .x = 3, .y = 4 };
    var total: i32 = 0;
    for (0..3) |i| {
        total = add(total, p.x * i);
    }
    return total - 9;
}
)";

static std::unique_ptr<llvm::Module> build_main(llvm::LLVMContext &ctx, const llvm::TargetMachine &tm) {
    auto m = new_module(ctx, "main", tm);
    Dbg dbg(*m, "main.bsl");
    llvm::IRBuilder<> b(ctx);
    llvm::Type *i32 = b.getInt32Ty();
    auto *point = llvm::StructType::create(ctx, {i32, i32}, "main.Point");
    llvm::DIType *t_i32 = dbg.basic("i32", 32, llvm::dwarf::DW_ATE_signed);
    llvm::DIType *t_point = dbg.record("main.Point", 64, 32, {{"x", t_i32, 0}, {"y", t_i32, 32}});

    // fn add(a: i32, b: i32) i32 —— 第 4～7 行
    auto *add = llvm::Function::Create(llvm::FunctionType::get(i32, {i32, i32}, false),
                                       llvm::Function::ExternalLinkage, "main.add", *m);
    llvm::DISubprogram *sp = dbg.function(add, "main.add", 4, {t_i32, t_i32, t_i32});
    auto at = [&](unsigned line) { b.SetCurrentDebugLocation(llvm::DILocation::get(ctx, line, 5, sp)); };
    b.SetInsertPoint(llvm::BasicBlock::Create(ctx, "entry", add));
    // 序言（alloca、参数存进栈槽）不带位置，同 clang：LLVM 把 prologue_end 放在第一条带位置的指令上，
    // 要是参数存栈也标成函数那一行，Linux 的 lldb step-in 就停在参数存进去之前（读出来全是垃圾值）
    b.SetCurrentDebugLocation(llvm::DebugLoc());
    llvm::Value *a = b.CreateAlloca(i32, nullptr, "a"), *bb = b.CreateAlloca(i32, nullptr, "b"),
                *s = b.CreateAlloca(i32, nullptr, "s");
    b.CreateStore(add->getArg(0), a);
    b.CreateStore(add->getArg(1), bb);
    dbg.local(b, sp, a, "a", t_i32, 4, 1);
    dbg.local(b, sp, bb, "b", t_i32, 4, 2);
    dbg.local(b, sp, s, "s", t_i32, 5);
    at(5);
    b.CreateStore(b.CreateAdd(b.CreateLoad(i32, a), b.CreateLoad(i32, bb)), s);
    at(6);
    b.CreateRet(b.CreateLoad(i32, s));
    dbg.di.finalizeSubprogram(sp);

    // pub fn main() i32 —— 第 9～16 行（就是 C 运行时调的 main）
    auto *mainf = llvm::Function::Create(llvm::FunctionType::get(i32, false), llvm::Function::ExternalLinkage, "main", *m);
    sp = dbg.function(mainf, "main", 9, {t_i32});
    auto block = [&](const char *label) { return llvm::BasicBlock::Create(ctx, label, mainf); };
    llvm::BasicBlock *entry = block("entry"), *cond = block("for.cond"), *body = block("for.body"),
                     *step = block("for.step"), *done = block("for.end");
    b.SetInsertPoint(entry);
    b.SetCurrentDebugLocation(llvm::DebugLoc());
    llvm::Value *p = b.CreateAlloca(point, nullptr, "p"), *total = b.CreateAlloca(i32, nullptr, "total"),
                *i = b.CreateAlloca(i32, nullptr, "i");
    dbg.local(b, sp, p, "p", t_point, 10);
    dbg.local(b, sp, total, "total", t_i32, 11);
    dbg.local(b, sp, i, "i", t_i32, 12);
    at(10);
    b.CreateStore(b.getInt32(3), b.CreateStructGEP(point, p, 0));
    b.CreateStore(b.getInt32(4), b.CreateStructGEP(point, p, 1));
    at(11);
    b.CreateStore(b.getInt32(0), total);
    at(12);
    b.CreateStore(b.getInt32(0), i);
    b.CreateBr(cond);
    b.SetInsertPoint(cond);
    at(12);
    b.CreateCondBr(b.CreateICmpSLT(b.CreateLoad(i32, i), b.getInt32(3)), body, done);
    b.SetInsertPoint(body);
    at(13);
    llvm::Value *px = b.CreateLoad(i32, b.CreateStructGEP(point, p, 0));
    llvm::Value *prod = b.CreateMul(px, b.CreateLoad(i32, i));
    b.CreateStore(b.CreateCall(add, {b.CreateLoad(i32, total), prod}), total);
    b.CreateBr(step);
    b.SetInsertPoint(step);
    at(12);
    b.CreateStore(b.CreateAdd(b.CreateLoad(i32, i), b.getInt32(1)), i);
    b.CreateBr(cond);
    b.SetInsertPoint(done);
    at(15);
    b.CreateRet(b.CreateSub(b.CreateLoad(i32, total), b.getInt32(9)));
    dbg.di.finalizeSubprogram(sp);
    dbg.di.finalize();
    return m;
}

static int cmd_debug() {
    int problems = 0;
    write_text(path_of("main.bsl"), kMainBsl);
    auto tm = make_tm();
    llvm::LLVMContext ctx;
    double t0 = now_ms();
    auto m = build_main(ctx, *tm);
    std::string why;
    if (!verify(*m, &why)) {
        std::fprintf(stderr, "verify failed:\n%s\n", why.c_str());
        return 1;
    }
    llvm::SmallVector<char, 0> obj;
    if (!emit_object(*m, *tm, obj)) return 1;
    std::printf("main.bsl -> IR -> main.o: %.1f ms, %zu bytes\n", now_ms() - t0, obj.size());
    write_bytes(path_of("main.o"), obj);
    std::string exe = path_of(std::string("main") + kExeExt);
    ToolResult link = link_exe({path_of("main.o")}, exe);
    if (link.rc != 0) {
        std::fprintf(stderr, "link failed:\n%s\n", link.text.c_str());
        return 1;
    }
    ToolResult run = run_tool(exe, {}, "main.run");
    std::printf("main exits with %d (want 0)\n", run.rc);
    if (run.rc != 0) problems++;

    std::string lldb = tool_path("lldb");
    // 断住以后关掉断点：Windows 的 lldb 在 next 正好停在断点的地址上时，下一次继续会当成又撞上了这个断点（tests/debug/debug.py 同样）
    std::vector<std::string> cmds = {"b main.bsl:13",          "run", "frame variable", "breakpoint disable 1", "next",
                                     "next",                   "frame variable total i", "thread step-in",
                                     "frame variable a b",     "bt", "kill"};
    std::vector<std::string> args = {"-b"};
    for (auto &c : cmds) {
        args.push_back("-o");
        args.push_back(c);
    }
    args.push_back(exe);
    ToolResult r = run_tool(lldb, args, "main.lldb");
    struct Check {
        const char *what, *pattern;
    } checks[] = {
        {"breakpoint resolves to main.bsl:13", R"(Breakpoint 1: where = \S+`main [\s\S]*?at main\.bsl:13)"},
        {"stops at main.bsl:13 with the .bsl line shown",
         R"(stop reason = breakpoint 1\.1[\s\S]*main at main\.bsl:13[\s\S]*-> 13\s+total = add)"},
        {"locals with .bsl names and a struct value: p = {3, 4}, total = 0, i = 0",
         R"(\) p = [\s\S]*?x = 3[\s\S]*?y = 4[\s\S]*?\) total = 0[\s\S]*?\) i = 0)"},
        {"next steps by .bsl lines (loop header 12, then body 13)",
         R"(step over[\s\S]*?main at main\.bsl:12[\s\S]*?step over[\s\S]*?main at main\.bsl:13)"},
        {"second iteration sees i = 1", R"(\) total = 0\s+\([^)]*\) i = 1)"},
        {"step-in lands in main.add(a=0, b=3)", R"(step in[\s\S]*?main\.add\(a=0, b=3\) at main\.bsl:[45])"},
        {"step-in skips the prologue (stops on line 5)", R"(step in[\s\S]*?main\.add\(a=0, b=3\) at main\.bsl:5)"},
        {"call stack: main.add <- main (main.bsl:13)",
         R"(frame #0: [^\n]*main\.add\(a=0, b=3\) at main\.bsl:[45][\s\S]*frame #1: [^\n]*`main at main\.bsl:13)"},
    };
    for (auto &c : checks) {
        bool ok = std::regex_search(r.text, std::regex(c.pattern));
        std::printf("%s %s\n", ok ? "ok  " : "FAIL", c.what);
        if (!ok) problems++;
    }
    if (problems) std::printf("  full lldb output: %s\n", path_of("main.lldb.out.txt").c_str());
    std::printf("debug: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

// ---- interop：clang 进程内读头文件，按它算的 C 调用约定调 C ----

static const char *kInteropH = R"(#pragma once
#include <stdint.h>
typedef struct { float x, y, z; } Vec3;          // SysV：两个 SSE 寄存器；Win64：12 字节，传地址
typedef struct { double a, b; } Pair;            // SysV：两个 double 寄存器；Win64：16 字节，传地址
typedef struct { int32_t a; char b; } Small;     // 两边都按一个 i64 传
typedef struct { int64_t v[4]; } Big;            // SysV：byval 压栈；Win64：传地址；返回都走 sret
typedef struct { char c; double d; short s; long long q; float f; } Mixed;   // 中间有空洞
typedef struct { char tag; int vals[3]; char tail; } WithArray;
typedef struct { char c; long double ld; } WithLongDouble;
typedef struct { char c; _Alignas(16) int x; } Aligned16;
typedef struct { char tag; Vec3 pos; Small s; } Nested;
#define INTEROP_BIAS 7
#define INTEROP_SCALE 2.5
void report_i(const char *name, long long got, long long want);
void report_f(const char *name, double got, double want);
int report_failures(void);
Vec3 vec3_add(Vec3 a, Vec3 b);
float vec3_dot(Vec3 a, Vec3 b);
double pair_sum(Pair p);
Small small_make(int32_t a, char b);
Big big_make(int64_t seed);
int64_t big_sum(Big b);
uint8_t u8_inc(uint8_t x);
int16_t i16_neg(int16_t x);
int variadic_sum(int n, ...);
double variadic_avg(int n, ...);
typedef int (*IntFn)(int);
typedef Vec3 (*VecFn)(Vec3 v, float k);
typedef Big (*BigFn)(Big b);
int apply_int(IntFn f, int x);
Vec3 apply_vec(VecFn f, Vec3 v, float k);
int64_t apply_big(BigFn f, int64_t seed);
Mixed mixed_make(void);
Nested nested_make(void);
extern int interop_counter;
int counter_get(void);
static inline int inline_mul(int a, int b) { return a * b + INTEROP_BIAS; }
)";

static const char *kInteropC = R"(#include "interop.h"
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
int interop_counter = 40;
static int failures;
void report_i(const char *name, long long got, long long want) {
    if (got == want) printf("ok   %-22s %lld\n", name, got);
    else { printf("FAIL %-22s %lld, want %lld\n", name, got, want); failures++; }
}
void report_f(const char *name, double got, double want) {
    if (fabs(got - want) < 1e-9) printf("ok   %-22s %g\n", name, got);
    else { printf("FAIL %-22s %g, want %g\n", name, got, want); failures++; }
}
int report_failures(void) { printf("interop: %d failures\n", failures); return failures; }
Vec3 vec3_add(Vec3 a, Vec3 b) { return (Vec3){ a.x + b.x, a.y + b.y, a.z + b.z }; }
float vec3_dot(Vec3 a, Vec3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
double pair_sum(Pair p) { return p.a + p.b; }
Small small_make(int32_t a, char b) { return (Small){ a, b }; }
Big big_make(int64_t seed) { Big r; for (int i = 0; i < 4; i++) r.v[i] = seed + i; return r; }
int64_t big_sum(Big b) { return b.v[0] + b.v[1] + b.v[2] + b.v[3]; }
uint8_t u8_inc(uint8_t x) { return (uint8_t)(x + 1); }
int16_t i16_neg(int16_t x) { return (int16_t)-x; }
int variadic_sum(int n, ...) { va_list ap; va_start(ap, n); int s = 0; for (int i = 0; i < n; i++) s += va_arg(ap, int); va_end(ap); return s; }
double variadic_avg(int n, ...) { va_list ap; va_start(ap, n); double s = 0; for (int i = 0; i < n; i++) s += va_arg(ap, double); va_end(ap); return s / n; }
int apply_int(IntFn f, int x) { return f(x); }
Vec3 apply_vec(VecFn f, Vec3 v, float k) { return f(v, k); }
int64_t apply_big(BigFn f, int64_t seed) { Big r = f(big_make(seed)); return r.v[0] * 1000 + r.v[1] * 100 + r.v[2] * 10 + r.v[3]; }
Mixed mixed_make(void) { return (Mixed){ 'm', 2.5, -7, 1LL << 40, 0.5f }; }
Nested nested_make(void) { return (Nested){ 'n', { 1, 2, 3 }, { 9, 'z' } }; }
int counter_get(void) { return interop_counter; }
)";

static const char *kWantFns[] = {"report_i",     "report_f",     "report_failures", "vec3_add",  "vec3_dot",
                                 "pair_sum",     "small_make",   "big_make",        "big_sum",   "u8_inc",
                                 "i16_neg",      "variadic_sum", "variadic_avg",    "apply_int", "apply_vec",
                                 "apply_big",    "mixed_make",   "nested_make",     "counter_get", "inline_mul"};
static const char *kWantFnTypes[] = {"IntFn", "VecFn", "BigFn"};
static const char *kWantRecords[] = {"Vec3",  "Pair",           "Small",     "Big",   "Mixed",
                                     "WithArray", "WithLongDouble", "Aligned16", "Nested"};
static const char *kWantMacros[] = {"INTEROP_BIAS", "INTEROP_SCALE"};
static const char *kWantGlobals[] = {"interop_counter"};

// 读 interop.h（import 用的小文件就一行 #include，相当于 basalt 的 `import c "interop.h"`）
static bool import_header(llvm::LLVMContext &lc, Imported &out, const std::vector<std::string> &flags) {
    write_text(path_of("interop.h"), kInteropH);
    write_text(path_of("interop_import.c"), "#include \"interop.h\"\n");
    ImportRequest req;
    req.fns.assign(std::begin(kWantFns), std::end(kWantFns));
    req.fn_types.assign(std::begin(kWantFnTypes), std::end(kWantFnTypes));
    req.records.assign(std::begin(kWantRecords), std::end(kWantRecords));
    req.macros.assign(std::begin(kWantMacros), std::end(kWantMacros));
    req.globals.assign(std::begin(kWantGlobals), std::end(kWantGlobals));
    return import_file(lc, path_of("interop_import.c"), flags, req, out);
}

// basalt 这边给 C 的三个回调（apply_int / apply_vec / apply_big 调它们）
static void define_callbacks(Emitter &e, llvm::Function *&twice, llvm::Function *&scale, llvm::Function *&rev) {
    llvm::IRBuilder<> &b = e.b;
    twice = e.define("bs_twice", e.im.fn_types.at("IntFn"), [&](std::vector<llvm::Value *> &a) {
        return e.scalar(b.getInt32Ty(), b.CreateMul(b.CreateLoad(b.getInt32Ty(), a[0]), b.getInt32(2)));
    });
    scale = e.define("bs_scale", e.im.fn_types.at("VecFn"), [&](std::vector<llvm::Value *> &a) {
        llvm::Value *k = e.load_f32(a[1]), *out = e.record("Vec3");
        for (const char *f : {"x", "y", "z"})
            b.CreateStore(b.CreateFMul(e.load_f32(e.field("Vec3", a[0], f)), k), e.field("Vec3", out, f));
        return out;
    });
    rev = e.define("bs_big_rev", e.im.fn_types.at("BigFn"), [&](std::vector<llvm::Value *> &a) {
        llvm::Value *out = e.record("Big");
        llvm::Type *i64 = b.getInt64Ty();
        for (int i = 0; i < 4; i++) {
            llvm::Value *v = b.CreateLoad(i64, b.CreateConstInBoundsGEP1_64(i64, e.field("Big", a[0], "v"), i));
            b.CreateStore(v, b.CreateConstInBoundsGEP1_64(i64, e.field("Big", out, "v"), 3 - i));
        }
        return out;
    });
}

static void print_import(const Imported &im) {
    std::printf("import interop.h in-process: %.1f ms\n", im.ms);
    for (const char *name : {"vec3_add", "pair_sum", "small_make", "big_sum", "u8_inc", "variadic_avg"}) {
        const CallPlan &p = im.fns.at(name);
        std::string args;
        for (auto &a : p.args) args += (args.empty() ? "" : ", ") + describe(a, false);
        std::printf("  %-13s ret %-26s args %s%s\n", name, describe(p.ret, true).c_str(), args.c_str(),
                    p.variadic ? ", ..." : "");
    }
    for (auto &n : im.notes) std::printf("  %s\n", n.c_str());
    for (auto &[k, v] : im.macros) std::printf("  macro %s = %s\n", k.c_str(), v.c_str());
}

static int cmd_interop() {
    int problems = 0;
    llvm::LLVMContext lc;
    Imported im;
    if (!import_header(lc, im, {"-O0", "-std=gnu23"})) return 1;
    print_import(im);
    problems += im.abi_mismatch;

    auto tm = make_tm();
    llvm::Module &m = *im.module;
    std::string own_dl = tm->createDataLayout().getStringRepresentation();
    std::printf("data layout: clang's module %s ours\n", m.getDataLayoutStr() == own_dl ? "==" : "!=");
    if (m.getDataLayoutStr() != own_dl) problems++;

    Emitter e(m, im);
    llvm::IRBuilder<> &b = e.b;
    llvm::Function *twice, *scale, *rev;
    define_callbacks(e, twice, scale, rev);

    auto *mainf = llvm::Function::Create(llvm::FunctionType::get(b.getInt32Ty(), false),
                                         llvm::Function::ExternalLinkage, "main", m);
    b.SetInsertPoint(llvm::BasicBlock::Create(lc, "entry", mainf));
    llvm::Type *i8 = b.getInt8Ty(), *i16 = b.getInt16Ty(), *i32 = b.getInt32Ty(), *i64 = b.getInt64Ty();
    llvm::Type *f32 = b.getFloatTy(), *f64 = b.getDoubleTy(), *ptr = b.getPtrTy();

    llvm::Value *r = e.call("vec3_add", {e.vec3(1, 2, 3), e.vec3(4, 5, 6)});
    e.report_f("vec3_add.x", e.load_f32(e.field("Vec3", r, "x")), 5);
    e.report_f("vec3_add.z", e.load_f32(e.field("Vec3", r, "z")), 9);
    e.report_f("vec3_dot", e.load_f32(e.call("vec3_dot", {e.vec3(1, 2, 3), e.vec3(4, 5, 6)})), 32);
    llvm::Value *pair = e.record("Pair");
    b.CreateStore(llvm::ConstantFP::get(f64, 1.5), e.field("Pair", pair, "a"));
    b.CreateStore(llvm::ConstantFP::get(f64, 2.25), e.field("Pair", pair, "b"));
    e.report_f("pair_sum", b.CreateLoad(f64, e.call("pair_sum", {pair})), 3.75);
    r = e.call("small_make", {e.i32(-5), e.scalar(i8, b.getInt8('x'))});
    e.report_i("small_make.a", b.CreateLoad(i32, e.field("Small", r, "a")), -5);
    e.report_i("small_make.b", b.CreateLoad(i8, e.field("Small", r, "b")), 'x');
    llvm::Value *big = e.call("big_make", {e.scalar(i64, b.getInt64(10))});
    e.report_i("big_make.v[3]", b.CreateLoad(i64, b.CreateConstInBoundsGEP1_64(i64, e.field("Big", big, "v"), 3)), 13);
    e.report_i("big_sum", b.CreateLoad(i64, e.call("big_sum", {big})), 46);
    e.report_i("u8_inc(255)", b.CreateZExt(b.CreateLoad(i8, e.call("u8_inc", {e.scalar(i8, b.getInt8(255))})), i32), 0);
    e.report_i("u8_inc(41)", b.CreateLoad(i8, e.call("u8_inc", {e.scalar(i8, b.getInt8(41))})), 42);
    e.report_i("i16_neg(-300)", b.CreateLoad(i16, e.call("i16_neg", {e.scalar(i16, b.getInt16(-300))})), 300);
    e.report_i("variadic_sum", b.CreateLoad(i32, e.call("variadic_sum", {e.i32(4)},
                                                        {b.getInt32(1), b.getInt32(2), b.getInt32(3), b.getInt32(4)})),
               10);
    e.report_f("variadic_avg (doubles)",
               b.CreateLoad(f64, e.call("variadic_avg", {e.i32(3)},
                                        {llvm::ConstantFP::get(f64, 1.0), llvm::ConstantFP::get(f64, 2.0),
                                         llvm::ConstantFP::get(f64, 6.0)})),
               3.0);
    e.report_i("apply_int(bs_twice)", b.CreateLoad(i32, e.call("apply_int", {e.scalar(ptr, twice), e.i32(21)})), 42);
    r = e.call("apply_vec", {e.scalar(ptr, scale), e.vec3(1, 2, 3), e.f32(2)});
    e.report_f("apply_vec(bs_scale).x", e.load_f32(e.field("Vec3", r, "x")), 2);
    e.report_f("apply_vec(bs_scale).z", e.load_f32(e.field("Vec3", r, "z")), 6);
    e.report_i("apply_big(bs_big_rev)",
               b.CreateLoad(i64, e.call("apply_big", {e.scalar(ptr, rev), e.scalar(i64, b.getInt64(1))})), 4321);
    e.report_i("inline_mul (static inline)", b.CreateLoad(i32, e.call("inline_mul", {e.i32(6), e.i32(7)})), 49);
    e.report_i("macro INTEROP_BIAS", b.getInt32(std::atoi(im.macros["INTEROP_BIAS"].c_str())), 7);
    e.report_f("macro INTEROP_SCALE", llvm::ConstantFP::get(f64, std::atof(im.macros["INTEROP_SCALE"].c_str())), 2.5);
    llvm::GlobalVariable *counter = m.getGlobalVariable("interop_counter");
    e.report_i("interop_counter", b.CreateLoad(i32, counter), 40);
    b.CreateStore(b.getInt32(41), counter);
    e.report_i("counter_get after store", b.CreateLoad(i32, e.call("counter_get", {})), 41);
    r = e.call("mixed_make", {});
    e.report_i("mixed.c", b.CreateLoad(i8, e.field("Mixed", r, "c")), 'm');
    e.report_f("mixed.d", b.CreateLoad(f64, e.field("Mixed", r, "d")), 2.5);
    e.report_i("mixed.s", b.CreateLoad(i16, e.field("Mixed", r, "s")), -7);
    e.report_i("mixed.q", b.CreateLoad(i64, e.field("Mixed", r, "q")), 1LL << 40);
    e.report_f("mixed.f", e.load_f32(e.field("Mixed", r, "f")), 0.5);
    r = e.call("nested_make", {});
    llvm::Value *pos = e.field("Nested", r, "pos");
    e.report_f("nested.pos.z", e.load_f32(e.field("Vec3", pos, "z")), 3);
    e.report_i("nested.s.b", b.CreateLoad(i8, e.field("Small", e.field("Nested", r, "s"), "b")), 'z');
    b.CreateRet(b.CreateLoad(i32, e.call("report_failures", {})));
    (void)f32;

    std::string why;
    if (!verify(m, &why)) {
        std::fprintf(stderr, "verify failed:\n%s\n", why.c_str());
        return 1;
    }
    llvm::SmallVector<char, 0> obj;
    if (!emit_object(m, *tm, obj)) return 1;
    write_bytes(path_of("interop_bs.o"), obj);
    write_text(path_of("interop.c"), kInteropC);
    if (!compile_c(path_of("interop.c"), obj)) return 1;
    write_bytes(path_of("interop_c.o"), obj);
    std::string exe = path_of(std::string("interop") + kExeExt);
    ToolResult link = link_exe({path_of("interop_bs.o"), path_of("interop_c.o")}, exe);
    if (link.rc != 0) {
        std::fprintf(stderr, "link failed:\n%s\n", link.text.c_str());
        return 1;
    }
    ToolResult run = run_tool(exe, {}, "interop.run");
    std::printf("%s", run.text.c_str());
    if (run.rc != 0) problems++;
    std::printf("interop: %s (%d problems; %d struct layouts differ from basalt's own rule)\n",
                problems ? "FAILED" : "all as expected", problems, im.layout_diff);
    return problems ? 1 : 0;
}

// ---- lto：C 编成 IR，和 basalt 的模块链成一个，一起 O2 ----

static int cmd_lto() {
    int problems = 0;
    llvm::LLVMContext lc;
    Imported im;
    // 读头文件也按 -O2：-O0 时 clang 给 static inline 加 optnone / noinline，就内联不了
    const std::vector<std::string> o2 = {"-O2", "-std=gnu23", "-fwrapv", "-fno-strict-aliasing"};
    if (!import_header(lc, im, o2)) return 1;
    auto tm = make_tm(llvm::CodeGenOptLevel::Default);
    llvm::Module &m = *im.module;

    // C 源码在同一个 LLVMContext 里编成 IR 模块（不出目标文件）
    write_text(path_of("interop.c"), kInteropC);
    double t0 = now_ms();
    auto vfs = llvm::vfs::getRealFileSystem();
    Diags d(*vfs);
    auto inv = make_invocation(path_of("interop.c"), d, vfs, o2);
    clang::EmitLLVMOnlyAction act(&lc);
    if (!inv || !run_action(std::move(inv), d, vfs, act)) return 1;
    std::unique_ptr<llvm::Module> c_mod = act.takeModule();
    std::printf("interop.c -> IR module in-process: %.1f ms\n", now_ms() - t0);

    Emitter e(m, im);
    llvm::IRBuilder<> &b = e.b;
    llvm::Function *twice, *scale, *rev;
    define_callbacks(e, twice, scale, rev);
    // bs.probe_dot() f32：调 C 的 vec3_dot({1,2,3}, {4,5,6})，内联 + 常量折叠后应该直接返回 32
    auto *probe = llvm::Function::Create(llvm::FunctionType::get(b.getFloatTy(), false),
                                         llvm::Function::ExternalLinkage, "bs.probe_dot", m);
    b.SetInsertPoint(llvm::BasicBlock::Create(lc, "entry", probe));
    b.CreateRet(e.load_f32(e.call("vec3_dot", {e.vec3(1, 2, 3), e.vec3(4, 5, 6)})));
    // bs.probe_cb(x) i32：调 C 的 apply_int(bs_twice, x)，C 再经函数指针调回 basalt；全内联后就是 x * 2
    auto *probe2 = llvm::Function::Create(llvm::FunctionType::get(b.getInt32Ty(), {b.getInt32Ty()}, false),
                                          llvm::Function::ExternalLinkage, "bs.probe_cb", m);
    b.SetInsertPoint(llvm::BasicBlock::Create(lc, "entry", probe2));
    b.CreateRet(b.CreateLoad(b.getInt32Ty(),
                             e.call("apply_int", {e.scalar(b.getPtrTy(), twice), e.scalar(b.getInt32Ty(), probe2->getArg(0))})));
    std::printf("before linking: probe_dot has %d calls, probe_cb has %d calls\n", count_calls(*probe), count_calls(*probe2));

    t0 = now_ms();
    if (llvm::Linker::linkModules(m, std::move(c_mod))) {
        std::fprintf(stderr, "link of IR modules failed\n");
        return 1;
    }
    double t_link = now_ms() - t0;
    t0 = now_ms();
    optimize(m, *tm, llvm::OptimizationLevel::O2);
    std::printf("link IR modules %.1f ms, O2 %.1f ms\n", t_link, now_ms() - t0);
    std::string why;
    if (!verify(m, &why)) {
        std::fprintf(stderr, "verify failed:\n%s\n", why.c_str());
        return 1;
    }
    int c1 = count_calls(*probe), c2 = count_calls(*probe2);
    std::printf("after O2: probe_dot has %d calls, probe_cb has %d calls\n%s%s", c1, c2, ir_text(*probe).c_str(),
                ir_text(*probe2).c_str());
    bool folded = probe->front().getTerminator() &&
                  ir_text(*probe->front().getTerminator()).find("3.2") != std::string::npos;
    std::printf("vec3_dot inlined and folded to a constant: %s\n", folded ? "yes" : "NO");
    std::printf("apply_int and the bs_twice callback both inlined: %s\n", c2 == 0 ? "yes" : "NO");
    if (c1 != 0 || !folded) problems++;
    if (c2 != 0) problems++;
    llvm::SmallVector<char, 0> obj;
    if (!emit_object(m, *tm, obj)) problems++;
    std::printf("lto: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

// ---- hot：一个函数的模块编成补丁，链成动态库，装进在跑的进程 ----

static int cmd_hot() {
    int problems = 0;
    double t0 = now_ms();
    auto tm = make_tm();
    std::printf("TargetMachine: %.1f ms (once per session)\n", now_ms() - t0);
    std::printf("%-4s %9s %9s %9s %9s  %s\n", "rev", "compile", "link", "load", "total", "result");
    for (int rev = 2; rev <= 11; rev++) {
        double t_start = now_ms();
        llvm::SmallVector<char, 0> obj;
        {
            llvm::LLVMContext ctx;
            auto m = new_module(ctx, "patch", *tm);
            llvm::IRBuilder<> b(ctx);
            auto *f = llvm::Function::Create(llvm::FunctionType::get(b.getInt32Ty(), {b.getInt32Ty()}, false),
                                             llvm::Function::ExternalLinkage, "patch_compute", *m);
            b.SetInsertPoint(llvm::BasicBlock::Create(ctx, "entry", f));
            b.CreateRet(b.CreateAdd(b.CreateMul(f->getArg(0), b.getInt32(rev)), b.getInt32(1)));
            if (!verify(*m) || !emit_object(*m, *tm, obj)) return 1;
        }
        std::string obj_path = path_of("irpatch" + std::to_string(rev) + ".o");
        std::string lib_path = path_of("irpatch" + std::to_string(rev) + kDylibExt);
        write_bytes(obj_path, obj);
        double t_compiled = now_ms();
        // 链成动态库：还是起 clang driver + lld；常驻进程里换成补丁专用的链接器（存档实测约 10 ms）
        ToolResult link = link_dylib({obj_path}, lib_path);
        if (link.rc != 0) {
            std::fprintf(stderr, "link failed (%d): %s\n", link.rc, link.text.c_str());
            return 1;
        }
        double t_linked = now_ms();
        void *lib = load_dylib(lib_path);
        auto fn = lib ? (int (*)(int))find_symbol(lib, "patch_compute") : nullptr;
        double t_loaded = now_ms();
        int got = fn ? fn(10) : -1, want = 10 * rev + 1;
        if (got != want) problems++;
        std::printf("%-4d %9.2f %9.1f %9.1f %9.1f  patch_compute(10) = %d%s\n", rev, t_compiled - t_start,
                    t_linked - t_compiled, t_loaded - t_linked, t_loaded - t_start, got, got == want ? "" : "  <-- wrong");
    }
    std::printf("hot: %s\n", problems ? "FAILED" : "every revision ran the new code");
    return problems ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        std::fprintf(stderr, "usage: ir_route codegen|debug|interop|lto|hot <clang> <out_dir>\n");
        return 2;
    }
    std::string cmd = argv[1];
    g_clang = argv[2];
    g_out_dir = argv[3];
    init_llvm();
    if (cmd == "codegen") return cmd_codegen();
    if (cmd == "debug") return cmd_debug();
    if (cmd == "interop") return cmd_interop();
    if (cmd == "lto") return cmd_lto();
    if (cmd == "hot") return cmd_hot();
    std::fprintf(stderr, "unknown command %s\n", cmd.c_str());
    return 2;
}
