// 读 C 头文件的用例（syntax.md 第 17.2 节）：结构体、不透明的句柄、枚举、packed、函数指针、extern 变量、static inline、变参、宏
#pragma once
#include <stddef.h>

#define GEO_VERSION 3
#define GEO_SCALE 2.5
#define GEO_NAME "geo"
#define GEO_MAX(a, b) ((a) > (b) ? (a) : (b))

typedef struct geo_vec { double x, y; } geo_vec;
typedef enum { GEO_RED, GEO_GREEN = 5, GEO_BLUE } geo_color;
typedef struct geo_world geo_world;
struct geo_tight { char c; int i; } __attribute__((packed));
typedef struct { unsigned kind : 3; unsigned level : 5; int rest; } geo_flags;
typedef union { int i; float f; } geo_num;
int geo_flags_sum(const geo_flags *f);
typedef int (*geo_cb)(int);
typedef geo_vec (*geo_vmap)(geo_vec);
typedef struct geo_box { double a, b, c, d; } geo_box; // 32 字节：SysV 按值压栈（byval）、Win64 传地址
typedef double (*geo_boxfn)(geo_box, void *);
typedef void *(*geo_grow)(void *, size_t); // 参数里的 size_t 也是 usize

extern int geo_counter;

geo_vec geo_add(geo_vec a, geo_vec b);
size_t geo_len(const char *s);
int GEO_len(const char *s); // 去掉前缀以后和 geo_len 撞名：用全名
int geo_apply(geo_cb f, int x);
geo_world *geo_world_new(void);
int geo_world_count(const geo_world *w);
void geo_world_free(geo_world *w);
int geo_sum(int n, ...);
typedef struct { int (*sum)(int n, ...); } geo_api; // 指着变参函数的字段
geo_api geo_calls_of(void);
int geo_tight_size(struct geo_tight t);
geo_vec geo_map(geo_vmap f, geo_vec v);
geo_vmap geo_negator(void);
double geo_box_call(geo_boxfn f, void *data);

int geo_extra(void);
// 代替宏的写法：值变不了的 static，翻成常量；会变的不翻
static const unsigned long long GEO_BIG = 0x100000000ull;
static const double GEO_HALF = 0.5;
static const char *const GEO_TITLE = "geometry";
static const char GEO_CODE[] = "g1";
static int geo_calls;

static inline int geo_twice(int x) { return x * 2; }
