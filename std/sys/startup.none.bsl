// 没有系统的目标（网页里的 wasm、单片机）：没有命令行、环境变量、信号和线程的栈。哈希的种子在那个目标的包里（std/wasm/rt.bsl）

const Environment = ?[*]?[*:0]const u8;

pub const environment = nothing;

fn nothing() Environment {
    return null;
}

pub fn random_read(p: [*]u8, n: usize) isize {
    _ = p;
    _ = n;
    return -1; // std.sys 的 os_random（sys_os.none.bsl）才是入口
}
