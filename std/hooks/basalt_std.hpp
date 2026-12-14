// basalt_std.hpp：给 C++ 的适配器（std.md 第 9.2 节）。只有头文件，只调 basalt_std.h 的 C 函数；C++ 库的接线文件用它填上
// 库自己留的分配、锁、作业的钩子。包的 package.jsonc 写 "c": { "hooks": true } 时编译器把它和 basalt_std.h 放进 basalt-out/include。
//
//     #include "basalt_std.hpp"
//     std::vector<int, bs::allocator<int>> xs;            // 走 basalt 的通用分配器（也可以传进来一个 bs_Allocator）
//     std::pmr::vector<int> ys{&resource};                 // bs::memory_resource
//     bs::mutex m; { std::lock_guard g(m); … }             // std 的锁守卫、condition_variable_any 照用
//     bs::parallel_for(n, 1024, [&](size_t b, size_t e) { … });   // 投到进程的任务池
//
// 钩子里不许抛异常穿过 basalt：这里的函数除了分配失败都是 noexcept；分配失败照 C++ 的规矩抛 std::bad_alloc（在 C++ 的帧里），
// 编译时关了异常的话 abort。
#pragma once

#include "basalt_std.h"

#include <cstdarg>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <memory_resource>
#include <new>
#include <utility>
#include <vector>

namespace bs {

[[noreturn]] inline void out_of_memory() {
#if defined(__cpp_exceptions)
    throw std::bad_alloc();
#else
    std::abort();
#endif
}

// ---------------------------------------------------------------- 分配

// STL 容器的分配器参数、库自己的 Allocator 模板参数：包一个 bs_Allocator（默认是进程的通用分配器）
template <class T>
struct allocator {
    using value_type = T;
    bs_Allocator a;

    allocator() noexcept : a(bs_gpa()) {}
    explicit allocator(bs_Allocator x) noexcept : a(x) {}
    template <class U>
    allocator(const allocator<U> &o) noexcept : a(o.a) {}

    T *allocate(size_t n) {
        if (n > SIZE_MAX / sizeof(T)) out_of_memory();
        void *p = bs_alloc(a, n * sizeof(T), alignof(T));
        if (!p) out_of_memory();
        return static_cast<T *>(p);
    }
    void deallocate(T *p, size_t n) noexcept { bs_free(a, reinterpret_cast<uint8_t *>(p), n * sizeof(T), alignof(T)); }

    template <class U>
    bool operator==(const allocator<U> &o) const noexcept { return a.a == o.a.a && a.b == o.a.b; }
};

// std::pmr 的内存资源：pmr 容器走 basalt 的分配器（可以是调用方传进来的 arena）
class memory_resource final : public std::pmr::memory_resource {
public:
    memory_resource() noexcept : a_(bs_gpa()) {}
    explicit memory_resource(bs_Allocator a) noexcept : a_(a) {}

private:
    void *do_allocate(size_t n, size_t al) override {
        void *p = bs_alloc(a_, n ? n : 1, al);
        if (!p) out_of_memory();
        return p;
    }
    void do_deallocate(void *p, size_t n, size_t al) override { bs_free(a_, static_cast<uint8_t *>(p), n ? n : 1, al); }
    bool do_is_equal(const std::pmr::memory_resource &o) const noexcept override { return this == &o; }

    bs_Allocator a_;
};

// ---------------------------------------------------------------- 锁（全 0 就能用，std 的锁守卫照用）

class mutex {
public:
    mutex() noexcept = default;
    mutex(const mutex &) = delete;
    mutex &operator=(const mutex &) = delete;
    void lock() noexcept { bs_mutex_lock(&m_); }
    bool try_lock() noexcept { return bs_mutex_trylock(&m_); }
    void unlock() noexcept { bs_mutex_unlock(&m_); }
    bs_Mutex *native_handle() noexcept { return &m_; }

private:
    bs_Mutex m_{};
};

class shared_mutex {
public:
    shared_mutex() noexcept = default;
    shared_mutex(const shared_mutex &) = delete;
    shared_mutex &operator=(const shared_mutex &) = delete;
    void lock() noexcept { bs_rwlock_lock(&l_); }
    bool try_lock() noexcept { return bs_rwlock_trylock(&l_); }
    void unlock() noexcept { bs_rwlock_unlock(&l_); }
    void lock_shared() noexcept { bs_rwlock_lock_shared(&l_); }
    bool try_lock_shared() noexcept { return bs_rwlock_trylock_shared(&l_); }
    void unlock_shared() noexcept { bs_rwlock_unlock_shared(&l_); }

private:
    bs_RwLock l_{};
};

// ---------------------------------------------------------------- 任务（进程只有一个任务池）

// [0, n) 切成至少 grain 个一块，f(begin, end) 并行跑；全部做完才返回（等的线程也干活）
template <class F>
void parallel_for(size_t n, size_t grain, F &&f) noexcept {
    using Fn = std::remove_reference_t<F>;
    bs_tasks_parallel_for(bs_tasks_default(), n, grain, [](void *ctx, size_t b, size_t e) { (*static_cast<Fn *>(ctx))(b, e); }, &f);
}

// 一组任务：run 投进池子，wait 等全部做完（析构时也等）
class task_group {
public:
    task_group() = default;
    task_group(const task_group &) = delete;
    task_group &operator=(const task_group &) = delete;
    ~task_group() { wait(); }

    template <class F>
    void run(F f) {
        void *mem = bs_c_malloc(sizeof(Box<F>));
        if (!mem) out_of_memory();
        Box<F> *box = new (mem) Box<F>{std::move(f)};
        handles_.push_back(bs_tasks_spawn(bs_tasks_default(), &Box<F>::call, box));
    }

    void wait() noexcept {
        for (void *h : handles_) bs_tasks_wait(h);
        handles_.clear();
    }

private:
    template <class F>
    struct Box {
        F f;
        static void call(void *p) {
            Box *b = static_cast<Box *>(p);
            b->f();
            b->~Box();
            bs_c_free(b);
        }
    };
    std::vector<void *, allocator<void *>> handles_;
};

// ---------------------------------------------------------------- 日志

enum class level : uint8_t { debug, info, warn, error };

// printf 式的格式化，一行写到标准错误（"级别(模块): 消息"，走 std.core.log）
[[gnu::format(printf, 3, 4)]] inline void log(level lv, const char *module, const char *fmt, ...) noexcept {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    std::vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    bs_log(static_cast<uint8_t>(lv), module, buf);
}

} // namespace bs
