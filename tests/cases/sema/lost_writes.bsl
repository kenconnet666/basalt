// x.f += g(x)，g 自己也改 x.f：左边先读，g 改的那次丢了（S124）；看不准的不说
const Frame = struct { ip: usize = 0, code: []const u8, next: ?*Frame = null, total: u32 = 0 };

const Vm = struct {
    f: Frame,
    steps: u32 = 0,
    sum: u32 = 0,

    fn arg(_: *Vm, f: *Frame) usize {
        f.ip += 1;
        return f.code[f.ip - 1];
    }

    fn wide(self: *Vm, f: *Frame) usize {
        const hi = self.arg(f);
        return hi << 8 | self.arg(f);
    }

    fn jump(self: *Vm, f: *Frame) void {
        f.ip += self.wide(f); // #error(S124): 'f.ip' is read before the right side runs, and 'arg' in it changes 'ip' too
        const n = self.wide(f);
        f.ip += n;
        f.total += self.arg(f) as u32; // arg 不动 total
    }

    fn step(self: *Vm) u32 {
        self.steps += 1;
        self.f.ip += 1;
        return self.steps;
    }

    fn run(self: *Vm) void {
        self.sum += self.step();
        self.steps += self.step(); // #error(S124): 'step' in it changes 'steps' too
        self.f.ip -= self.step() as usize; // #error(S124): 'step' in it changes 'ip' too
    }

    // 改的是别的那个：不说
    fn add(self: *Vm, other: *Vm) void { self.steps += other.step(); }
};

// 改的是孩子的 total，不是自己的
fn weigh(f: *Frame) u32 {
    f.total = 1;
    if (f.next) |n| f.total += weigh(n);
    return f.total;
}

pub fn main() void {
    var vm = Vm{ .f = .{ .code = "abcdefghijklmnop" } };
    vm.jump(&vm.f);
    vm.run();
    var other = vm;
    vm.add(&other);
    _ = weigh(&vm.f);
}
