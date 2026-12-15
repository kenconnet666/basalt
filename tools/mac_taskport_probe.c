// macOS 探路：起一个子进程，试 task_for_pid 拿它的 task 端口（Mach 接口的调试器要它）。
// CI 里分别在 普通用户 / sudo / 临时签名带调试 entitlement 三种情况下跑，看哪种能拿到。
#include <mach/mach.h>
#include <spawn.h>
#include <stdio.h>
#include <signal.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

int main(void) {
    pid_t pid = 0;
    char *argv[] = { "/bin/sleep", "5", NULL };
    int rc = posix_spawn(&pid, "/bin/sleep", NULL, NULL, argv, environ);
    printf("uid=%d posix_spawn rc=%d pid=%d\n", (int)getuid(), rc, (int)pid);
    if (rc != 0) return 1;
    mach_port_t task = MACH_PORT_NULL;
    kern_return_t kr = task_for_pid(mach_task_self(), pid, &task);
    printf("task_for_pid kr=%d (%s) task=%u\n", kr, kr == KERN_SUCCESS ? "ok" : mach_error_string(kr), task);
    if (kr == KERN_SUCCESS) {
        // 能读它的内存吗：读它的第一个映射区域的信息
        vm_address_t addr = 0;
        vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t obj;
        kern_return_t k2 = vm_region_64(task, &addr, &size, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj);
        printf("vm_region kr=%d addr=0x%lx size=0x%lx\n", k2, (unsigned long)addr, (unsigned long)size);
    }
    kill(pid, SIGKILL);
    int st = 0;
    waitpid(pid, &st, 0);
    return kr == KERN_SUCCESS ? 0 : 2;
}
