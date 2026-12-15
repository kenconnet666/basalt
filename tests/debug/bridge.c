// 独立的带符号动态库。保留形参和一次真正的跨模块调用，检验寄存器位置和调试器的回溯。
#ifdef _WIN32
#define API __declspec(dllexport)
#else
#define API __attribute__((visibility("default")))
#endif

API __attribute__((noinline)) int bridge_add(int value) {
    volatile int increment = 2;
    return value + increment;
}
