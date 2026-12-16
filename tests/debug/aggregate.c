// 同一调用方分别链接自研写出的十二个对象和 LLVM 的一个对象。每次跨语言调用都检查实参顺序与返回值。
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct { uint32_t lo, hi; } Small;
typedef struct { uint8_t bytes[7]; } Odd;
typedef struct { int32_t a, b, c; } Triple;
typedef struct { uint64_t lo, hi; } Pair;
typedef struct { uint64_t x, y, z; } Wide;
typedef struct { uint64_t words[40]; } Large;

extern Small abi_small(Small, uint32_t);
extern Odd abi_odd(Odd);
extern Triple abi_triple(Triple, int32_t);
extern Pair abi_pressure(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, Pair, uint64_t);
extern Wide abi_wide(Wide, uint64_t);
extern uint64_t abi_finish(Wide, uint64_t);
extern Large abi_large(Large, uint64_t);
extern Pair abi_identity(Pair);

Small c_small(uint32_t k, Small v) {
    return (Small){v.hi ^ k, v.lo + k};
}

Odd c_odd(Odd v) {
    for (unsigned i = 0; i < 7; ++i) v.bytes[i] += (uint8_t)(i + 1);
    return v;
}

Triple c_triple(Triple v, int32_t k) {
    return (Triple){v.c ^ k, v.a, v.b ^ k};
}

Pair c_pressure(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, Pair v, uint64_t last) {
    // SysV 形参 v 整体转栈，last 仍应从 r9 取得。
    return (Pair){v.lo + 3*a + 5*b + 7*c, v.hi ^ (11*d + 13*e + 17*last)};
}

Wide c_wide(Wide v, uint64_t k) {
    return (Wide){v.z + k, v.x - k, v.y ^ k};
}

uint64_t c_finish(Wide v, Wide original) {
    return v.x + 3*v.y + 5*v.z + 7*original.x + 11*original.y + 13*original.z;
}

Large c_large(Large v, uint64_t k) {
    for (unsigned i = 0; i < 40; ++i) v.words[i] ^= k + i;
    return v;
}

typedef struct { uint8_t bytes[16391]; } Pages;
typedef struct { uint64_t words[32769]; } Deep;

extern Pages abi_pages(Pages, uint64_t);
extern uint64_t abi_deep(uint64_t);

Pages c_pages(Pages input, uint64_t k) {
    for (unsigned i = 0; i < sizeof input.bytes; ++i)
        input.bytes[i] ^= (uint8_t)(k + i);
    return input;
}

Deep c_make(uint64_t k) {
    Deep value;
    for (unsigned i = 0; i < 32769; ++i) value.words[i] = k ^ i;
    return value;
}

uint64_t c_check(Deep value) {
    const uint64_t k = value.words[0];
    for (unsigned i = 0; i < 32769; ++i)
        if (value.words[i] != (k ^ i)) return 0;
    return value.words[32768];
}

static uint64_t state = UINT64_C(0x91842580ea175b1d);

static uint64_t sample(void) {
    state ^= state << 13;
    state ^= state >> 7;
    state ^= state << 17;
    return state;
}

extern uint64_t abi_inline(uint64_t);
extern uint64_t abi_cross(uint64_t);

uint64_t c_shift(uint64_t value) {
    return value + 2;
}

uint64_t c_cross(uint64_t value) {
    return 2 * value;
}

uint64_t c_advance(uint64_t value) {
    return value + 1;
}

uint64_t c_capture(uint64_t value) {
    return value + 10;
}

int main(void) {
    for (unsigned trial = 0; trial < 4096; ++trial) {
        uint64_t k = trial == 0 ? 7 : sample();
        Small s = {(uint32_t)sample(), (uint32_t)sample()};
        Small sr = abi_small(s, (uint32_t)k);
        if (sr.lo != (s.hi ^ (uint32_t)k) || sr.hi != s.lo + (uint32_t)k) return 1;
        Odd odd;
        for (unsigned i = 0; i < 7; ++i) odd.bytes[i] = (uint8_t)sample();
        Odd twice = abi_odd(odd);
        for (unsigned i = 0; i < 7; ++i)
            if (twice.bytes[i] != (uint8_t)(odd.bytes[i] + 2*(i+1))) return 2;
        Triple t = {12, -30, (int32_t)sample()};
        Triple tr = abi_triple(t, (int32_t)k);
        if (tr.a != (t.c ^ (int32_t)k) || tr.b != 12 || tr.c != (-30 ^ (int32_t)k)) return 3;
        Pair p = {sample(), sample()};
        Pair same = abi_identity(p);
        if (memcmp(&p, &same, sizeof p)) return 4;
        Pair pr = abi_pressure(1, 2, 3, 4, 5, p, k);
        if (pr.lo != p.lo + 56 || pr.hi != (p.hi ^ (35 + 17*k))) return 5;
        Wide w = {37, 91, 103};
        Wide wr = abi_wide(w, k);
        if (wr.x != w.z + k || wr.y != w.x - k || wr.z != (w.y ^ k)) return 6;
        if (abi_finish(w, k) != c_finish(wr, w)) return 7;
        Large l;
        for (unsigned i = 0; i < 40; ++i) l.words[i] = i + trial * 100u;
        Large lr = abi_large(l, k);
        for (unsigned i = 0; i < 40; ++i)
            if (lr.words[i] != (l.words[i] ^ (k + i))) return 8;
    }
    // 进入 abi_deep 时从前面的较小帧开始，让 Windows 实际增长已提交的栈。
    if (abi_deep(7) != 32775) return 9;
    Pages pages;
    for (unsigned i = 0; i < sizeof pages.bytes; ++i) pages.bytes[i] = (uint8_t)(3*i + 1);
    for (unsigned trial = 0; trial < 16; ++trial) {
        uint64_t k = sample();
        Pages result = abi_pages(pages, k);
        for (unsigned i = 0; i < sizeof pages.bytes; ++i) {
            if (pages.bytes[i] != (uint8_t)(3*i + 1)) return 10;
            if (result.bytes[i] != (pages.bytes[i] ^ (uint8_t)(k+i))) return 11;
        }
    }
    if (abi_inline(2) != 26) return 12;
    if (abi_cross(2) != 32) return 13;
    puts("aggregate ABI ok");
    return 0;
}
