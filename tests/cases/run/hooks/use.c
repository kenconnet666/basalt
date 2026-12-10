// 纯 C 直接用 basalt_std.h：malloc 那种签名的分配、全 0 就能用的锁和条件变量、basalt 的线程
#include "basalt_std.h"
#include "wire.h"

#include <stdint.h>
#include <string.h>

static bs_Mutex mu;
static bs_Condition cv;
static int counter, finished;

static void worker(void *ctx) {
    int step = *(int *)ctx;
    for (int i = 0; i < 1000; i++) {
        bs_mutex_lock(&mu);
        counter += step;
        bs_mutex_unlock(&mu);
    }
    bs_mutex_lock(&mu);
    finished++;
    bs_cond_signal(&cv);
    bs_mutex_unlock(&mu);
}

int c_side(void) {
    int ok = 1;
    char *p = bs_c_malloc(16);
    strcpy(p, "hello");
    p = bs_c_realloc(p, 20000); // 换一块（超过一档）：内容跟过去
    ok &= strcmp(p, "hello") == 0;
    bs_c_free(p);
    int *z = bs_c_calloc(100, sizeof(int));
    for (int i = 0; i < 100; i++) ok &= z[i] == 0;
    bs_c_free(z);
    void *al = bs_c_aligned_alloc(64, 100);
    ok &= ((uintptr_t)al & 63) == 0;
    bs_c_aligned_free(al);
    ok &= bs_c_aligned_alloc(3, 8) == NULL; // 不是 2 的幂

    int one = 1;
    void *ts[4];
    for (int i = 0; i < 4; i++) ts[i] = bs_thread_spawn("c-worker", worker, &one);
    bs_mutex_lock(&mu);
    while (finished < 4) bs_cond_wait(&cv, &mu);
    bs_mutex_unlock(&mu);
    for (int i = 0; i < 4; i++) bs_thread_join(ts[i]);
    bs_log(1, NULL, "c side done");
    return ok ? counter : -1;
}
