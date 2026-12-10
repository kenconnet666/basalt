// 出错后同步：一处错只报一次，后面的语句和声明照常分析
fn a() void {
    const = 1; // #error(P001): expected 'identifier'
    const ok = 2;
}

fn b() void {
    return 1 +; // #error(P001): expected an expression
}

const c = 3
fn d() void {} // #error(P001): expected ';'

const e = x < y < z; // #error(P001): cannot be chained

const f = t.0.1; // #error(P001): write '(t.0).1'
const g = t.0; // 元组的元素（syntax.md 第 5.3 节）
