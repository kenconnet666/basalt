// 照别的语言的习惯写：随机数的几种叫法、memmove、整数转枚举
import std.io;
import std.core.mem;
import std.core.random;

const Kind = enum(u8) { a = 1, b = 7 };

pub fn main() void {
    var rng = random.new(); // #error(S012): random numbers come from a generator you hold: 'var rng = random.Random.init(42);'
    _ = rng;
    var key: [16]u8 = undefined;
    random.fill(&key); // #error(S012): bytes nobody can guess (keys, tokens) come from the system: 'io.random_bytes(&buf);'
    #memmove(key[1..], key[0..15]); // #error(S001): write 'mem.copy(dst, src)' ('mem.move' when they may overlap)
    mem.memmove(key[1..], key[0..15]); // #error(S012): did you mean 'move'?
    mem.put_int(u16, &key, 0, 5, .little); // #error(S012): did you mean 'set_int_at'?
    const k = #int_to_enum(Kind, key[0]); // #error(S001): 'num.checked_cast(n, Kind)' gives null when no member has that value
    io.println($"{k}");
}
