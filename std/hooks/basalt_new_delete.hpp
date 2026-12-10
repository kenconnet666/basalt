// basalt_new_delete.hpp：把全局的 operator new / delete（含对齐、nothrow、带大小的）换成 basalt 的通用分配器（std.md 第 9.2 节），
// 没留分配器钩子的 C++ 库也走它。整个程序只能有一份：在包里的某一个 .cpp 里 include 一次（同 mimalloc 的 mimalloc-new-delete.h）。
#pragma once

#include "basalt_std.hpp"

#include <new>

void *operator new(std::size_t n) {
    void *p = bs_c_malloc(n ? n : 1);
    if (!p) bs::out_of_memory();
    return p;
}
void *operator new[](std::size_t n) { return ::operator new(n); }
void *operator new(std::size_t n, const std::nothrow_t &) noexcept { return bs_c_malloc(n ? n : 1); }
void *operator new[](std::size_t n, const std::nothrow_t &) noexcept { return bs_c_malloc(n ? n : 1); }

void *operator new(std::size_t n, std::align_val_t al) {
    void *p = bs_c_aligned_alloc(static_cast<std::size_t>(al), n ? n : 1);
    if (!p) bs::out_of_memory();
    return p;
}
void *operator new[](std::size_t n, std::align_val_t al) { return ::operator new(n, al); }
void *operator new(std::size_t n, std::align_val_t al, const std::nothrow_t &) noexcept { return bs_c_aligned_alloc(static_cast<std::size_t>(al), n ? n : 1); }
void *operator new[](std::size_t n, std::align_val_t al, const std::nothrow_t &) noexcept { return bs_c_aligned_alloc(static_cast<std::size_t>(al), n ? n : 1); }

void operator delete(void *p) noexcept { bs_c_free(p); }
void operator delete[](void *p) noexcept { bs_c_free(p); }
void operator delete(void *p, std::size_t) noexcept { bs_c_free(p); }
void operator delete[](void *p, std::size_t) noexcept { bs_c_free(p); }
void operator delete(void *p, std::align_val_t) noexcept { bs_c_free(p); }
void operator delete[](void *p, std::align_val_t) noexcept { bs_c_free(p); }
void operator delete(void *p, std::size_t, std::align_val_t) noexcept { bs_c_free(p); }
void operator delete[](void *p, std::size_t, std::align_val_t) noexcept { bs_c_free(p); }
void operator delete(void *p, const std::nothrow_t &) noexcept { bs_c_free(p); }
void operator delete[](void *p, const std::nothrow_t &) noexcept { bs_c_free(p); }
