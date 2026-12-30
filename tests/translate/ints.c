#include <stdio.h>
#include <stdint.h>
#include <limits.h>
typedef unsigned char u8; typedef uint32_t U32;
static uint32_t rotl(uint32_t x, int r) { return (x << r) | (x >> (32 - r)); }
static int sign_of(int x) { return (x > 0) - (x < 0); }
static u8 clamp(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }
static uint64_t mix(uint64_t h) { h ^= h >> 33; h *= 0xff51afd7ed558ccdULL; h ^= h >> 33; return h; }
static int weird(int a, int b) { int r = 0; r += a++ * 2; r -= --b; r ^= a & b; r |= !a; r <<= 2; r >>= 1; r %= 1000; return r; }
static int digits(char *out, unsigned v) { int n = 0; do { out[n++] = '0' + v % 10; v /= 10; } while (v); out[n] = 0; return n; }
int main(void) {
    u8 c = 250; c += 10; printf("%d\n", c);
    signed char s = -3; unsigned char us = s; printf("%d %d %d\n", s, us, (char)200);
    short h = 30000; h += 10000; printf("%d\n", h);
    printf("%u %u\n", rotl(0x80000001u, 4), (unsigned)-1);
    printf("%d %d %d\n", sign_of(-5), sign_of(0), sign_of(9));
    printf("%d %d %d\n", clamp(-4), clamp(300), clamp(77));
    printf("%llx\n", (unsigned long long)mix(12345));
    printf("%d %d\n", weird(3, 9), weird(-7, 2));
    char buf[16]; int n = digits(buf, 90210); printf("%s %d\n", buf, n);
    unsigned a = 5; int b = -6; printf("%d %d\n", a + b > 0, (int)(a + b));
    long long big = 1LL << 40; int narrow = (int)(big + 7); printf("%d %lld\n", narrow, big);
    printf("%d %d %d\n", -7 / 2, -7 % 2, -7 >> 1);
    int x = 3; int y = (x = 5, x + 1) + (x == 5 ? 10 : 20); printf("%d %d\n", x, y);
    int i = 0; int arr[5] = { 1, 2, 3 }; arr[i++] = 9; arr[i++] += 4; arr[++i] = arr[0] + arr[1]; printf("%d %d %d %d %d %d\n", i, arr[0], arr[1], arr[2], arr[3], arr[4]);
    double d = 7 / 2 + 1.5; float f = d; f *= 3; int di = f; printf("%.3f %.3f %d %d\n", d, f, di, (int)-2.7);
    U32 m = 0xdeadbeef; printf("%x %x %d\n", m & 0xff, m >> 16, (m & 1) && !(m & 2));
    printf("%d %d\n", INT_MAX, INT_MIN); 
    int z = 0; z = z || (i = 100); printf("%d %d\n", z, i);
    if ((n = digits(buf, 7)) == 1 && buf[0] == '7') printf("one %c\n", buf[0]);
    _Bool t = 5; t = t + t; printf("%d %d\n", t, !t);
    printf("%zu %zu\n", sizeof(int), sizeof arr / sizeof arr[0]);
    uint16_t w = 0xffff; w++; printf("%d\n", w); w--; printf("%d %d\n", w, ~w);
    int8_t neg = -128; neg--; printf("%d\n", neg);
    return x - 5;
}
