// 自己读不了、要退回 libclang 的：packed 的结构体（布局要 clang 算）、static inline（要 C 包装）
#pragma once

struct fb_tight { char c; int i; } __attribute__((packed));
static inline int fb_twice(int x) { return x * 2; }
