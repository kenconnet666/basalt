// 强制两层内联，三份同名变量在调用期间都要保留。第二次停在实体函数里检查内联范围已经结束。
__attribute__((noinline)) int capture(int input) {
    volatile int same = input;
    return same;
}

__attribute__((always_inline)) static inline int leaf(int x) {
    volatile int same = x + 3;
    return capture(same) + same;
}

__attribute__((always_inline)) static inline int middle(int x) {
    volatile int same = x + 2;
    return leaf(same) + same;
}

__attribute__((noinline)) int outer(int x) {
    volatile int same = x + 1;
    int first = middle(same);
    return capture(first) + same;
}

int main(int argc, char **argv) {
    return outer(argc) == 20 ? 0 : 1;
}
