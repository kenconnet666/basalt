// #release
// #args: basalt
// #output: startup ok
// 从进程入口、整数内建和切片哈希三处核对同一份状态，切到测试模式后再核对固定种子。
import std.io;
import std.core.c;
import std.core.hash;

extern fn bs_rt_args(argc: *i32) ?[*][*:0]const u8;
extern fn bs_test_init() void;
extern var bs_hash_seed: u64;

fn verify(seed: u64, text: []const u8) !void {
    if (#hash(text) != hash.rapidhash(text, seed)) return error.byte_seed;
    const input: u64 = 0x720842f35156e;
    const product = ((input ^ seed) as u128) * 0x8bb84b93962eacc9;
    if (#hash(input) != (#trunc(u64, product) ^ #trunc(u64, product >> 64))) return error.integer_seed;
}

pub fn main() !void {
    var count: i32 = 0;
    const args = bs_rt_args(&count);
    if (args == null) return error.no_args;
    if (count != 2 or c.span(args[1]) != "basalt") return error.wrong_args;
    const first = bs_hash_seed;
    try verify(first, c.span(args[1]));
    bs_test_init();
    const fixed: u64 = 0x2d358dccaa6c78a5;
    if (bs_hash_seed != fixed) return error.test_seed;
    try verify(fixed, c.span(args[1]));
    bs_test_init();
    if (bs_hash_seed != fixed) return error.seed_changed;
    io.println("startup ok");
}
