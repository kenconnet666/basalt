// 用同一个调用方核对自研对象和 LLVM 对象的外部调用、窄整数扩展、回绕和栈参数。
#include <stdint.h>
#include <stdio.h>

extern int32_t object_branch(int32_t);
extern int32_t object_second(int32_t);
extern int32_t object_scope(int32_t);

extern uint64_t object_mix(int8_t, uint8_t, int16_t, uint16_t, int32_t, uint32_t, int64_t, uint64_t);

static unsigned calls;

int32_t object_external(int32_t value) {
    ++calls;
    return value ^ 85;
}

int main(void) {
    static const int32_t values[] = {7, -9, -3, -4, 0, INT32_MIN, INT32_MAX, INT32_MAX - 3};
    for (unsigned i = 0; i < sizeof values / sizeof values[0]; ++i) {
        int32_t x = values[i];
        int32_t next = (int32_t)((uint32_t)x + 3u);
        int32_t expected = next < 0 ? next : next ^ 85;
        unsigned before = calls;
        if (object_branch(x) != expected || object_second(x) != expected) return 1;
        if (calls - before != (next < 0 ? 0u : 2u)) return 2;
    }
    struct Inputs {
        int8_t small;
        uint8_t digit;
        int16_t delta;
        uint16_t count;
        int32_t offset;
        uint32_t mask;
        int64_t big;
        uint64_t wide;
    };
    static const struct Inputs inputs[] = {
        {-17, 249, -12345, 65000, -1234567, 4000000000u, -9000000000LL, 4294967331ULL},
        {INT8_MIN, UINT8_MAX, INT16_MIN, UINT16_MAX, INT32_MIN, UINT32_MAX, INT64_MIN, UINT64_MAX},
        {INT8_MAX, 0, INT16_MAX, 0, INT32_MAX, 0, INT64_MAX, UINT64_C(1) << 63},
        {0, 0, 0, 0, 0, 0, -1, 1},
    };
    for (unsigned i = 0; i < sizeof inputs / sizeof inputs[0]; ++i) {
        const struct Inputs *p = &inputs[i];
        uint64_t expected = (uint64_t)p->small + p->digit + p->delta + p->count + p->offset + p->mask + p->big + p->wide;
        uint64_t result = object_mix(p->small, p->digit, p->delta, p->count, p->offset, p->mask, p->big, p->wide);
        if (result != (expected ^ 85)) return 3;
    }
    for (unsigned i = 0; i < sizeof values / sizeof values[0]; ++i) {
        if (object_scope(values[i]) != (int32_t)((uint32_t)values[i] + 7u)) return 4;
    }
    puts("objects ok");
    return 0;
}
