// 两次种子、固定输入和独立计算。字段按声明顺序取值，切片按内容哈希。
import std.io;
import std.core.hash;
import std.core.mem;
import std.core.collections.{HashMap};

extern var bs_hash_seed: u64;
extern fn bs_test_init() void;

const State = enum(i16) { negative = -1, ok = 7 };
const Failure = error{missing};

@derive(.eq, .hash)
const Key = struct { name: []const u8, age: u32, live: bool };

var visits: u32 = 0;

@inline(.never)
fn number(n: i16) u64 {
    return #hash(n);
}

@inline(.never)
fn flag(value: bool) u64 {
    return #hash(value);
}

@inline(.never)
fn state(value: State) u64 {
    return #hash(value);
}

@inline(.never)
fn failure(value: Failure) u64 {
    return #hash(value);
}

@inline(.never)
fn address(p: *const u32) u64 {
    return #hash(p);
}

@inline(.never)
fn single(v: f32) u64 {
    return #hash(v);
}

@inline(.never)
fn double(v: f64) u64 {
    return #hash(v);
}

@inline(.never)
fn bytes(s: []const u8) u64 {
    return #hash(s);
}

@inline(.never)
fn tuple_key(name: []const u8, age: u32, live: bool) u64 {
    return #hash(.{ name, age, live });
}

@inline(.never)
fn counted(key: Key) Key {
    visits += 1;
    return key;
}

@inline(.never)
fn record_key(key: Key) u64 {
    return #hash(counted(key));
}

@inline(.never)
fn check_map(a: mem.Allocator, key: Key) anyerror!void {
    var map: HashMap(Key, u32) = .{};
    map.put(a, key, 42) catch |err| { map.deinit(a); return err; };
    var buf = [_]u8{ 65, 0, 66 };
    const got = map.get(Key{ .name = &buf, .age = key.age, .live = key.live });
    map.deinit(a);
    if ((got orelse return error.no_key) != 42) return error.bad_value;
}

// 对照值按无符号 128 位乘法的高低两半异或计算。
fn fold(a: u64, b: u64) u64 {
    const product = (a as u128) * (b as u128);
    return #trunc(u64, product) ^ #trunc(u64, product >> 64);
}

fn expected(v: u64, seed: u64) u64 {
    return fold(v ^ seed, 0x8bb84b93962eacc9);
}

fn verify(seed: u64) anyerror!void {
    const all = expected(65535, seed);
    if (number(-1) != all or state(.negative) != all) return error.signed;
    if (state(.ok) != expected(7, seed) or flag(true) != expected(1, seed)) return error.integer;
    const code: Failure = error.missing;
    if (failure(code) != expected(#error_code(code), seed)) return error.code;
    const n: u32 = 42;
    if (address(&n) != expected(#int_from_ptr(&n), seed)) return error.pointer;
    if (single(-0.0) != expected(0, seed) or double(-0.0) != single(0.0)) return error.zero;
    if (single(1.5) != double(1.5) or double(1.5) != expected(0x3ff8000000000000, seed)) return error.float;
    const text = "A\x00B";
    const name_hash = hash.rapidhash(text, seed);
    if (bytes(text) != name_hash or bytes("") != hash.rapidhash("", seed)) return error.bytes;
    const first = fold(name_hash ^ expected(17, seed), 0x4b33a62ed433d4a3);
    const final = fold(first ^ expected(1, seed), 0x4b33a62ed433d4a3);
    const key = Key{ .name = text, .age = 17, .live = true };
    if (record_key(key) != final or tuple_key(text, 17, true) != final) return error.fields;
    check_map(mem.c_allocator(), key) catch |err| return err;
}

pub fn main() anyerror!void {
    verify(bs_hash_seed) catch |err| return err;
    bs_test_init();
    verify(0x2d358dccaa6c78a5) catch |err| return err;
    if (visits != 2) return error.evaluation_count;
    io.println("hashing ok");
}
