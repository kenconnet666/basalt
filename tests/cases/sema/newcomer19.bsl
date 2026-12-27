// 照直觉写表达式求值器、几个线程分活：变体、原子、队列、分配器写成别的语言里的样子，直接说这里怎么写
import std.core.atomic;
import std.heap;
import std.io;

const Expr = union(enum) { number: f64, negate: *Expr };
const Job = struct { from: u32, to: u32 };

fn show(e: *const Expr) f64 {
    return switch (e) { // #error(S002): can't switch on *const Expr: switch on what it points to, with '.*'
        .number => |n| n,
        .negate => |x| -show(x)
    };
}

pub fn main() !void {
    const x = f64.parse("1.5"); // #error(S012): f64 has no function 'parse': write 'try fmt.parse_float(f64, "1.5")'
    const n = i32.from_str("12"); // #error(S012): i32 has no function 'from_str': write 'try fmt.parse_int(i32, "12", 10)'
    var one: Expr = Expr.number{ 1 }; // #error(S018): 'number' is a variant of Expr, not a type: a value of it is written 'Expr{ .number = … }'
    const two: Expr = .negate(&one); // #error(S012): 'negate' is a variant of Expr, not a function: with its value it's written '.{ .negate = … }'
    var arena = heap.ArenaAllocator.init(heap.gpa()); // #error(S012): an arena is in std.core.mem: 'var arena = mem.Arena.init(heap.gpa());'
    const general = heap.page_allocator; // #error(S012): the general-purpose allocator is 'heap.gpa()'
    var total = atomic.Atomic(u32).init(0);
    total.add(3); // #error(S012): Atomic(u32) has no method 'add'; did you mean 'fetch_add'?
    const all = total.load(); // #error(S010): 'order' is one of .relaxed, .acquire, .release, .acq_rel, .seq_cst
    var q = io.Queue(Job).init(heap.gpa(), 4);
    while (q.pop()) |job| { // #error(S012): Queue(Job) has no method 'pop'; did you mean 'get'?
        for i in [job.from..job.to) { take(i); } // 前面报过了，这里不再说 i 是 usize
    }
    q.push(.{ .from = 1, .to = 2 }); // #error(S012): Queue(Job) has no method 'push'; did you mean 'put'?
    _ = .{ x, n, two, arena, general, all };
}

fn take(_: u32) void {}
