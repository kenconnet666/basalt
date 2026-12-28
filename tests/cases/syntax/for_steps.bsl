// 三段式的 for：一个一个往上数的换成区间；倒着数、跨着数的是 while 带一步。前一行少了 ; 不连累下一行的循环
import std.io;

pub fn main() void {
    for i := 10; i > 0; i-- { // #error(P001): 'while (i > 0) : (i -= 1) { … }'
        io.println($"{i}");
    }
    for (int k = 0; k < 6; k += 2) { // #error(P001): 'while (k < 6) : (k += 2) { … }'
        io.println($"{k}");
    }
    for (let m = 64; m >= 1; m = m / 2) { // #error(P001): 'while (m >= 1) : (m = m / 2) { … }'
        io.println($"{m}");
    }
    for var n = 0; n < 6; n += 2 { // #error(P001): 'while (n < 6) : (n += 2) { … }'
        io.println($"{n}");
    }
    var wg sync.WaitGroup // #error(P001)
    for i := 0; i < 3; i++ { // #error(P001): a loop is 'for x in xs { … }'
        io.println($"{i}");
    }
}
