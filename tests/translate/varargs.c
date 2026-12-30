#include <stdio.h>
#include <stddef.h>
#include <stdarg.h>
#include <string.h>
#include <setjmp.h>
#include <stdlib.h>
struct A { int x; struct { short y[4]; } z; char tail[1]; };
#define M(f) offsetof(struct A, f)
static int total(const char *kinds, ...) {
    va_list ap; va_start(ap, kinds); int n = 0;
    for (const char *k = kinds; *k; k++) switch (*k) {
        case 'i': n += va_arg(ap, int); break;
        case 'd': n += (int)va_arg(ap, double); break;
        case 's': n += (int)strlen(va_arg(ap, const char *)); break;
        case 'u': n += (int)(va_arg(ap, unsigned long long) >> 40); break;
        case 'n': n += va_arg(ap, void *) == NULL; break;
    }
    va_end(ap); return n;
}
static char *vformat(char *out, const char *fmt, va_list ap) { va_list b; va_copy(b, ap); vsprintf(out, fmt, b); va_end(b); return out; }
static char *format(char *out, const char *fmt, ...) { va_list ap; va_start(ap, fmt); vformat(out, fmt, ap); va_end(ap); return out; }
static jmp_buf jump; static int depth;
static void dive(int n) { depth = n; if (n == 7) longjmp(jump, 42); dive(n + 1); }
static int classify(int c) {
    int r = 0;
    switch (c) {
        case 1: r = 1; goto shared;
        case 2: r = 2; break;
        case 3: if (r == 0) { r = 30; goto shared; } r = 9;
        default: r += 100; shared: r += 1000; if (r > 1500) goto end; break;
        case 9: r = -1;
    }
    r *= 2;
end:
    return r;
}
int main(void) {
    printf("%d\n", total("idsun", -5, 7.9, "four", 5ULL << 40, NULL));
    char buf[100]; printf("%s\n", format(buf, "%d-%s-%.2f-%c-%x", -3, "mid", 2.5, 'z', 255u));
    printf("%d %d %d\n", (int)M(z.y[2]), (int)M(tail), (int)offsetof(struct A, z));
    volatile int tries = 0; int code = setjmp(jump); if (code == 0) { tries++; dive(0); } printf("%d %d %d\n", code, depth, tries);
    for (int i = 0; i < 10; i++) printf("%d ", classify(i)); printf("\n");
    struct A *a = malloc(sizeof(struct A) + 10); strcpy(a->tail, "past the end"); printf("%s\n", a->tail + 5); free(a);
    unsigned long long at = (unsigned long long)&depth; int *back = (int *)at; *back = 8; printf("%d %d\n", depth, (int)((at & 3) == 0));
    return 0;
}
