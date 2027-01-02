// 别的语言的关键字在这里是普通的名字：loop、class、do、unsafe 后面跟着循环体的 {，let、auto、then 后面跟着运算符，都不是那些
// 语言的写法（2027-01-02：切片器里一圈点叫 loop，for p in loop { … } 被说成 Rust 的 loop。整表扫的是 tools/check/words.py）
fn pick(let: u32, auto: u32) u32 {
    if (let > 3) return let;
    while (auto.min(2) > 9) {}
    return if (auto == 2) auto else auto + 1;
}

fn foreach(n: u32) u32 { return n + 1; }

fn choose(then: u32) u32 { return if (then > 1) then else then + 1; }

pub fn main() void {
    const loop = [_]u32{ 1, 2 };
    const class = loop;
    const do = [_]u32{ 3, 4 };
    const unsafe = do;
    var n: u32 = 0;
    for x in loop { n += x; }
    for x, y in class, do { n += x * y; }
    for i, x in [0 as u32 ..), unsafe { n += x + i; }
    switch (loop.len) { 2 => n += 1, else => {} }
    n += pick(n, 2) + choose(n) + foreach(3);
    if (foreach(1) > 2) { _ = foreach(4); }
    if let v = n { _ = v; } // #error(P001): a condition can't declare a name
    const m = if (n > 1) then 3 else 4; // #error(P001): there's no 'then' here: 'if (cond) a else b'
    _ = m;
    loop { break; } // #error(P001): there's no 'loop' here: write 'while (true) { … }'
}
