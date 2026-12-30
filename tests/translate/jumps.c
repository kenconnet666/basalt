// 翻 SQLite 时撞上的几种跳转：goto 进同一条 if 的另一边、case 写在上一个 case 的大括号里、标号后面就是要拆开的块
#include <stdio.h>

static int number(const char *z) {
    int neg = 0, s = 0, d = 0;
start:
    if (*z >= '0' && *z <= '9') {
        s = 1;
integer:
        while (*z >= '0' && *z <= '9') { d = d * 10 + (*z - '0'); z++; }
    } else if (*z == '-') {
        neg = 1;
        z++;
        if (*z >= '0' && *z <= '9') goto integer;
    } else if (*z == '+') {
        z++;
        if (*z >= '0' && *z <= '9') goto integer;
        s = -1;
    } else if (*z == ' ') {
        do { z++; } while (*z == ' ');
        goto start;
    } else {
        s = -2;
    }
    return neg ? -d : d + s * 1000;
}

static int scan(const char *z, int *out) {
    int n = 0;
    for (; *z; z++) {
        switch (*z) {
        case '\'': {
            int quoted;
            quoted = 2;
            n += quoted;
            goto text;
        case '"':
            quoted = 5;
            n += quoted;
text:
            n += 100;
            if (n > 1000) return -1;
            break;
        }
        case '+': {
            int t;
            t = 7;
            goto digits;
        case '0': case '1':
            t = 3;
digits:
            n += t;
            if (z[1] == '.') {
        case '.':
                n += 50;
            }
            break;
        }
        default:
            n += 1;
        }
    }
    *out = n;
    return 0;
}

static int both(int a, int b) {
    int r = 0;
    if (a & 1) {
whole:
        r += a * b;
        switch (b) {
        case 0: goto zero;
        case 3: if (a > 4) goto real; break;
        default: r += 1; break;
        }
        r += 10;
    } else if (a == 8) {
        goto zero;
    } else {
        a |= 1;
        if (b != 5) goto whole;
real:
        r += 1000 + a;
    }
    return r;
zero:
    return -r - 1;
}

// 循环里头的 case（Duff 的装置）
static int copied(int n) {
    int i = 0, k = (n + 3) / 4;
    switch (n % 4) {
    case 0: do { i++;
    case 3:      i += 10;
    case 2:      i += 100;
    case 1:      i += 1000;
            } while (--k > 0);
    }
    return i;
}

int main(void) {
    const char *xs[] = {"12", "-34", "+5", "+", "   77", "x", "-"};
    for (int i = 0; i < 7; i++) printf("%d ", number(xs[i]));
    printf("\n");
    const char *ys[] = {"'", "\"a", "+.", "0.", "1", ".", "''\"\"+0.z"};
    for (int i = 0; i < 7; i++) {
        int n = 0, r = scan(ys[i], &n);
        printf("%d:%d ", r, n);
    }
    printf("\n");
    for (int a = 0; a < 10; a++) for (int b = 0; b < 6; b++) printf("%d ", both(a, b));
    printf("\n");
    for (int n = 1; n < 12; n++) printf("%d ", copied(n));
    printf("\n");
    return 0;
}
