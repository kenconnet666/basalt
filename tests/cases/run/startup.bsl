// #release
// #args: basalt
// #output: startup ok
// 从进程入口、整数内建和切片哈希三处核对同一份状态，切到测试模式后再核对固定种子。
import builtin;
import std.io;
import std.core.c;
import std.core.hash;

extern fn bs_rt_args(argc: *i32) ?[*][*:0]const u8;
extern fn bs_test_init() void;
extern var bs_hash_seed: u64;
extern fn __acrt_iob_func(index: u32) *anyopaque;
extern fn _fileno(file: *anyopaque) i32;
extern fn _setmode(fd: i32, mode: i32) i32;

fn verify(seed: u64, text: []const u8) anyerror!void {
    if (#hash(text) != hash.rapidhash(text, seed)) return error.byte_seed;
    const input: u64 = 0x720842f35156e;
    const product = ((input ^ seed) as u128) * 0x8bb84b93962eacc9;
    if (#hash(input) != (#trunc(u64, product) ^ #trunc(u64, product >> 64))) return error.integer_seed;
}

pub fn main() anyerror!void {
    if (builtin.os == .windows) {
        // _setmode 返回切换前的模式，必须在测试自行重定向标准流之前查。
        for index in [0..3) {
            const fd = _fileno(__acrt_iob_func(index as u32));
            if (fd >= 0 and _setmode(fd, 0x8000) != 0x8000) return error.stdio_not_binary;
        }
    }
    var count: i32 = 0;
    const args = bs_rt_args(&count) orelse return error.no_args;
    if (count != 2 or c.span(args[1]) != "basalt") return error.wrong_args;
    const first = bs_hash_seed;
    verify(first, c.span(args[1])) catch |err| return err;
    bs_test_init();
    const fixed: u64 = 0x2d358dccaa6c78a5;
    if (bs_hash_seed != fixed) return error.test_seed;
    verify(fixed, c.span(args[1])) catch |err| return err;
    bs_test_init();
    if (bs_hash_seed != fixed) return error.seed_changed;
    io.println("startup ok");
}
