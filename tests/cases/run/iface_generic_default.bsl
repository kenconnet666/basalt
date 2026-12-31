// #output: value: 7 8 0102
// #output: pointer: 2 8
// #output: where: 4 own 5
// #output: default inside: 16
// #output: static: 8
// #output: read: 258 true
// #output: strings: ab ab ab
// #release
// 接口里带默认实现的方法能是泛型的：不进函数表，经接口值调时照这次的类型造一份（Self 就是接口）；类型自己写了同名的用自己的
import std.core.mem;
import std.io;

const Sink = interface {
    fn put(self: *Self, bytes: []const u8) !void;
    fn count(self: *const Self) usize;

    pub fn put_value(self: *Self, v: $T, comptime order: mem.Endian = .little) !usize {
        var buf: [#size_of(T)]u8 = undefined;
        mem.write(T, &buf, v, order);
        try self.put(&buf);
        return buf.len;
    }

    // 默认实现里再调泛型的默认实现
    pub fn put_pair(self: *Self, v: $T) !usize { return try self.put_value(v) + try self.put_value(v); }

    pub fn repeated(self: *Self, comptime n: u32, s: []const u8) !void {
        for _ in comptime [0..n) { try self.put(s); }
    }
};

const Source = interface {
    fn take(self: *Self, out: []u8) !void;

    pub fn take_as(self: *Self, T: type) !T {
        var buf: [mem.wire_size(T)]u8 = undefined;
        try self.take(&buf);
        return mem.read(T, &buf, .big);
    }
};

const Buffer = struct {
    data: [64]u8 = undefined, len: usize = 0, at: usize = 0,

    pub fn put(self: *Buffer, bytes: []const u8) !void {
        if (self.len + bytes.len > self.data.len) return error.full;
        mem.copy(self.data[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }

    pub fn count(self: *const Buffer) usize { return self.len; }

    pub fn take(self: *Buffer, out: []u8) !void {
        mem.copy(out, self.data[self.at..][0..out.len]);
        self.at += out.len;
    }
};

// 自己写了同名的
const Loud = struct {
    n: usize = 0,

    pub fn put(self: *Loud, bytes: []const u8) !void { self.n += bytes.len; }
    pub fn count(self: *const Loud) usize { return self.n; }
    pub fn put_value(self: *Loud, v: $T) !usize { io.print($"own {v} "); self.n += 1; return 0; }
};

fn both(s: *$S, v: u32) !usize where S: Sink { return s.put_value(v); }

pub fn main() !void {
    var b = Buffer{};
    const s = &b as Sink;
    _ = try s.put_value(7 as u8);
    _ = try s.put_value(8 as u32);
    _ = try s.put_value(0x0102 as u16, .big);
    io.println($"value: {b.data[0]} {b.data[1]} {b.data[5]:02}{b.data[6]:02}");

    var c = Buffer{};
    var held = &c as Sink;
    const p = &held;
    io.println($"pointer: {try p.put_value(1 as i16)} {try p.put_value(1.5 as f64)}");

    var d = Buffer{};
    var loud = Loud{};
    io.print($"where: {try both(&d, 1)} ");
    _ = try both(&loud, 5);
    io.println("");

    var e = Buffer{};
    io.println($"default inside: {try (&e as Sink).put_pair(1 as u64)}");
    io.println($"static: {try Sink.put_value(&e, 2 as u64)}");

    var f = Buffer{};
    try f.put(&.{ 1, 2, 1 });
    const from = &f as Source;
    io.println($"read: {try from.take_as(u16)} {try from.take_as(bool)}");

    var g = Buffer{};
    try (&g as Sink).repeated(3, "ab ");
    io.println($"strings: {g.data[0..g.len]}");
}
