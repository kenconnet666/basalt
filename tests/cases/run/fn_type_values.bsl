// Fn(A) R 当值写：类型的别名（const Task = Fn() !void）、泛型的实参（List(Fn() !void)）；返回 !R 的不当成旧的错误集写法
// #output: ran 3 failed bad_task left 2
import std.io;
import std.core.mem;
import std.core.collections.{List};

pub const Task = Fn() !void;

const Queue = struct {
    tasks: List(Fn() !void),
};

fn fail() !void {
    return error.bad_task;
}

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var count: u32 = 0;
    var q = Queue{ .tasks = List(Task).init(a) };
    q.tasks.push(#fn_box(a, [] || => {}));
    q.tasks.push(fail);
    q.tasks.push(#fn_box(a, [] || => {}));
    var first: ?anyerror = null;
    for t in q.tasks.items {
        count += 1;
        t() catch |e| {
            if (first == null) first = e;
        };
    }
    const left = q.tasks.items.len - 1;
    io.println($"ran {count} failed {#error_name(first.!)} left {left}");
}
