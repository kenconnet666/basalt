// 逐行步过（debug.py 的 lines）：if、switch、循环合流的地方不显示没执行过的行
import std.io;

pub fn main() void {
    var sum: u32 = 0;
    for i in [0 as u32 .. 3) {
        if (i == 1) {
            sum += 10;
        } else if (i == 5) {
            sum += 20;
        }
    }
    while (sum < 12) {
        switch (sum) {
            10 => sum += 1,
            11 => {
                sum += 2;
            },
            else => sum += 3
        }
    }
    if (sum > 1) {
        if (sum > 100) {
            sum = 0;
        }
    }
    io.println($"{sum}");
}
