// 出错后同步：一处错只报一次，后面的语句和声明照常分析
fn a() void {
    const = 1; // #error(P001): expected a name
    const ok = 2;
}

fn b() void {
    return 1 +; // #error(P001): expected an expression
}

const c = 3 // #error(P001): expected ';' at the end of this line
fn d() void {}

const e = x < y < z; // #error(P001): cannot be chained
const a1 = x < y in 0..5; // #error(P001): cannot be chained
const a2 = x not in xs == y; // #error(P001): cannot be chained
const a3 = x in xs not in ys; // #error(P001): cannot be chained
const a4 = x > y not in xs; // #error(P001): cannot be chained

const f = t.0.1; // #error(P001): write '(t.0).1'
const Z = [*:1]u8; // #error(P001): only 0 can end a pointer or slice
const g = t.0; // 元组的元素（syntax.md 第 5.3 节）

// 结构体里多出来的 ) 不让分析原地打转
const H = struct {
    x: i32,
    ) // #error(P001): this ')' closes nothing
    y: i32,
};
