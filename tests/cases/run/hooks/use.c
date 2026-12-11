// 纯 C 直接用 basalt_std.h：malloc 那种签名的分配、全 0 就能用的锁和条件变量、basalt 的线程；
// 断言 / 错误追踪 / Tracy 区段的宏、C 自己开的线程登记进来、经 basalt 的 Io 读写文件
#include "basalt_std.h"
#include "wire.h"

#include <stdint.h>
#include <string.h>
#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <pthread.h>
#endif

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

// C 自己开的线程：先登记（备用栈、名字），再用 basalt 的锁，走之前放掉
static int native_ran;
#ifdef _WIN32
static DWORD WINAPI native_thread(void *ctx) {
#else
static void *native_thread(void *ctx) {
#endif
    (void)ctx;
    bs_thread_attach("c-native");
    bs_mutex_lock(&mu);
    native_ran = 1;
    bs_mutex_unlock(&mu);
    bs_thread_leave();
    return 0;
}

int c_more(void) {
    BS_ZONE("c_more"); // 不开 --profile 时什么都不做
    BS_C_ASSERT(1 + 1 == 2);
    BS_ERR_TRACE(); // 只是记一笔（没出错不打）
#ifdef _WIN32
    HANDLE t = CreateThread(NULL, 0, native_thread, NULL, 0, NULL);
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
#else
    pthread_t t;
    pthread_create(&t, NULL, native_thread, NULL);
    pthread_join(t, NULL);
#endif
    int ok = native_ran;
    bs_Io io = bs_io_current(); // 不在事件版的循环里：阻塞版
    int64_t f = bs_io_open(io, "hooks_io.tmp", 2 | 4 | 8); // 写、没有就建、清空
    ok &= f >= 0 && bs_io_write(io, f, (const uint8_t *)"hi c", 4) == 4;
    bs_io_close(io, f);
    char buf[8] = {0};
    f = bs_io_open(io, "hooks_io.tmp", 1);
    ok &= f >= 0 && bs_io_read(io, f, (uint8_t *)buf, sizeof buf) == 4 && memcmp(buf, "hi c", 4) == 0;
    bs_io_close(io, f);
    ok &= bs_io_sleep(io, 1000000) == 0;
    ok &= bs_io_open(io, "no_such_file.tmp", 1) == -BS_ERR_not_found; // 出错给负的错误编号
    return ok;
}
