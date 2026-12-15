// 只在测试里按目标平台的头文件读 stat，不依赖标准库里的布局或偏移常量。
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64
#define _TIME_BITS 64
#include <fcntl.h>
#include <stdint.h>
#include <sys/stat.h>

int reference_stat(const char *path, uint64_t *size, int64_t *modified_ns, uint32_t *mode) {
    struct stat st;
    if (stat(path, &st) != 0) return -1;
#ifdef __APPLE__
    const struct timespec t = st.st_mtimespec;
#else
    const struct timespec t = st.st_mtim;
#endif
    *size = st.st_size;
    *modified_ns = (int64_t)t.tv_sec * INT64_C(1000000000) + t.tv_nsec;
    *mode = st.st_mode;
    return 0;
}

int set_mtime(const char *path, int64_t sec) {
    const struct timespec times[2] = {{.tv_nsec = UTIME_OMIT}, {.tv_sec = sec, .tv_nsec = 123456789}};
    return utimensat(AT_FDCWD, path, times, 0);
}
