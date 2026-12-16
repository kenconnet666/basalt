// 用 C 独立记录执行顺序，区分短路跳过、重复求值和参数顺序颠倒。
static int sequence;

int record(int value) {
    sequence = sequence * 10 + value;
    return value;
}

int consume(void) {
    int result = sequence;
    sequence = 0;
    return result;
}

typedef signed char (*Operation)(signed char, signed char);
extern signed char bir_apply(Operation, signed char, signed char);

static signed char difference(signed char a, signed char b) {
    return (signed char)(a - b);
}

signed char through_c(Operation add, signed char a, signed char b) {
    return bir_apply(difference, add(a, b), b);
}

// 按目标平台的指针宽度独立给出切片布局，经过 C 和 Basalt 两侧各移动一次。
typedef struct {
    unsigned int *ptr;
    __SIZE_TYPE__ len;
} View;
extern View bir_tail(View items);

View through_view(View items) {
    items.ptr++;
    items.len--;
    return bir_tail(items);
}

unsigned int shared_number = 40;

unsigned int read_number(void) {
    return shared_number;
}
