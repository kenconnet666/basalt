#include <stdio.h>
#include <string.h>
#include <stdlib.h>
static int state(const char *s) {
    int score = 0;
    for (; *s; s++) {
        switch (*s) {
            case 'a': score += 1;
            case 'b': score += 10; break;
            case 'c': { if (score > 20) continue; score *= 2; break; }
            case '0': case '1': case '2': score -= *s - '0'; 
            default: score++;
        }
        if (score > 1000) break;
    }
    return score;
}
static int parse(const char *p, int *out) {
    int n = 0, sum = 0;
again:
    while (*p == ' ') p++;
    if (!*p) goto done;
    if (*p < '0' || *p > '9') { n = -1; goto fail; }
    int v = 0;
    while (*p >= '0' && *p <= '9') v = v * 10 + (*p++ - '0');
    sum += v; n++;
    if (*p == ',') { p++; goto again; }
    if (*p) goto fail;
done:
    *out = sum;
    return n;
fail:
    *out = 0;
    return -1;
}
static int primes(int max) {
    int count = 0;
    for (int i = 2, j; i < max; i++) {
        for (j = 2; j * j <= i; j++) if (i % j == 0) goto next;
        count++;
next:;
    }
    return count;
}
static int loops(int n) {
    int t = 0, i = 0;
    do { if (i == 3) continue; t += i; } while (++i < n);
    for (int a = 0, b = n; a < b; a++, b--) { if (a == 2) continue; t += a * b; }
    while (n-- > 0) { if (n == 4) continue; if (n == 1) break; t ^= n; }
    int k = 0; for (;;) { if (++k > 7) break; if (k & 1) continue; t += k; }
    return t;
}
static int into(int kind, int n) { // 跳进循环、if 的里头
    int t = 0, i = 0;
    if (kind == 1) goto second; if (kind == 2) goto inside; if (kind == 3) goto tail;
    for (; i < n; i++) { t += 1; if (t > 50) break; if (i == 3) continue; second: t += 100; if (kind == 9) { inside: t += 7; } else t += 2; }
    do { t *= 2; if (t % 5 == 0) continue; tail: t += 1; } while (t < 300);
    return t;
}
static int counter(void) { static int n = 10; return n++; }
static int choose(int x) { if (x < 0) return -1; else if (x == 0) return 0; else { x--; return x ? choose(x) : 1; } }
int main(int argc, char **argv) {
    printf("%d %d %d\n", state("abc"), state("aabbcc012z"), state("ccc"));
    int s; printf("%d", parse(" 12, 30,8", &s)); printf(" %d\n", s);
    printf("%d", parse("1,x", &s)); printf(" %d\n", s);
    printf("%d %d\n", primes(100), loops(10));
    counter(); counter(); printf("%d %d\n", counter(), argc > 0 && argv[0] != NULL);
    printf("%d %d %d\n", choose(-4), choose(0), choose(6));
    for (int i = 0; i < 3; i++) for (int i = 5; i < 7; i++) printf("%d", i);
    printf("\n");
    { int i = 1; { int i = 2; printf("%d", i); } printf("%d\n", i); }
    char *copy = malloc(16); strcpy(copy, "hey"); char *q = copy; while (*q) q++; *q++ = '!'; *q = '\0'; printf("%s %d\n", copy, (int)(q - copy)); free(copy);
    for (int k = 0; k < 4; k++) printf("%d %d ", into(k, 2), into(k, 6)); printf("\n");
    int r = 0; int e = argc > 100 ? (r = 1, 5) : (r = 2, 6); printf("%d %d\n", r, e);
    return 0;
}
