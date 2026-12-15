// 由目标系统自己的声明读取备用栈，验证线程注册既幂等，也不接管调用者的栈。
#ifdef _WIN32
#include <windows.h>

int check_stack(void) {
    ULONG size = 0;
    return SetThreadStackGuarantee(&size) && size >= 65536 ? 0 : 1;
}
#else
#define _GNU_SOURCE
#define _DARWIN_C_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>

extern void bs_thread_init(void);
extern void bs_thread_exit(void);

int check_stack(void) {
    stack_t s;
    return sigaltstack(NULL, &s) == 0 && !(s.ss_flags & SS_DISABLE) && s.ss_size >= 262144 ? 0 : 1;
}

static int check_owner(void *memory) {
    stack_t foreign = {.ss_sp = memory, .ss_size = 262144};
    // macOS 即使在撤销时也可能校验 ss_size，保留有效长度。
    stack_t off = {.ss_flags = SS_DISABLE, .ss_size = foreign.ss_size};
    stack_t current;
    if (sigaltstack(&foreign, NULL) != 0) return 2;
    bs_thread_init();
    bs_thread_init();
    bs_thread_exit();
    if (sigaltstack(NULL, &current) != 0 || (current.ss_flags & SS_DISABLE) || current.ss_sp != memory) return 3;

    // Android 等宿主可能已装了较小的备用栈。进入时临时扩容，离开时还原地址和大小。
    foreign.ss_size = 128 * 1024;
    if (sigaltstack(&foreign, NULL) != 0) return 12;
    bs_thread_init();
    if (check_stack()) return 13;
    bs_thread_exit();
    if (sigaltstack(NULL, &current) != 0 || current.ss_sp != memory || current.ss_size != foreign.ss_size) return 14;
    foreign.ss_size = 262144;

    if (sigaltstack(&off, NULL) != 0) return 4;
    bs_thread_init();
    bs_thread_init();
    if (check_stack()) return 5;
    bs_thread_exit();
    if (sigaltstack(NULL, &current) != 0 || !(current.ss_flags & SS_DISABLE)) return 6;

    // 已经装了自己的栈，调用者在离开之前又换成另一块。
    bs_thread_init();
    if (sigaltstack(&foreign, NULL) != 0) return 7;
    bs_thread_exit();
    if (sigaltstack(NULL, &current) != 0 || (current.ss_flags & SS_DISABLE) || current.ss_sp != memory) return 8;
    return 0;
}

static void *worker(void *memory) {
    return (void *)(uintptr_t)check_owner(memory);
}

int check_native_thread(void) {
    void *memory = malloc(262144);
    if (!memory) return 9;
    pthread_t thread;
    if (pthread_create(&thread, NULL, worker, memory) != 0) {
        free(memory);
        return 10;
    }
    void *out;
    if (pthread_join(thread, &out) != 0) return 11;
    free(memory);
    return (int)(uintptr_t)out;
}
#endif
