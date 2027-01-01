// 不同时活着的块用同一段栈，debug 档也是（LLVM 在 debug 档不并，发射器自己来）：十几支、每支半 KB 的 switch，
// 一层栈还是一支那么大（量过：7865 → 2233 字节，release 档 2242）。以前每支各占一格，解释器的求值函数递归两千多层就溢出
// #output: one arm at a time: true
// #output: 1272
import std.io;

fn fill(room: *[512]u8, n: u32) void { for *x, i in room, [0..) { x.* = #trunc(u8, n + i as u32); } }
fn use(room: *const [512]u8) usize { return room[3]; }

@inline(.never)
fn deeper(n: u32, top: usize) usize {
    var here: u8 = #trunc(u8, n);
    const at = #int_from_ptr(&here);
    if (n == 48) { // 走了 48 层，栈用掉多少
        const each = (if (top > at) top - at else at - top) / 48;
        io.println($"one arm at a time: {each < 4096}");
        return 0;
    }
    switch (n % 12) {
        0 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        1 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        2 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        3 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        4 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        5 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        6 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        7 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        8 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        9 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        10 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        11 => { var room: [512]u8 = undefined; fill(&room, n); return use(&room) + deeper(n + 1, top); },
        else => return 0,
    }
}

pub fn main() void {
    var start: u8 = 1;
    const sum = deeper(0, #int_from_ptr(&start));
    io.println($"{sum}");
}
