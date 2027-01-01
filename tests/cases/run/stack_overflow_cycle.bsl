// 几个函数绕着调自己爆了栈：重复的一圈只打一遍、说又来了几遍，中间的数个数，最外面从哪进来的照样看得见
// （2026-12-31：写电子表格时八十行里七十行是同样四层，看不到是从哪进来的）
// #not: loongarch64（qemu-user 里经信号帧展开不了）
// #exit: 102
// #output: crash: stack overflow (recursion that never ends
// #output: stack trace:
// #output: stack_overflow_cycle.bsl:15
// #output: the same 3 frames
// #output: more frames
// #output: main  tests/cases/run/stack_overflow_cycle.bsl:28
@allow(.recursion) @inline(.never)
fn cell(n: usize) usize {
    var pad: [40]usize = undefined;
    pad[n % 40] = n;
    return formula(n + pad[n % 40] % 3) + 1;
}

@allow(.recursion) @inline(.never)
fn formula(n: usize) usize { return operand(n + 1) * 2; }

@allow(.recursion) @inline(.never)
fn operand(n: usize) usize {
    if (n == 7) return 1;
    return cell(n + 2) + 3;
}

pub fn main() void {
    _ = cell(10);
}
// #not: wasm32（wasm 上没有调用栈、栈的保护页；放在最后：上面的行号不变，输出里要对行号）
