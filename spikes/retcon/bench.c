// switch / retcon 两种协程降级的对照：同一份驱动，链上 sw.ll 或 rc*.ll
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
static void *aligned(size_t n) { return aligned_alloc(16, (n + 15) & ~(size_t)15); }
#endif

uint64_t gen_bytes(void);
void gen_make(void *g, uint64_t n);
void big_make(void *g, uint64_t n);
uint64_t gen_drain(void *g);
int gen_step(void *g, uint64_t *acc);
void gen_deinit(void *g);
uint64_t gen_total(uint64_t n);

// 帧的分配器：按 16 字节分档的线程内空闲链（相当于 mem.Gpa 的线程堆，最好的情况）
static uint64_t n_alloc, last_size;
static void *fl[512];
void *frame_alloc(uint64_t size) {
    n_alloc++, last_size = size;
    size_t c = (size + 15) / 16;
    if (fl[c]) {
        void *p = fl[c];
        fl[c] = *(void **)p;
        return p;
    }
    return aligned(c * 16);
}
void frame_free(void *p, uint64_t size) {
    size_t c = (size + 15) / 16;
    *(void **)p = fl[c];
    fl[c] = p;
}
// retcon 的 dealloc 不带大小：前面 16 字节记着档
void *rc_alloc(uint64_t size) {
    char *p = frame_alloc(size + 16);
    *(uint64_t *)p = size + 16;
    return p + 16;
}
void rc_free(void *q) {
    char *p = (char *)q - 16;
    frame_free(p, *(uint64_t *)p);
}

static volatile uint64_t sink;
static _Alignas(16) char one[256];

#define BEST(label, reps, per, body)                                                                                   \
    do {                                                                                                               \
        double best = 1e300;                                                                                           \
        for (int round = 0; round < 7; round++) {                                                                      \
            n_alloc = 0;                                                                                               \
            double t0 = now_ns();                                                                                      \
            for (uint64_t r = 0; r < (reps); r++) { body; }                                                            \
            double t = (now_ns() - t0) / (double)(reps);                                                               \
            if (t < best) best = t;                                                                                    \
        }                                                                                                              \
        printf("  %-34s %8.2f ns%s  allocs/rep %.2f\n", label, best / (per), (per) > 1 ? "/elem" : "     ",          \
               (double)n_alloc / (double)(reps));                                                                \
    } while (0)

int main(int argc, char **argv) {
    printf("%s (Gen = %llu bytes)\n", argc > 1 ? argv[1] : "?", (unsigned long long)gen_bytes());
    BEST("make + drain, n = 0", 2000000, 1, { gen_make(one, 0); sink += gen_drain(one); });
    BEST("make + drain, n = 4", 2000000, 1, { gen_make(one, 4); sink += gen_drain(one); });
    BEST("make + drain, n = 16", 1000000, 1, { gen_make(one, 16); sink += gen_drain(one); });
    BEST("make + drain, n = 1000 (per elem)", 20000, 1000, { gen_make(one, 1000); sink += gen_drain(one); });
    BEST("make + deinit early (n = 100)", 2000000, 1, { gen_make(one, 100); uint64_t a = 0; gen_step(one, &a); gen_step(one, &a); gen_deinit(one); sink += a; });
    BEST("big frame: make + drain, n = 16", 1000000, 1, { big_make(one, 16); sink += gen_drain(one); });
    printf("  (big frame, allocated: %llu bytes)\n", (unsigned long long)last_size);
    BEST("inline consumer total(n = 1000)", 20000, 1000, { sink += gen_total(1000 + (r & 1)); });

    // 很多个同时活着的生成器，一圈圈各推进一步（按帧推进的脚本那样）
    const uint64_t K = 100000, M = 64, sz = gen_bytes();
    char *gens = aligned(K * sz);
    double best = 1e300;
    for (int round = 0; round < 5; round++) {
        for (uint64_t k = 0; k < K; k++) gen_make(gens + k * sz, M);
        uint64_t acc = 0;
        double t0 = now_ns();
        for (uint64_t m = 0; m < M; m++)
            for (uint64_t k = 0; k < K; k++) gen_step(gens + k * sz, &acc);
        double t = (now_ns() - t0) / (double)(K * M);
        for (uint64_t k = 0; k < K; k++) gen_deinit(gens + k * sz);
        sink += acc;
        if (t < best) best = t;
    }
    printf("  %-34s %8.2f ns/step\n", "100k live gens, round-robin step", best);
    return 0;
}
