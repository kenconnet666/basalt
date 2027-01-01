// 函数式的宏、匿名成员：C 库的头文件里常见的写法
#pragma once
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

typedef struct sh_list { size_t len, cap; int *items; } sh_list;
typedef int (*sh_fold)(int, int);
struct sh_tag { int id; };                         // 没有 typedef 的
enum sh_mode { SH_FAST = 1, SH_SLOW = 2 };

int sh_get(const sh_list *l, size_t i, int fallback);
int sh_reduce(sh_list *l, sh_fold f, int start);
void sh_push(sh_list *l, int x);
int sh_tag_id(const struct sh_tag *t);
const char *sh_mode_name(enum sh_mode m);
int sh_type(const sh_list *l);                     // 去掉前缀撞上关键字：这边是 type_
int sh_count_of(const char *s, size_t len, char c); // 长度另外给的：不要求结尾有 0
typedef int (*sh_visit)(sh_list *l, int x);
void sh_each(sh_list *l, sh_visit f);

#define sh_first(l) sh_get((l), 0, -1)             // 没参加算术的：照被调的函数
#define sh_from_end(l, n) sh_get((l), sh_len(l) - 1 - (n), -1)
#define sh_len(l) ((l)->len)                       // 看字段名认出 sh_list
#define sh_empty(l) (sh_len(l) == 0)
#define sh_sum(l) sh_reduce((l), sh_add, 0)
#define sh_fold_from(l, f, start) \
    sh_reduce((l),                \
              (f), (start))
#define sh_clear(l) do { (l)->len = 0; } while (0) /* 语句 */
#define sh_version(major, minor) (((uint32_t)(major) << 16) | (uint32_t)(minor))
#define sh_double_it(n) ((n) * 2)
#define sh_id_of(t) sh_tag_id(t)
#define sh_name_of(m) sh_mode_name(m)
#define sh_room(l) (*(size_t *)((char *)(l) + sizeof(size_t))) // 明写的转换：给什么指针都行
#define sh_count sh_reduce                         // 别名
#define sh_greet() "hello"
#define sh_name(x) #x                              // 翻不了：变成字符串
#define sh_glue(a, b) a##b                         // 拼名字
#define sh_size_of(t) sizeof(t)                    // 参数是类型
#define sh_sum_of(...) sh_reduce(__VA_ARGS__)      // 变参

static inline int sh_add(int a, int b) { return a + b; }

typedef struct sh_shape {
    int kind;
    union { int side; float radius; struct { short w, h; }; };  // 匿名的：C 里 s->side
    union { int i[2]; double d; } data;                          // 有字段名、没有类型名
} sh_shape;
typedef union sh_event { int type; struct { int type; int code; } key; struct { int type; float x, y; } move; } sh_event;

static inline int sh_length(const char *s) { int n = 0; while (s[n]) n++; return n; }

// 匿名的结构体打头（Windows 的 MONITORINFOEXW 这样写）：里面的字段就是外面的
typedef struct sh_named { struct { int size; struct { short left, top; }; }; wchar_t name[4]; } sh_named;
#define SH_ROOT ((sh_list *)(intptr_t)0x1000) // 转成指针的常量：和 sh_list * 是同一种类型
int sh_wide(const wchar_t *s, va_list *args); // 宽字符的一串；va_list 的指针不认识也不挡着整个函数
float sh_area(const sh_shape *s);
int sh_handle(const sh_event *e);
