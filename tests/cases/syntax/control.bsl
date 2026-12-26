// 旧循环头不能把排除左端点的 (1..5) 误读成包含 1 的区间。
fn legacy(items: []u8, n: u32) void {
    if n > 0 {} // #error(P001): enclose the condition in parentheses
    while n > 0 { break; } // #error(P001): enclose the condition in parentheses
    switch n { else => {} } // #error(P001): enclose the condition in parentheses
    for (items) |x| { use(x); } // #error(P001): a loop is written 'for x in xs { … }'
    for (1..5) |i| { use(i); } // #error(P001): a loop is written 'for x in xs { … }'
    _ = n in 0..5; // #error(P001): write an interval with explicit endpoints
    _ = n in 0..=5; // #error(P001): write an interval with explicit endpoints
    _ = n in [0..=5]; // #error(P001): the closing bracket says whether the end counts
    for i in 0..5 { use(i); } // #error(P001): write the range with brackets
    for i in 0..=5 { use(i); } // #error(P001): write the range with brackets
    switch (n) { [1..5] => {}, else => {} } // #error(P001): write 'in' before an interval
    for x in items use(x); // #error(P001): the body of a 'for' is in braces
    for x in items { use(x); }
    for i in (1..5) { use(i); }
    for i in [1..5) { use(i); }
    switch (n) { in [1..5] => {}, else => {} }
}

// Zig 的几种写法
fn steps(items: []u8) void {
    var a: usize = 0;
    var b: usize = 9;
    while (a < b) : ({ a += 1; b -= 1; }) { use(a); } // #error(P001): the step of a 'while' is one statement
    if (a == 1) return {}; // #error(P001): there's nothing to return: just 'return;'
    for x in find(items) catch return { use(x); } // #error(P001): if this is the body of the loop
}
