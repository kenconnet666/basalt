// 验证无栈协程走 LLVM 的协程 pass（docs/llvm.md 第 2 节，用户 2026-12-09 定），用 switch 降级（clang 的 C++20 协程用的那种）。
// IR 照 clang 编 C++20 协程时生成的样子（-Xclang -disable-llvm-passes 看拆分前的 IR）手写：
//   coro run   <clang> <out_dir>   生成器、await 链（对称转移，20 万层不爆栈）、await 处标 coro_elide_safe 把子任务的帧放进调用方的帧；
//                                   O0 / O2 两档编、链、跑，数帧分配了几次；O2 看生成器的分配消掉没有、常量折叠没有
//   coro debug <clang> <out_dir>   O0 带调试信息：lldb 在生成器里按 .bsl 的行断点、看跨让出还活着的变量、调用栈
#include "ir.h"

#include <llvm/IR/Intrinsics.h>
#include <llvm/IR/MDBuilder.h>

#include <regex>

using namespace spike;
namespace I = llvm::Intrinsic;

static const char *kCoroBsl = R"BSL(// coro 验证的源码：只给调试器看行号和变量名，IR 由 coro.cpp 直接生成
async fn count(n: u32) co.Gen(u32) {
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        yield i;
    }
}

fn gen_total(n: u32) u64 {
    var g = count(n);
    var sum: u64 = 0;
    while (g.next()) |x| sum += x;
    return sum;
}
)BSL";

// 运行时（帧的分配器，数分配次数）和驱动；basalt 那边导出 bs_* 几个函数
static const char *kCoroRt = R"C(#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
long long bs_co_allocs, bs_co_frees, bs_co_frame_size;
void *bs_co_alloc(uint64_t size) { bs_co_allocs++; bs_co_frame_size = (long long)size; return malloc(size); }
void bs_co_free(void *p) { bs_co_frees++; free(p); }
uint64_t bs_gen_total(uint32_t n);
uint64_t bs_gen_total10(void);
int32_t bs_run_chain(int32_t depth);
int32_t bs_run_pair(int32_t n);
int32_t bs_run_pair_elided(int32_t n);
static double now_ns(void) { struct timespec ts; timespec_get(&ts, TIME_UTC); return ts.tv_sec * 1e9 + ts.tv_nsec; }
static void reset(void) { bs_co_allocs = bs_co_frees = bs_co_frame_size = 0; }
int main(void) {
    int fails = 0;
    reset();
    uint64_t t = bs_gen_total(10);
    printf("gen_total(10) = %llu (want 45): frame allocations %lld, frees %lld, frame %lld bytes\n",
           (unsigned long long)t, bs_co_allocs, bs_co_frees, bs_co_frame_size);
    if (t != 45 || bs_co_allocs != bs_co_frees) fails++;
    reset();
    t = bs_gen_total10();
    printf("gen_total10() = %llu (want 45): frame allocations %lld\n", (unsigned long long)t, bs_co_allocs);
    if (t != 45 || bs_co_allocs != bs_co_frees) fails++;
    enum { depth = 200000, pairs = 1000000 };
    reset();
    double t0 = now_ns();
    int32_t r = bs_run_chain(depth);
    double ns = now_ns() - t0;
    printf("chain(%d) = %d (want %d): frame allocations %lld, frees %lld, frame %lld bytes, %.1f ns per await\n",
           depth, r, depth + 2, bs_co_allocs, bs_co_frees, bs_co_frame_size, ns / (depth + 1));
    if (r != depth + 2 || bs_co_allocs != bs_co_frees) fails++;
    for (int elided = 0; elided < 2; elided++) {
        reset();
        t0 = now_ns();
        r = elided ? bs_run_pair_elided(pairs) : bs_run_pair(pairs);
        ns = now_ns() - t0;
        printf("%s x %d = %d (want %d): %.2f frame allocations per run, %.1f ns per run\n",
               elided ? "pair (await marked coro_elide_safe)" : "pair", pairs, r, 6 * pairs,
               (double)bs_co_allocs / pairs, ns / pairs);
        if (r != 6 * pairs || bs_co_allocs != bs_co_frees) fails++;
    }
    printf("coro: %d failures\n", fails);
    return fails;
}
)C";

// ---- 生成 IR ----

// 一个协程拆分前的骨架：入口里 promise、coro.id、要不要分配、coro.begin；cleanup（还帧的内存）、ret（coro.end + 返回句柄）
struct CoroFrame {
    llvm::Function *f = nullptr;
    llvm::Value *id = nullptr, *hdl = nullptr, *promise = nullptr;
    llvm::BasicBlock *cleanup = nullptr, *ret = nullptr;
};

struct Builder {
    llvm::LLVMContext &ctx;
    llvm::Module &m;
    llvm::IRBuilder<> b;
    llvm::Type *i8, *i32, *i64, *ptr;
    llvm::Constant *null;
    llvm::StructType *gen_promise, *task_promise; // 生成器：{ 值 }；任务：{ 结果, 等它的协程 }
    llvm::FunctionCallee co_alloc, co_free;
    llvm::Function *await_wrapper = nullptr, *final_wrapper = nullptr;
    std::optional<Dbg> dbg;
    llvm::DIType *t_u32 = nullptr, *t_u64 = nullptr;
    llvm::DISubprogram *sp = nullptr; // 正在生成的函数的（没有调试信息时空着）
    bool prof_hints = true;           // 让出点的 switch 标分支权重（对照组关掉）

    Builder(llvm::Module &mod, bool debug) : ctx(mod.getContext()), m(mod), b(ctx) {
        i8 = b.getInt8Ty();
        i32 = b.getInt32Ty();
        i64 = b.getInt64Ty();
        ptr = b.getPtrTy();
        null = llvm::ConstantPointerNull::get(b.getPtrTy());
        gen_promise = llvm::StructType::create(ctx, {i32}, "co.Gen.u32.promise");
        task_promise = llvm::StructType::create(ctx, {i32, ptr}, "co.Task.i32.promise");
        co_alloc = m.getOrInsertFunction("bs_co_alloc", llvm::FunctionType::get(ptr, {i64}, false));
        co_free = m.getOrInsertFunction("bs_co_free", llvm::FunctionType::get(b.getVoidTy(), {ptr}, false));
        if (debug) {
            dbg.emplace(m, "coro.bsl");
            t_u32 = dbg->basic("u32", 32, llvm::dwarf::DW_ATE_unsigned);
            t_u64 = dbg->basic("u64", 64, llvm::dwarf::DW_ATE_unsigned);
        }
    }

    llvm::BasicBlock *block(llvm::Function *f, const char *name) { return llvm::BasicBlock::Create(ctx, name, f); }
    void at(unsigned line) {
        if (sp) b.SetCurrentDebugLocation(llvm::DILocation::get(ctx, line, 5, sp));
    }
    llvm::Value *promise_of(llvm::Value *hdl, llvm::StructType *ty, unsigned align) {
        return b.CreateIntrinsic(I::coro_promise, {}, {hdl, b.getInt32(align), b.getFalse()});
    }

    // 入口（不带调试位置，同序言）：allocas 回调里建局部变量的栈槽；返回时插入点在 coro.begin 之后
    CoroFrame begin(llvm::Function *f, llvm::StructType *promise_ty, unsigned promise_align,
                    const std::function<void()> &allocas = nullptr) {
        CoroFrame c;
        c.f = f;
        f->addFnAttr(llvm::Attribute::PresplitCoroutine);
        llvm::BasicBlock *entry = block(f, "entry"), *alloc = block(f, "coro.alloc"), *start = block(f, "coro.begin");
        c.cleanup = block(f, "coro.cleanup");
        c.ret = block(f, "coro.ret");
        b.SetInsertPoint(entry);
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        auto *pa = b.CreateAlloca(promise_ty, nullptr, "promise");
        pa->setAlignment(llvm::Align(promise_align));
        c.promise = pa;
        if (allocas) allocas();
        // 第一个参数是分配器给的对齐（clang 填 16，同 malloc）
        c.id = b.CreateIntrinsic(I::coro_id, {}, {b.getInt32(16), pa, null, null});
        b.CreateCondBr(b.CreateIntrinsic(I::coro_alloc, {}, {c.id}), alloc, start);
        b.SetInsertPoint(alloc);
        llvm::Value *mem = b.CreateCall(co_alloc, {b.CreateIntrinsic(I::coro_size, {i64}, llvm::ArrayRef<llvm::Value *>())});
        b.CreateBr(start);
        b.SetInsertPoint(start);
        llvm::PHINode *phi = b.CreatePHI(ptr, 2);
        phi->addIncoming(null, entry);
        phi->addIncoming(mem, alloc);
        c.hdl = b.CreateIntrinsic(I::coro_begin, {}, {c.id, phi});
        {
            llvm::IRBuilderBase::InsertPointGuard guard(b);
            llvm::BasicBlock *do_free = block(f, "coro.free"), *dead = block(f, "coro.dead");
            b.SetInsertPoint(c.cleanup);
            llvm::Value *fm = b.CreateIntrinsic(I::coro_free, {}, {c.id, c.hdl});
            b.CreateCondBr(b.CreateIsNotNull(fm), do_free, dead);
            b.SetInsertPoint(do_free);
            b.CreateCall(co_free, {fm});
            b.CreateBr(dead);
            b.SetInsertPoint(dead);
            b.CreateIntrinsic(I::coro_dead, {}, {c.hdl});
            b.CreateBr(c.ret);
            b.SetInsertPoint(c.ret);
            b.CreateIntrinsic(I::coro_end, {}, {null, b.getFalse(), llvm::ConstantTokenNone::get(ctx)});
            b.CreateRet(c.hdl);
        }
        return c;
    }

    // 让出：coro.suspend 的结果 0 → 接着跑（插入点移到新块），1 → 被销毁（去 cleanup），别的 → 挂起（回 ret）。
    // wrapper 不为空时是对称转移：挂起以后调 wrapper(awaiter, 自己)，再尾调它返回的那个协程的 resume（不会越调越深）
    void suspend(CoroFrame &c, bool final, llvm::Function *wrapper = nullptr, llvm::Value *awaiter = nullptr) {
        llvm::Value *save = b.CreateIntrinsic(I::coro_save, {}, {null});
        if (wrapper) b.CreateIntrinsic(I::coro_await_suspend_handle, {}, {awaiter, c.hdl, wrapper});
        llvm::Value *s = b.CreateIntrinsic(I::coro_suspend, {}, {save, b.getInt1(final)});
        llvm::BasicBlock *resume = final ? c.cleanup : block(c.f, "resume");
        llvm::SwitchInst *sw = b.CreateSwitch(s, c.ret, 2);
        sw->addCase(b.getInt8(0), resume);
        sw->addCase(b.getInt8(1), c.cleanup);
        // 恢复是主路径：不标的话三路各算 1/3，让出点后面的代码都被当成冷的，
        // CoroAnnotationElide 按频率的门槛（入口的 55%）就不把子任务的帧放进来
        if (prof_hints) sw->setMetadata(llvm::LLVMContext::MD_prof, llvm::MDBuilder(ctx).createBranchWeights({1, 1000, 1}));
        if (!final) b.SetInsertPoint(resume);
    }

    // await 用的：wrapper(子任务, 自己) 把自己登记成子任务做完以后要接着跑的，返回子任务（马上转去跑它）
    // 任务的最后一次让出用的：wrapper(_, 自己) 返回等着自己的那个协程，没有就返回 noop 协程（回到 resume 它的人）
    void define_wrappers() {
        auto *fty = llvm::FunctionType::get(ptr, {ptr, ptr}, false);
        await_wrapper = llvm::Function::Create(fty, llvm::Function::InternalLinkage, "co.await_wrapper", m);
        final_wrapper = llvm::Function::Create(fty, llvm::Function::InternalLinkage, "co.final_wrapper", m);
        for (llvm::Function *f : {await_wrapper, final_wrapper}) f->addFnAttr(llvm::Attribute::AlwaysInline);
        llvm::IRBuilderBase::InsertPointGuard guard(b);
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        b.SetInsertPoint(block(await_wrapper, "entry"));
        llvm::Value *child = await_wrapper->getArg(0), *self = await_wrapper->getArg(1);
        b.CreateStore(self, b.CreateStructGEP(task_promise, promise_of(child, task_promise, 8), 1));
        b.CreateRet(child);
        b.SetInsertPoint(block(final_wrapper, "entry"));
        llvm::Value *p = promise_of(final_wrapper->getArg(1), task_promise, 8);
        llvm::Value *cont = b.CreateLoad(ptr, b.CreateStructGEP(task_promise, p, 1));
        b.CreateRet(b.CreateSelect(b.CreateIsNotNull(cont), cont, b.CreateIntrinsic(I::coro_noop, llvm::ArrayRef<llvm::Type *>(), llvm::ArrayRef<llvm::Value *>())));
    }

    // async fn name(params) co.Task(i32)：一开始就挂起（等 await 或 run_task 来 resume），body 返回结果
    llvm::Function *task(const char *name, llvm::ArrayRef<llvm::Type *> params,
                         const std::function<llvm::Value *(CoroFrame &)> &body) {
        auto *f = llvm::Function::Create(llvm::FunctionType::get(ptr, params, false), llvm::Function::InternalLinkage,
                                         name, m);
        sp = nullptr;
        CoroFrame c = begin(f, task_promise, 8);
        b.CreateStore(null, b.CreateStructGEP(task_promise, c.promise, 1));
        suspend(c, false);
        llvm::Value *v = body(c);
        b.CreateStore(v, b.CreateStructGEP(task_promise, c.promise, 0));
        suspend(c, true, final_wrapper, c.promise);
        return f;
    }

    // await child：转去跑子任务，它做完时转回来；取结果，销毁子任务的帧
    llvm::Value *await(CoroFrame &c, llvm::Value *child) {
        suspend(c, false, await_wrapper, child);
        llvm::Value *v = b.CreateLoad(i32, b.CreateStructGEP(task_promise, promise_of(child, task_promise, 8), 0));
        b.CreateIntrinsic(I::coro_destroy, {}, {child});
        return v;
    }

    llvm::CallInst *start_task(llvm::Function *f, llvm::ArrayRef<llvm::Value *> args, bool elide_safe) {
        llvm::CallInst *call = b.CreateCall(f, args);
        // 子任务马上被 await、在调用方销毁它的帧之前一定做完：可以把它的帧放进调用方的帧（CoroAnnotationElide）
        if (elide_safe) call->addFnAttr(llvm::Attribute::CoroElideSafe);
        return call;
    }

    // async fn count(n: u32) co.Gen(u32)：coro.bsl 第 2～7 行
    llvm::Function *count() {
        auto *f = llvm::Function::Create(llvm::FunctionType::get(ptr, {i32}, false), llvm::Function::InternalLinkage,
                                         "coro.count", m);
        sp = dbg ? dbg->function(f, "coro.count", 2, {t_u32, t_u32}) : nullptr;
        llvm::Value *n = nullptr, *i = nullptr;
        CoroFrame c = begin(f, gen_promise, 4, [&] {
            n = b.CreateAlloca(i32, nullptr, "n");
            i = b.CreateAlloca(i32, nullptr, "i");
            if (dbg) {
                dbg->local(b, sp, n, "n", t_u32, 2, 1);
                dbg->local(b, sp, i, "i", t_u32, 3);
            }
        });
        llvm::BasicBlock *cond = block(f, "while.cond"), *body = block(f, "while.body"), *done = block(f, "while.end");
        at(2);
        b.CreateStore(f->getArg(0), n);
        suspend(c, false); // 调用不跑：先挂起，第一次 next() 才开始
        at(3);
        b.CreateStore(b.getInt32(0), i);
        b.CreateBr(cond);
        b.SetInsertPoint(cond);
        at(4);
        b.CreateCondBr(b.CreateICmpULT(b.CreateLoad(i32, i), b.CreateLoad(i32, n)), body, done);
        b.SetInsertPoint(body);
        at(5);
        b.CreateStore(b.CreateLoad(i32, i), b.CreateStructGEP(gen_promise, c.promise, 0));
        suspend(c, false); // yield i
        at(4);
        b.CreateStore(b.CreateAdd(b.CreateLoad(i32, i), b.getInt32(1)), i);
        b.CreateBr(cond);
        b.SetInsertPoint(done);
        at(7);
        suspend(c, true);
        if (dbg) dbg->di.finalizeSubprogram(sp);
        return f;
    }

    // fn gen_total(n: u32) u64：coro.bsl 第 9～14 行
    llvm::Function *gen_total(llvm::Function *count_fn) {
        auto *f = llvm::Function::Create(llvm::FunctionType::get(i64, {i32}, false), llvm::Function::InternalLinkage,
                                         "coro.gen_total", m);
        sp = dbg ? dbg->function(f, "coro.gen_total", 9, {t_u64, t_u32}) : nullptr;
        llvm::BasicBlock *entry = block(f, "entry"), *loop = block(f, "loop"), *body = block(f, "body"),
                         *exit = block(f, "exit");
        b.SetInsertPoint(entry);
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        llvm::Value *sum = b.CreateAlloca(i64, nullptr, "sum");
        if (dbg) dbg->local(b, sp, sum, "sum", t_u64, 11);
        at(10);
        llvm::Value *g = b.CreateCall(count_fn, {f->getArg(0)});
        at(11);
        b.CreateStore(b.getInt64(0), sum);
        b.CreateBr(loop);
        b.SetInsertPoint(loop);
        at(12);
        b.CreateIntrinsic(I::coro_resume, {}, {g});
        b.CreateCondBr(b.CreateIntrinsic(I::coro_done, {}, {g}), exit, body);
        b.SetInsertPoint(body);
        at(12);
        llvm::Value *x = b.CreateLoad(i32, b.CreateStructGEP(gen_promise, promise_of(g, gen_promise, 4), 0));
        b.CreateStore(b.CreateAdd(b.CreateLoad(i64, sum), b.CreateZExt(x, i64)), sum);
        b.CreateBr(loop);
        b.SetInsertPoint(exit);
        at(13);
        b.CreateIntrinsic(I::coro_destroy, {}, {g});
        b.CreateRet(b.CreateLoad(i64, sum));
        if (dbg) dbg->di.finalizeSubprogram(sp);
        sp = nullptr;
        return f;
    }

    // 普通函数（导出给 C 的驱动）：body 里自己写到 ret
    llvm::Function *plain(const char *name, llvm::Type *ret, llvm::ArrayRef<llvm::Type *> params,
                          llvm::GlobalValue::LinkageTypes linkage, const std::function<void(llvm::Function *)> &body) {
        auto *f = llvm::Function::Create(llvm::FunctionType::get(ret, params, false), linkage, name, m);
        sp = nullptr;
        b.SetInsertPoint(block(f, "entry"));
        b.SetCurrentDebugLocation(llvm::DebugLoc());
        body(f);
        return f;
    }

    // resume 一次（任务都是对称转移，一次就跑完整条链），取结果，销毁
    llvm::Function *run_task() {
        return plain("co.run_task", i32, {ptr}, llvm::Function::InternalLinkage, [&](llvm::Function *f) {
            llvm::Value *h = f->getArg(0);
            b.CreateIntrinsic(I::coro_resume, {}, {h});
            llvm::Value *done = b.CreateIntrinsic(I::coro_done, {}, {h});
            llvm::Value *v = b.CreateLoad(i32, b.CreateStructGEP(task_promise, promise_of(h, task_promise, 8), 0));
            b.CreateIntrinsic(I::coro_destroy, {}, {h});
            b.CreateRet(b.CreateSelect(done, v, b.getInt32(INT32_MIN)));
        });
    }

    // for (0..n) acc += run_task(make())
    llvm::Function *run_many(const char *name, llvm::Function *run, llvm::Function *make) {
        return plain(name, i32, {i32}, llvm::Function::ExternalLinkage, [&](llvm::Function *f) {
            llvm::BasicBlock *entry = b.GetInsertBlock(), *loop = block(f, "loop"), *exit = block(f, "exit");
            b.CreateBr(loop);
            b.SetInsertPoint(loop);
            llvm::PHINode *k = b.CreatePHI(i32, 2), *acc = b.CreatePHI(i32, 2);
            llvm::Value *acc2 = b.CreateAdd(acc, b.CreateCall(run, {b.CreateCall(make, {})}));
            llvm::Value *k2 = b.CreateAdd(k, b.getInt32(1));
            k->addIncoming(b.getInt32(0), entry);
            k->addIncoming(k2, loop);
            acc->addIncoming(b.getInt32(0), entry);
            acc->addIncoming(acc2, loop);
            b.CreateCondBr(b.CreateICmpSLT(k2, f->getArg(0)), loop, exit);
            b.SetInsertPoint(exit);
            b.CreateRet(acc2);
        });
    }
};

static std::unique_ptr<llvm::Module> build(llvm::LLVMContext &ctx, const llvm::TargetMachine &tm, bool debug) {
    auto m = new_module(ctx, "coro", tm);
    Builder g(*m, debug);
    g.define_wrappers();
    llvm::IRBuilder<> &b = g.b;

    llvm::Function *count = g.count();
    llvm::Function *total = g.gen_total(count);
    g.plain("bs_gen_total", g.i64, {g.i32}, llvm::Function::ExternalLinkage,
            [&](llvm::Function *f) { b.CreateRet(b.CreateCall(total, {f->getArg(0)})); });
    g.plain("bs_gen_total10", g.i64, {}, llvm::Function::ExternalLinkage,
            [&](llvm::Function *) { b.CreateRet(b.CreateCall(total, {b.getInt32(10)})); });

    // async fn leaf(x: i32) co.Task(i32) { return x * 2; }
    llvm::Function *leaf = g.task("co.leaf", {g.i32}, [&](CoroFrame &c) { return b.CreateMul(c.f->getArg(0), b.getInt32(2)); });
    // async fn chain(depth: i32) co.Task(i32) { if (depth == 0) return await leaf(1); return 1 + await chain(depth - 1); }
    llvm::Function *chain = nullptr;
    chain = g.task("co.chain", {g.i32}, [&](CoroFrame &c) {
        llvm::BasicBlock *base = g.block(c.f, "base"), *rec = g.block(c.f, "rec"), *join = g.block(c.f, "join");
        b.CreateCondBr(b.CreateICmpEQ(c.f->getArg(0), b.getInt32(0)), base, rec);
        b.SetInsertPoint(base);
        llvm::Value *v0 = g.await(c, g.start_task(leaf, {b.getInt32(1)}, false));
        llvm::BasicBlock *base_end = b.GetInsertBlock();
        b.CreateBr(join);
        b.SetInsertPoint(rec);
        llvm::Value *v1 = b.CreateAdd(
            g.await(c, g.start_task(c.f, {b.CreateSub(c.f->getArg(0), b.getInt32(1))}, false)), b.getInt32(1));
        llvm::BasicBlock *rec_end = b.GetInsertBlock();
        b.CreateBr(join);
        b.SetInsertPoint(join);
        llvm::PHINode *phi = b.CreatePHI(g.i32, 2);
        phi->addIncoming(v0, base_end);
        phi->addIncoming(v1, rec_end);
        return phi;
    });
    // async fn pair() co.Task(i32) { return await leaf(1) + await leaf(2); }，一份普通的、一份 await 处标 coro_elide_safe
    auto pair = [&](const char *name, bool elide) {
        return g.task(name, {}, [&](CoroFrame &c) {
            llvm::Value *a = g.await(c, g.start_task(leaf, {b.getInt32(1)}, elide));
            llvm::Value *d = g.await(c, g.start_task(leaf, {b.getInt32(2)}, elide));
            return b.CreateAdd(a, d);
        });
    };
    llvm::Function *pair_plain = pair("co.pair", false), *pair_elided = pair("co.pair_elided", true);
    llvm::Function *run = g.run_task();
    g.plain("bs_run_chain", g.i32, {g.i32}, llvm::Function::ExternalLinkage, [&](llvm::Function *f) {
        b.CreateRet(b.CreateCall(run, {b.CreateCall(chain, {f->getArg(0)})}));
    });
    g.run_many("bs_run_pair", run, pair_plain);
    g.run_many("bs_run_pair_elided", run, pair_elided);
    if (g.dbg) g.dbg->di.finalize();
    return m;
}

// 生成 → 校验 → 跑管线（O0 也跑协程的 pass）→ 再校验 → 出目标文件，打出每一步的时间
static bool compile(llvm::OptimizationLevel level, bool debug, llvm::SmallVectorImpl<char> &obj,
                    std::string *ir_of_total10 = nullptr, std::string *alloc_calls = nullptr) {
    bool o2 = level != llvm::OptimizationLevel::O0;
    auto tm = make_tm(o2 ? llvm::CodeGenOptLevel::Default : llvm::CodeGenOptLevel::None);
    llvm::LLVMContext ctx;
    double t0 = now_ms();
    auto m = build(ctx, *tm, debug);
    double t1 = now_ms();
    std::string why;
    if (!verify(*m, &why)) {
        std::fprintf(stderr, "verify (before the coroutine passes) failed:\n%s\n", why.c_str());
        return false;
    }
    optimize(*m, *tm, level);
    double t2 = now_ms();
    if (!verify(*m, &why)) {
        std::fprintf(stderr, "verify (after the pipeline) failed:\n%s\n", why.c_str());
        return false;
    }
    bool ok = emit_object(*m, *tm, obj);
    double t3 = now_ms();
    std::printf("  %s%s: gen %.1f ms, pipeline %.1f ms, codegen %.1f ms, %zu bytes; functions after split:", o2 ? "O2" : "O0",
                debug ? " -g" : "", t1 - t0, t2 - t1, t3 - t2, obj.size());
    for (llvm::Function &f : *m)
        if (!f.isDeclaration() && (f.getName().starts_with("coro.") || f.getName().starts_with("co.")))
            std::printf(" %s", f.getName().str().c_str());
    std::printf("\n");
    if (ir_of_total10)
        if (llvm::Function *f = m->getFunction("bs_gen_total10")) *ir_of_total10 = ir_text(*f);
    if (alloc_calls)
        for (const char *name : {"bs_gen_total", "bs_run_chain", "bs_run_pair", "bs_run_pair_elided"})
            if (llvm::Function *f = m->getFunction(name))
                *alloc_calls += std::string("    ") + name + ": " + std::to_string(count_calls(*f, "bs_co_alloc")) +
                                " calls to bs_co_alloc left, " + std::to_string(count_calls(*f)) + " calls in all\n";
    return ok;
}

static bool build_exe(const char *tag, llvm::OptimizationLevel level, bool debug, std::string &exe,
                      std::string *ir_of_total10 = nullptr, std::string *alloc_calls = nullptr) {
    llvm::SmallVector<char, 0> obj;
    if (!compile(level, debug, obj, ir_of_total10, alloc_calls)) return false;
    std::string bs_obj = path_of(std::string("coro_") + tag + ".o");
    write_bytes(bs_obj, obj);
    write_text(path_of("coro_rt.c"), kCoroRt);
    if (!compile_c(path_of("coro_rt.c"), obj, {"-O2", "-g", "-std=gnu23"})) return false;
    write_bytes(path_of("coro_rt.o"), obj);
    exe = path_of(std::string("coro_") + tag + kExeExt);
    ToolResult link = link_exe({bs_obj, path_of("coro_rt.o")}, exe);
    if (link.rc != 0) std::fprintf(stderr, "link failed:\n%s\n", link.text.c_str());
    return link.rc == 0;
}

static int cmd_run() {
    int problems = 0;
    write_text(path_of("coro.bsl"), kCoroBsl);
    for (auto level : {llvm::OptimizationLevel::O0, llvm::OptimizationLevel::O2}) {
        bool o2 = level != llvm::OptimizationLevel::O0;
        const char *tag = o2 ? "O2" : "O0";
        std::printf("==== %s\n", tag);
        std::string exe, ir, allocs;
        if (!build_exe(tag, level, !o2, exe, o2 ? &ir : nullptr, o2 ? &allocs : nullptr)) return 1;
        ToolResult run = run_tool(exe, {}, std::string("coro_") + tag + ".run");
        std::printf("%s", run.text.c_str());
        if (run.rc != 0) {
            std::printf("  exit code %d\n", run.rc);
            problems++;
        }
        if (o2) {
            std::printf("  after O2:\n%s  bs_gen_total10:\n%s", allocs.c_str(), ir.c_str());
            bool folded = ir.find("ret i64 45") != std::string::npos;
            std::printf("  generator inlined, frame allocation elided, loop folded to a constant: %s\n", folded ? "yes" : "NO");
            if (!folded) problems++;
        }
    }
    std::printf("coro run: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

static int cmd_debug() {
    int problems = 0;
    write_text(path_of("coro.bsl"), kCoroBsl);
    std::string exe;
    if (!build_exe("debug", llvm::OptimizationLevel::O0, true, exe)) return 1;
    std::vector<std::string> cmds = {"b coro.bsl:5", "run", "frame variable i n", "continue", "frame variable i", "bt", "kill"};
    std::vector<std::string> args = {"-b"};
    for (auto &c : cmds) {
        args.push_back("-o");
        args.push_back(c);
    }
    args.push_back(exe);
    ToolResult r = run_tool(tool_path("lldb"), args, "coro.lldb");
    struct Check {
        const char *what, *pattern;
    } checks[] = {
        {"breakpoint inside the generator resolves to coro.bsl:5", R"(Breakpoint 1: (where = \S+`coro\.count\S*|\d+ locations)[\s\S]*?)"},
        {"first stop: at coro.bsl:5 (`yield i`) with the .bsl line shown", R"(stop reason = breakpoint 1\.\d+[\s\S]*?coro\.bsl:5[\s\S]*?-> 5\s+yield i)"},
        {"variables kept across suspends, by .bsl name: i = 0, n = 10", R"(\) i = 0\s+\([^)]*\) n = 10)"},
        {"after continue (one more resume): i = 1", R"(continue[\s\S]*?coro\.bsl:5[\s\S]*?\) i = 1)"},
        {"call stack: generator <- gen_total (coro.bsl:12) <- main",
         R"(frame #0: [^\n]*coro\.count[^\n]*coro\.bsl:5[\s\S]*?frame #1: [^\n]*coro\.gen_total[^\n]*coro\.bsl:12[\s\S]*?main)"},
    };
    for (auto &c : checks) {
        bool ok = std::regex_search(r.text, std::regex(c.pattern));
        std::printf("%s %s\n", ok ? "ok  " : "FAIL", c.what);
        if (!ok) problems++;
    }
    if (problems) std::printf("  full lldb output: %s\n", path_of("coro.lldb.out.txt").c_str());
    std::printf("coro debug: %s (%d problems)\n", problems ? "FAILED" : "all as expected", problems);
    return problems ? 1 : 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        std::fprintf(stderr, "usage: coro run|debug <clang> <out_dir>\n");
        return 2;
    }
    std::string cmd = argv[1];
    g_clang = argv[2];
    g_out_dir = argv[3];
    init_llvm();
    if (cmd == "run") return cmd_run();
    if (cmd == "debug") return cmd_debug();
    std::fprintf(stderr, "unknown command %s\n", cmd.c_str());
    return 2;
}
