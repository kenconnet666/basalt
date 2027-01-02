// bool 经接口、函数指针、lambda 传过去：被调的那边当它高位是清零的，调用的这边要保证。?T 的“有没有”也是一个 bool。
// 2027-01-02：只有直接调用标了 zeroext，WebAssembly 上经接口传的 null 到了那边成了“有值，是 0”
// #release
// #output: interface: 10 20 10 20
// #output: pointer: 10 20 10 20
// #output: lambda: 10 20 10 20
// #output: null: none none 7
// #output: index: 20 10 20 10 10 20 10 20
// #output: low bit: 20 10 20 20 10 20
import std.io;

const table = [2]u32{ 10, 20 };

const Picker = interface {
    fn pick(self: *Self, b: bool) u32;
    fn told(self: *Self, first: u8, x: ?i64) ?i64;
};

const Plain = struct {
    add: u32 = 0,

    @inline(.never)
    pub fn pick(self: *Plain, b: bool) u32 { return table[b as usize] + self.add; }

    @inline(.never)
    pub fn told(self: *Plain, first: u8, x: ?i64) ?i64 { _ = first; return if (x) |*v| v.* + self.add as i64 else null; }
};

const Ten = struct {
    pub fn pick(self: *Ten, b: bool) u32 { _ = self; return if (b) 1 else 2; }
    pub fn told(self: *Ten, first: u8, x: ?i64) ?i64 { _ = .{ self, x }; return first as i64; }
};

@inline(.never)
fn plain(b: bool) u32 { return table[b as usize]; }

@inline(.never)
fn through(p: Picker, f: *fn (bool) u32, g: Fn(bool) u32, n: u32) void {
    // (n >> 3) & 1 != 0 在寄存器里上面还有别的位：没清就拿去当下标，读到不知哪里去
    const one = n & 1 != 0;
    const far = (n >> 3) & 1 != 0;
    io.println($"interface: {p.pick(false)} {p.pick(true)} {p.pick(one)} {p.pick(far)}");
    io.println($"pointer: {f(false)} {f(true)} {f(one)} {f(far)}");
    io.println($"lambda: {g(false)} {g(true)} {g(one)} {g(far)}");
}

// 最低一位直接当 bool：寄存器里上面的位都还在
@inline(.never)
fn low(p: Picker, f: *fn (bool) u32, g: Fn(bool) u32, x: u32, y: u32) void {
    io.print($"low bit: {p.pick(#trunc(u1, x) == 1)} {p.pick(#trunc(u1, y) == 1)} {f(#trunc(u1, x) == 1)}");
    io.println($" {g(#trunc(u1, x) == 1)} {g(#trunc(u1, y) == 1)} {p.pick(#trunc(u1, x >> 7) == 1)}");
}

fn say(x: ?i64) void { if (x) |v| io.print($" {v}") else io.print(" none"); }

pub fn main() void {
    var s = Plain{};
    var other = Ten{};
    const p = if (#black_box(true)) &s as Picker else &other as Picker; // 编译时不知道是哪个
    var n: u32 = 0xfffffff8; // 第 3 位是 1，第 0 位是 0
    n = #black_box(n);
    const extra: u32 = #black_box(0 as u32);
    through(p, plain, |b| => table[b as usize] + extra, n);
    io.print("null:");
    say(p.told(0xff, null));
    var none: ?i64 = null;
    none = #black_box(none);
    say(p.told(0xff, none));
    say(p.told(0xff, 7));
    io.println("");
    io.print("index:");
    var bits: u32 = 0xa5; // 1010 0101，低位先
    bits = #black_box(bits);
    for i in [0 as u32..8) { io.print($" {p.pick((bits >> i) & 1 != 0)}"); }
    io.println("");
    low(p, if (#black_box(true)) plain else other_way, |b| => table[b as usize] + extra, 0xdeadbeef, 0xabcdef00);
}

fn other_way(b: bool) u32 { return if (b) 1 else 0; }
