// 捕获到的改不了：两条报错都直说“自己拿着”，原来一条叫写 |*x|、另一条说 |*x| 是只读的，照着改转圈
import std.core.mem;
import std.core.collections.{Deque, List};

fn drain(jobs: *Deque(List(u32))) void {
    while (jobs.pop_front()) |x| { defer x.deinit(); } // #error(S009): and it's yours now: 'var own = x;'
    while (jobs.pop_front()) |*x| { defer x.deinit(); } // #error(S009): what a call gave is captured to be read
}

pub fn main() void {
    var jobs: Deque(List(u32)) = .{};
    drain(&jobs);
    jobs.deinit(mem.c_allocator());
}
