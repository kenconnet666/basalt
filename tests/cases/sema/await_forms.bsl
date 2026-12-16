// 等待快捷入口与 await 共用挂起限制，任务形状在调用处检查。
import std.io;
import std.core.co;

async fn digit() co.Task(u32) { return 7; }
async fn label() co.Task([]const u8) { return "ok"; }

fn ordinary(fs: io.Io) void {
    await_sleep(fs, .from_ms(1)) catch {}; // #error(S013): 'await_sleep' is only inside an async fn
}

async fn gen(fs: io.Io) co.Gen(u32) {
    _ = await_any(fs, .{digit()}); // #error(S013): 'await_any' is only inside an async fn
    yield 1;
}

async fn invalid(fs: io.Io) co.Task(void) {
    _ = await_all(fs); // #error(S010): 'await_all' takes 2 arguments
    _ = await_any(fs, .{}); // #error(S002): needs a nonempty tuple of tasks
    _ = await_any(fs, .{ digit(), label() }); // #error(S002): needs the same result type
    _ = await_all(fs, .{ digit(), 3 as u32 }); // #error(S002): item 1 needs a task
    _ = await_timeout(fs, .from_ms(2), 1 as i32); // #error(S002): 'await_timeout' needs a task
    const callback: Fn() void = || => {
        await_sleep(fs, .from_ms(1)) catch {}; // #error(S013): 'await_sleep' is only inside an async fn
    };
    callback();
}
