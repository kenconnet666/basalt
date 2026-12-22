// 类型函数、函数体里写的 struct { … } 能用外面编译期就知道的局部常量和局部类型；里面还能写自己（字段、方法、运算符）
// #output: 11 1 4 4
// #output: 1024 2 110
// #output: 7 10
import std.io;

fn Bits(comptime n: usize) type {
    const Word = if (n <= 8) u8 else if (n <= 16) u16 else u32;
    const last = n - 1;
    const wide = #bits(Word) > 8;
    return struct {
        bits: Word = 0,
        seen: [last]u8 = undefined,

        pub fn on(self: Bits(n), i: u32) Bits(n) {
            return .{ .bits = self.bits | (1 as Word) << i };
        }

        pub fn operator|(a: Bits(n), b: Bits(n)) Bits(n) {
            return .{ .bits = a.bits | b.bits };
        }

        pub fn operator+=(a: *Bits(n), b: Bits(n)) void {
            a.bits += b.bits;
        }

        pub fn room(_: Bits(n)) usize {
            return if (wide) last * 10 else last;
        }
    };
}

// 自己指着自己
fn Chain(T: type) type {
    return struct {
        value: T,
        next: ?*const Chain(T) = null,
        other: ?*Chain(T) = null,

        pub fn total(self: *const Chain(T)) T {
            var sum = self.value;
            var at = self.next;
            while (at) |x| : (at = x.next) { sum += x.value; }
            return sum;
        }
    };
}

// 普通的函数里也一样
fn local(x: i32) i32 {
    const size = 3;
    const Item = struct { v: i32 };
    const Row = struct {
        items: [size]Item,

        fn sum(self: *const Row) i32 {
            var n: i32 = 0;
            for i in [0..size) { n += self.items[i].v; }
            return n;
        }
    };
    const r = Row{ .items = .{ .{ .v = x }, .{ .v = 1 }, .{ .v = 2 } } };
    return r.sum();
}

pub fn main() void {
    var a = Bits(5){}.on(1) | Bits(5){}.on(3);
    a += .{ .bits = 1 };
    const b = Bits(12){}.on(10);
    io.println($"{a.bits} {#size_of(#TypeOf(a.bits))} {a.seen.len} {a.room()}");
    io.println($"{b.bits} {#size_of(#TypeOf(b.bits))} {b.room()}");
    const tail = Chain(i32){ .value = 3 };
    const head = Chain(i32){ .value = 4, .next = &tail };
    io.println($"{head.total()} {local(7)}");
}
