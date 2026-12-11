// return #tail f(x)：保证尾调用（musttail），debug 档也不长栈——一千万层的互相递归照样跑完（不是尾调用的话栈早爆了）；
// 解释器那样每条指令一个处理函数、尾调用下一条的；#prefetch 只是提示，不改结果
// #output: even true odd false
// #output: vm 55
// #output: prefetch 3
import std.core.io;

fn is_even(n: u64) bool {
    if (n == 0) return true;
    return #tail is_odd(n - 1);
}

fn is_odd(n: u64) bool {
    if (n == 0) return false;
    return #tail is_even(n - 1);
}

const Vm = struct { pc: usize, acc: i64, code: []const u8 };

// 取下一条指令、尾调用它的处理函数（处理函数的签名都一样）
fn run(vm: *Vm, n: u32) i64 {
    if (vm.pc >= vm.code.len) return vm.acc;
    const op = vm.code[vm.pc];
    vm.pc += 1;
    if (op == 1) return #tail inc(vm, n);
    return #tail add_n(vm, n);
}

fn inc(vm: *Vm, n: u32) i64 {
    vm.acc += 1;
    return #tail run(vm, n);
}

fn add_n(vm: *Vm, n: u32) i64 {
    vm.acc += n as i64;
    return #tail run(vm, n + 1);
}

pub fn main() void {
    io.println($"even {is_even(10000000)} odd {is_odd(10000000)}");
    const code = [_]u8{ 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 };
    var vm = Vm{ .pc = 0, .acc = 0, .code = code[0..] };
    io.println($"vm {run(&vm, 1)}");
    var arr: [4]u32 = .{ 1, 2, 3, 4 };
    #prefetch(&arr[2]);
    #prefetch(&arr[0], .{ .rw = .write, .locality = 1 });
    io.println($"prefetch {arr[2]}");
}
