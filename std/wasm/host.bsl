// 宿主给的导入（模块 env；selfhost/driver/build/link.bsl 的 wasm_host_imports 只许这几个没定义）：tools/ci/wasm_run.mjs 在 Node 里给。
// 指针、长度按 wasm64 的 i64 传

extern fn basalt_write(fd: i32, ptr: [*]const u8, len: usize) void;
extern fn basalt_exit(code: i32) noreturn;
extern fn basalt_args(buf: [*]u8, cap: usize) usize;

// 写到宿主的标准输出
pub fn print(s: []const u8) void {
    basalt_write(1, s.ptr, s.len);
}

// 写到宿主的标准错误
pub fn eprint(s: []const u8) void {
    basalt_write(2, s.ptr, s.len);
}

// 命令行参数（不含程序名）：写进 buf、参数之间用 NUL 隔开（每个后面都有一个），返回写了多少字节（放不下的丢掉）
pub fn args(buf: []u8) usize {
    return basalt_args(buf.ptr, buf.len);
}

// 带退出码结束（宿主不再回到程序里）
pub fn exit(code: i32) noreturn {
    basalt_exit(code);
}
