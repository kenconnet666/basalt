// 链接两份自研对象，在调用方核对返回值、外部调用次数和整数回绕。
#include <stdint.h>
#include <stdio.h>

extern int32_t object_branch(int32_t);
extern int32_t object_second(int32_t);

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
    puts("objects ok");
    return 0;
}
