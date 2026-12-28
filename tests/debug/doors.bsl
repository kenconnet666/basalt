// 站在内联函数的门口（debug.py 的 doors）：调用那一行的头一条指令就是内联进来的函数的头一条，停在这儿算在调用的那一行；
// 步过整个跨过去，步入才进门、参数已经放好，步出走到它外头。
// 行号写在 debug.py 里
import std.io;

@inline(.always)
fn twice(n: u32) u32 {
    const m = n * 2;
    return m;
}

@inline(.never)
fn show(k: u32) u32 {
    return twice(k) + 1;
}

pub fn main() void {
    var sum: u32 = 0;
    for i in [1 as u32 .. 3] {
        switch (i) {
            2 => {
                sum += twice(i);
                sum += show(sum);
            },
            else => sum += 1
        }
    }
    io.println($"sum {sum}");
    io.println($"bye");
}
