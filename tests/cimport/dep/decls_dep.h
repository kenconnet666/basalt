// decls.h 包含的、别的文件夹里的头文件：这里的声明不翻，用到的结构体跟着翻
#pragma once

typedef struct dep_handle { int fd; unsigned flags; } dep_handle;
int dep_open(const char *path);
#define DEP_LIMIT 64
