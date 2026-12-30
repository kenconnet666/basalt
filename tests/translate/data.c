#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stddef.h>
typedef struct Vec { float x, y; } Vec;
struct Item { char name[8]; int count; struct Item *next; Vec at; unsigned kind : 3; unsigned big : 1; int small : 4; };
typedef union { float f; unsigned u; unsigned char b[4]; } Bits;
typedef struct { int tag; union { int i; double d; const char *s; } as; } Value;
enum Shape { CIRCLE, SQUARE = 4, TRIANGLE };
typedef int (*Op)(int, int);
static int add(int a, int b) { return a + b; }
static int mul(int a, int b) { return a * b; }
static const struct { const char *name; Op op; } ops[] = { { "add", add }, { "mul", mul } };
static const char *const words[] = { "zero", "one", "two" };
static int grid[2][3] = { { 1, 2, 3 }, { 4, 5 } };
static struct Item pool[4]; static int used;
int shared = 7;
static _Thread_local int mine = 3;
static int lonely; // 没写初值，只在函数里提到
static int sum2(const int (*rows)[3], int n) { int t = 0; for (int i = 0; i < n; i++) for (int j = 0; j < 3; j++) t += rows[i][j]; return t; }
static struct Item *make(const char *name, int count, struct Item *next) {
    struct Item *it = &pool[used++];
    strncpy(it->name, name, sizeof(it->name) - 1);
    it->count = count; it->next = next; it->at.x = count * 0.5f; it->at = (Vec){ it->at.x, 2.0f }; it->kind = count; it->big = 1; it->small = -count;
    return it;
}
static int total(const struct Item *it) { int n = 0; for (const struct Item *p = it; p; p = p->next) n += p->count; return n; }
static Vec plus(Vec a, Vec b) { Vec r = { a.x + b.x, a.y + b.y }; return r; }
static void show(Value v) { switch (v.tag) { case 0: printf("i %d\n", v.as.i); break; case 1: printf("d %.2f\n", v.as.d); break; default: printf("s %s\n", v.as.s); } }
static int cmp(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }
static void swap(int *a, int *b) { int t = *a; *a = *b; *b = t; }
static size_t reverse(char *s) { size_t n = strlen(s); for (size_t i = 0; i < n / 2; i++) { char t = s[i]; s[i] = s[n - 1 - i]; s[n - 1 - i] = t; } return n; }
int main(void) {
    struct Item *list = make("nut", 3, NULL); list = make("bolt", 5, list); list = make("washers", 2, list);
    printf("%d %s %s %.1f %d %d %d\n", total(list), list->name, list->next->next->name, list->next->at.x, list->kind, list->big, list->next->small);
    Bits b; b.f = 1.0f; printf("%x %d\n", b.u, b.b[3]); b.b[0] = 1; printf("%u\n", b.u);
    Value v = { 1, { .d = 2.25 } }; show(v); v.tag = 2; v.as.s = "text"; show(v); v = (Value){ 0, { 42 } }; show(v);
    for (int i = 0; i < 2; i++) printf("%s=%d ", ops[i].name, ops[i].op(6, 7)); printf("\n");
    Op f = add; f = f ? mul : f; printf("%d %d\n", f(3, 4), (*f)(5, 6));
    printf("%s %s %d %d\n", words[1], words[2] + 1, grid[1][0], grid[1][2]);
    int xs[] = { 5, 1, 4, 2, 3 }; qsort(xs, 5, sizeof xs[0], cmp); for (int *p = xs; p < xs + 5; ++p) printf("%d", *p); printf("\n");
    swap(&xs[0], xs + 4); printf("%d %d\n", xs[0], xs[4]);
    char word[] = "basalt"; printf("%d %s\n", (int)reverse(word), word);
    Vec s = plus((Vec){ 1, 2 }, plus((Vec){ .y = 3 }, (Vec){ 4 })); printf("%.1f %.1f\n", s.x, s.y);
    printf("%d %d %d\n", SQUARE, TRIANGLE, (int)offsetof(struct Item, count)); shared += TRIANGLE; printf("%d\n", shared);
    int m[2][3]; memcpy(m, grid, sizeof m); int *flat = &m[0][0]; flat[4] = 50; printf("%d %d\n", m[1][1], (int)(sizeof m / sizeof m[0]));
    const char *e = strchr("key=value", '='); printf("%s %d\n", e ? e + 1 : "none", e != 0);
    lonely += 5; mine += lonely; printf("%d %d %d\n", mine, sum2(grid, 2), __atomic_fetch_add(&lonely, 2, __ATOMIC_SEQ_CST) + __atomic_load_n(&lonely, __ATOMIC_RELAXED));
    void *any = xs; ((int *)any)[1] = 77; printf("%d\n", xs[1]);
    char *line = "a\tb\"c\\ {x} \x41\101"; printf("%s %d\n", line, (int)strlen(line));
    return 0;
}
