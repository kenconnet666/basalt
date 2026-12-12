// retcon 的 await 链：调度器每次恢复要从最外层一层层调到叶子
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
#include <malloc.h>
#include <windows.h>
static double now_ns(void) {
    LARGE_INTEGER f, c;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart * 1e9 / (double)f.QuadPart;
}
static void *aligned(size_t n) { return _aligned_malloc(n, 16); }
#else
#include <time.h>
static double now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e9 + ts.tv_nsec;
}
static void *aligned(size_t n) { return aligned_alloc(16, n); }
#endif
uint64_t chain_run(uint64_t d, uint64_t steps);
static uint64_t n_alloc;
static void *fl[512];
void *rc_alloc(uint64_t size) {
    n_alloc++;
    size_t c = (size + 16 + 15) / 16;
    char *p = fl[c] ? fl[c] : aligned(c * 16);
    if (fl[c] == p) fl[c] = *(void **)p;
    *(uint64_t *)p = c;
    return p + 16;
}
void rc_free(void *q) {
    char *p = (char *)q - 16;
    size_t c = *(uint64_t *)p;
    *(void **)p = fl[c];
    fl[c] = p;
}
int main(void) {
    const uint64_t steps = 2000000;
    uint64_t ds[] = { 0, 1, 4, 16, 64 };
    for (int i = 0; i < 5; i++) {
        double best = 1e300;
        uint64_t r = 0;
        for (int round = 0; round < 5; round++) {
            n_alloc = 0;
            double t0 = now_ns();
            r = chain_run(ds[i], steps);
            double t = (now_ns() - t0) / (double)steps;
            if (t < best) best = t;
        }
        printf("retcon  depth %llu: %.2f ns/resume (result %llu, frames allocated %llu)\n", (unsigned long long)ds[i], best,
               (unsigned long long)r, (unsigned long long)n_alloc);
    }
    return 0;
}
