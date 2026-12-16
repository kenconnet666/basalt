//*
任务里等 IO（std.md 第 3.3 节，用户 2026-12-10 定 IO 操作也能 await）：io.Group / io.future 收 async fn，事件版当无栈任务跑（只占帧），
任务里 await 能 await 的写法（sleep_op、文件和套接字的 _op、run_blocking_op、等组 / 等 Future 的 wait_op）。
同一段代码跑在阻塞版上（一个任务一个线程，await 就地做完）；取消在睡的任务；Evented.run 直接跑 async fn；
不在任务里时 t.run() 就地跑完（有栈协程里 await 的操作停的是协程）
*//
// #output: blocking: naps 50 | echo hello task | file 9 task file | blocking 42 | future 7
// #output: evented: naps 10000 | echo hello task | file 9 task file | blocking 42 | future 7
// #output: canceled sleep cleanup | run 30 | in fiber 5
import std.io;
import std.core.mem;
import std.core.co;

async fn nap(fs: io.Io, count: *u32) co.Task(void) {
    await io.sleep_op(fs, .from_ms(5)) catch return;
    _ = #atomic_rmw(count, .add, 1, .acq_rel); // 阻塞版一个任务一个线程
}

// 一来一回：服务端收一段、原样发回去；客户端发、收
async fn serve_once(fs: io.Io, l: io.TcpListener) co.Task(void) {
    const c = await l.accept_op(fs) catch return;
    #coro_on_close(|| => { c.close(fs); });
    var buf: [64]u8 = undefined;
    const n = await c.read_op(fs, &buf) catch return;
    await c.write_all_op(fs, buf[0..n]) catch return;
}

async fn ask(fs: io.Io, port: u16, out: *[64]u8, got: *usize) co.Task(void) {
    const s = await io.TcpStream.connect_op(fs, io.Address.ip4(127, 0, 0, 1, port)) catch return;
    #coro_on_close(|| => { s.close(fs); });
    await s.write_all_op(fs, "hello task") catch return;
    got.* = await s.read_op(fs, out) catch 0;
}

// 文件：写进去再读回来
async fn file_round(fs: io.Io, path: []const u8, out: *[64]u8, got: *usize) co.Task(void) {
    const f = fs.open(path, .{ .read = true, .write = true, .create = true, .truncate = true }) catch return;
    #coro_on_close(|| => { fs.close(f); });
    await f.write_all_op(fs, "task file") catch return;
    got.* = await f.read_at_op(fs, out, 0) catch 0;
}

fn slow_answer(x: u32) u32 {
    return x * 2;
}

async fn blocking_part(fs: io.Io, out: *u32) co.Task(void) {
    out.* = await io.run_blocking_op(fs, slow_answer, .{21 as u32});
}

async fn seven(fs: io.Io) co.Task(u32) {
    await io.sleep_op(fs, .from_ms(1)) catch {};
    return 7;
}

// 任务里起一组、等它（wait_op），再起一个 Future、等它
async fn parent(fs: io.Io, a: mem.Allocator, naps: u32, count: *u32, fut_out: *u32) co.Task(void) {
    var g = io.Group.init(fs, a);
    for (0..naps) |_| g.spawn(nap, .{ fs, count }) catch return;
    await g.wait_op();
    const fut = io.future(fs, a, seven, .{fs}) catch return;
    fut_out.* = await fut.wait_op();
}

fn exercise(fs: io.Io, a: mem.Allocator, name: []const u8, naps: u32) anyerror!void {
    var count: u32 = 0;
    var fut_out: u32 = 0;
    var echo: [64]u8 = undefined;
    var echo_n: usize = 0;
    var text: [64]u8 = undefined;
    var text_n: usize = 0;
    var answer: u32 = 0;
    const l = io.TcpListener.listen(fs, io.Address.ip4(127, 0, 0, 1, 0)) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        const port = l.port() catch |err| break :finish err;
        const path = "tasks_io_case.tmp";
        {
            var g = io.Group.init(fs, a);
            g.spawn(parent, .{ fs, a, naps, &count, &fut_out }) catch |err| break :finish err;
            g.spawn(serve_once, .{ fs, l }) catch |err| break :finish err;
            g.spawn(ask, .{ fs, port, &echo, &echo_n }) catch |err| break :finish err;
            g.spawn(file_round, .{ fs, path, &text, &text_n }) catch |err| break :finish err;
            g.spawn(blocking_part, .{ fs, &answer }) catch |err| break :finish err;
            g.wait();
        }
        fs.delete(path) catch |err| break :finish err;
        io.println($"{name}: naps {count} | echo {echo[0..echo_n]} | file {text_n} {text[0..text_n]} | blocking {answer} | future {fut_out}");
        break :finish null;
    };
    l.close(fs);
    if (failed_with) |failure| return failure;
}

var cleaned: bool = false;

async fn long_nap(fs: io.Io, out: *bool) co.Task(void) {
    #coro_on_close(|| => { cleaned = true; });
    await io.sleep_op(fs, .from_secs(30)) catch |e| {
        out.* = e == error.canceled;
        return;
    };
}

fn cancel_case(fs: io.Io, a: mem.Allocator) anyerror!void {
    var canceled = false;
    var g = io.Group.init(fs, a);
    g.spawn(long_nap, .{ fs, &canceled }) catch |err| return err;
    fs.sleep(.from_ms(10)) catch |err| return err;
    g.cancel();
    g.wait();
    if (canceled) io.print("canceled sleep") else io.print("not canceled");
    if (cleaned) io.print(" cleanup");
}

async fn add_later(fs: io.Io, x: u32) co.Task(u32) {
    await io.sleep_op(fs, .from_ms(1)) catch {};
    return x + 10;
}

// 有栈协程里（不是循环跑的任务）：t.run() 就地跑完，里面 await 的 sleep 停的是这个协程
fn in_fiber(fs: io.Io) u32 {
    var t = seven(fs);
    return t.run() - 2;
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();
    exercise(io.blocking(), a, "blocking", 50) catch |err| return err;

    var ev = io.Evented.init(a, .{ .stack_size = 128 * 1024 }) catch |err| return err;
    const failed_with: ?anyerror = finish: {
        ev.run(exercise, .{ ev.io(), a, "evented", 10000 as u32 }) catch |err| break :finish err;
        ev.run(cancel_case, .{ ev.io(), a }) catch |err| break :finish err;
        const r = ev.run(add_later, .{ ev.io(), 20 as u32 });
        const k = ev.run(in_fiber, .{ev.io()});
        io.println($" | run {r} | in fiber {k}");
        break :finish null;
    };
    ev.deinit();
    if (failed_with) |failure| return failure;
}
