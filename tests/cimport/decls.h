// 自己读 C 头文件的对照用例（selfhost/cinterop/cdecl.bsl 的测试）：常用声明子集里的写法，翻出来要和 libclang 的逐字一样
#ifndef DECLS_H
#define DECLS_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include "dep/decls_dep.h"
#include "decls_more.h"

#ifdef __cplusplus
extern "C" {
#endif

#define DC_VERSION 7
#define DC_MASK 0xffu
#define DC_BIG 0x80000000
#define DC_NEG (-12)
#define DC_SHIFT (1 << 10)
#define DC_RATIO 0.25
#define DC_THIRD (1.0f / 3)
#define DC_NAME "dc" "-" "decls"
#define DC_CHAR 'x'
#define DC_TWICE (DC_VERSION * 2)
#define DC_CAST ((uint32_t)-1)
#define DC_LONG 5000000000
#define DC_ULL 3ull
#define DC_FLAG true
#define DC_EMPTY
#define DC_MAX(a, b) ((a) > (b) ? (a) : (b))
#if defined(_WIN32) && DC_VERSION > 3
#define DC_PLATFORM 1
#elif defined(__linux__)
#define DC_PLATFORM 2
#else
#define DC_PLATFORM 3
#endif

typedef uint8_t dc_byte;
typedef int32_t dc_id;
typedef size_t dc_size;

struct dc_node; // 前置声明
typedef struct dc_node dc_node;

typedef struct dc_point { int32_t x, y; } dc_point;

struct dc_node {
    dc_node *next;
    dc_point at;
    double weights[4];
    char name[2][8];
    const char *label;
    unsigned char *raw;
    void *user;
    volatile int *flag;
    dep_handle handle;
};

typedef enum { DC_RED, DC_GREEN = 5, DC_BLUE } dc_color;
enum dc_sign { DC_MINUS = -1, DC_ZERO, DC_PLUS };
enum { DC_ANON_A = 1, DC_ANON_B = DC_ANON_A << 3 };

typedef int (*dc_cb)(int, void *);
typedef dc_point (*dc_map)(dc_point p);
typedef int dc_fn(int);
typedef void (*dc_var_cb)(int, ...);

extern int dc_counter;
extern const char *dc_greeting;

dc_node *dc_new(dc_id id, const char *label);
void dc_free(dc_node *n);
int dc_each(dc_node *n, dc_cb cb, void *ctx);
dc_point dc_move(dc_point p, int32_t dx, int32_t dy);
int dc_printf(const char *fmt, ...);
int dc_count(void);
long long dc_total(unsigned long long a, short b, signed char c);
bool dc_ok(dc_color c, enum dc_sign s);
size_t dc_len(const unsigned char *data, size_t n);
int dc_type(int type, int fn);
int dc_sum(int[], int);
dc_map dc_mapper(void);
void dc_on(dc_var_cb cb);
static int dc_hidden(void);

#ifdef __cplusplus
}
#endif
#endif
