// 假装的库的实现：只用自己的钩子（没设的话用 malloc / 按顺序跑）
#include "minilib.h"

#include <cstdlib>
#include <mutex>

namespace minilib {

static AllocFn g_alloc = std::malloc;
static FreeFn g_free = std::free;
static JobSystem *g_jobs = nullptr;

void set_allocator(AllocFn a, FreeFn f) {
    g_alloc = a;
    g_free = f;
}

void set_job_system(JobSystem *jobs) { g_jobs = jobs; }

static void run(int n, void (*fn)(void *, int, int), void *ctx) {
    if (g_jobs) g_jobs->parallel(n, fn, ctx);
    else fn(ctx, 0, n);
}

template <class Lock>
long long sum_of_squares(int n) {
    long long *xs = static_cast<long long *>(g_alloc(sizeof(long long) * n));
    run(n, [](void *ctx, int b, int e) {
        long long *v = static_cast<long long *>(ctx);
        for (int i = b; i < e; i++) v[i] = (long long)i * i;
    }, xs);
    struct Acc {
        long long *xs;
        long long total;
        Lock lock;
    } acc{xs, 0, {}};
    run(n, [](void *ctx, int b, int e) {
        Acc *a = static_cast<Acc *>(ctx);
        long long part = 0;
        for (int i = b; i < e; i++) part += a->xs[i];
        std::lock_guard<Lock> g(a->lock);
        a->total += part;
    }, &acc);
    g_free(xs);
    return acc.total;
}

} // namespace minilib

// 接线文件里用的锁类型在这里实例化（同库把模板的实现放在 .cpp、给几种常用的实例）
#include "basalt_std.hpp"
template long long minilib::sum_of_squares<bs::mutex>(int n);
