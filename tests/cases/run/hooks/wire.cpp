// 接线文件（std.md 第 9.3 节，用户写的那几十行）：把库自己的钩子填上 basalt 的分配器、任务池、锁
#include "basalt_std.hpp"
#include "hookpkg.h" // 生成的：main.bsl 里 export 的 hookpkg_counting()
#include "minilib.h"
#include "wire.h"

#include <memory_resource>
#include <mutex>
#include <vector>

namespace {

// 库的作业系统投到进程的任务池
struct Jobs final : minilib::JobSystem {
    void parallel(int n, void (*fn)(void *, int, int), void *ctx) override {
        bs::parallel_for((size_t)n, 64, [&](size_t b, size_t e) { fn(ctx, (int)b, (int)e); });
    }
};
Jobs jobs;

} // namespace

extern "C" long long wire_library(int n) {
    minilib::set_allocator(bs_c_malloc, bs_c_free); // 只能全局换成 malloc 那种签名的：bs_c_*
    minilib::set_job_system(&jobs);
    return minilib::sum_of_squares<bs::mutex>(n);
}

// STL 容器、pmr、任务组都走 basalt：分配用 basalt 那边传过来的数分配的分配器
extern "C" long long wire_stl(void) {
    bs_Allocator counted = hookpkg_counting();
    long long s = 0;
    {
        std::vector<int, bs::allocator<int>> v{bs::allocator<int>(counted)};
        for (int i = 0; i < 1000; i++) v.push_back(i);
        s += v[999];
    }
    {
        bs::memory_resource r(counted);
        std::pmr::vector<long long> pv(&r);
        pv.resize(100, 1);
        s += (long long)pv.size();
    }
    bs::mutex m;
    long long total = 0;
    {
        bs::task_group g;
        for (int i = 1; i <= 10; i++)
            g.run([&, i] {
                std::lock_guard<bs::mutex> lk(m);
                total += i;
            });
    }
    s += total;
    bs::log(bs::level::info, "wire", "stl %lld", s);
    return s;
}
