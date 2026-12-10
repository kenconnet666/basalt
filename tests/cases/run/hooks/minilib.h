// 假装是一个直接调的 C++ 库：它不知道 basalt，只留了自己的钩子（分配的函数指针、作业系统的虚接口、锁的模板参数），
// 同 Jolt 的 JPH::Allocate / JobSystem、VMA 的锁宏那一路
#pragma once
#include <cstddef>

namespace minilib {

using AllocFn = void *(*)(size_t);
using FreeFn = void (*)(void *);
void set_allocator(AllocFn a, FreeFn f);

struct JobSystem {
    virtual void parallel(int n, void (*fn)(void *ctx, int begin, int end), void *ctx) = 0;
    virtual ~JobSystem() = default;
};
void set_job_system(JobSystem *jobs);

// 库干的活：表从分配钩子要、并行地填（作业系统）、带锁地累加（锁是模板参数）；返回 0..n-1 的平方和
template <class Lock>
long long sum_of_squares(int n);

} // namespace minilib
