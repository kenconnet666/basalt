// 回调在括号里，类型构造器后的花括号仍是初始化。
fn use_callback() void {
    const b = Box(u32){ .value = 1, .next = null };
    const list = RawList(u32){};
    parallel_for(n, 64, |start, end| => {
        work(start, end);
    });
    const flags = mode() | wide | 1;
    const pick = choose(flags, |.{ .a, .b }| => {
        use(a, b);
    });
}
inline fn removed() void {} // #error(P001): 'inline fn' isn't part of basalt
fn legacy_value(x: u32) u32 => x; // #error(P001): a named function needs a body
fn legacy() void {
    call(|x| x + 1); // #error(P001): expected '=>' after lambda parameters
    call(|| { run(); }); // #error(P001): a lambda's body comes after '=>': '|x| => { … }'
    f() do |x| { use(x); } // #error(P001): pass the callback inside parentheses
    g() { run(); } // #error(P001): pass the callback inside parentheses
}
