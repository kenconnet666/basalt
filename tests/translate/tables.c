// 翻 SQLite 时撞上的几种数据：函数指针的表（换了样子存着、带 ... 的）、全局初值里的地址加常数、有初值的联合、补 0 的字符数组、
// 套着的没名字的结构体、位域连着赋值、去掉 volatile、只声明过的结构体
#include <stddef.h>
#include <stdio.h>
#include <string.h>

typedef void (*any_fn)(void);
typedef struct handle handle;

static int add(int a, int b) { return a + b; }
static int twice(int a) { return a * 2; }
static const char *hello(void) { return "hello"; }

static const struct entry {
    const char *name;
    any_fn call;
    const struct entry *also;
} table[] = {
    {"add", (any_fn)add, 0},
    {"twice", (any_fn)twice, &table[0]},
    {"hello", (any_fn)hello, table + 1},
};

struct api {
    int (*print)(const char *, ...);
    handle *(*open)(int, handle *);
    size_t size;
    const unsigned char *middle;
};
static const unsigned char upper[8] = {1, 2, 3, 4, 5, 6, 7, 8};
static const unsigned char *shifted = &upper[6 - 1];
static struct api api = {printf, 0, sizeof(struct entry), upper + 3};

static const union {
    char text[9];
    short aligned;
} pairs = {"0001\x02\t\""};
static const union {
    double r;
    long long i;
} number = {1.5};

static const struct {
    unsigned char n;
    char name[7];
    float limit, scale;
} units[] = {
    {6, "second", 4.6e11f, 1.0f},
    {4, "hour", 1.2e8f, 3600.0f},
    {3, "day", 5.3e6f, 86400.0f},
};

struct overlapped {
    unsigned long long internal;
    union {
        struct {
            unsigned offset, offset_high;
        };
        void *pointer;
    };
};

struct flags {
    unsigned char busy;
    unsigned char orphan : 1, imposter : 2, reopen : 3;
};

static int sum(const unsigned *p, int n) {
    int s = 0;
    for (int i = 0; i < n; i++) s += p[i];
    return s;
}

static int failures = 0;
static int failed(int line) { failures++; return line > 0 ? -7 : 0; }
#define HERE failed(__LINE__)
#define LATEST (failures + 100)
#define LIMIT (1 << 4)

#define PICK(x) __builtin_choose_expr(sizeof(x) == 8, 80, 40)

int main(void) {
    for (int i = 0; i < 3; i++) printf("%s %s\n", table[i].name, table[i].also ? table[i].also->name : "-");
    printf("%d %d %s\n", ((int (*)(int, int))table[0].call)(3, 4), ((int (*)(int))table[1].call)(21),
           ((const char *(*)(void))table[2].call)());
    api.print("%s %d %.2f %d\n", "api", api.middle[0], 2.25f, shifted[0]);
    printf("%d %d %d %.1f %d\n", pairs.text[3], pairs.text[4], (int)strlen(pairs.text), number.r, number.i != 0);
    for (int i = 0; i < 3; i++) printf("%s %d %g %g\n", units[i].name, units[i].n, units[i].limit, units[i].scale);
    struct overlapped o;
    memset(&o, 0, sizeof o);
    o.offset = 7;
    o.offset_high = 9;
    printf("%u %u %d\n", o.offset, o.offset_high, o.pointer != 0);
    struct flags f = {0};
    int v = 7;
    f.busy = f.imposter = v;
    v = f.reopen = 13;
    printf("%d %d %d\n", f.busy, f.imposter, v);
    volatile unsigned shared[3] = {1, 2, 3};
    volatile unsigned *p = shared;
    p[1] += 40;
    printf("%d %d %d\n", sum((const unsigned *)p, 3), PICK(v), PICK(o.pointer));
    __sync_synchronize();
    int e = HERE;
    printf("%d %d %d\n", e, LATEST, LIMIT);
    return 0;
}
