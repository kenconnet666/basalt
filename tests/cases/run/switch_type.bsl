// 按类型分支的 switch：编译期就挑好走哪支，别的不查；当语句、当值、当类型；一支几个类型、写成 []const u8 的类型
// #output: pos 1 vel 2 hp 30
// #output: int text other
// #output: 4 8 3
// #output: 7 1.5
import std.io;

const Position = struct { x: i32 };
const Velocity = struct { dx: i32 };
const Health = struct { hp: i32 };

const World = struct {
    pos: ?Position = null, vel: ?Velocity = null, hp: ?Health = null,

    fn add(self: *World, c: $C) void {
        switch (C) {
            Position => self.pos = c,
            Velocity => self.vel = c,
            Health => self.hp = c,
            else => #compile_error("not a component")
        }
    }
};

fn kind(T: type) []const u8 {
    return switch (T) {
        i32, u32, i64 => "int",
        []const u8 => "text",
        else => "other"
    };
}

fn Wide(T: type) type {
    return switch (T) { i8, i16 => i32, f32 => f64, else => T };
}

fn half(x: $T) T {
    switch (#TypeOf(x)) {
        f32, f64 => return x / 2,
        else => return x >> 1
    }
}

pub fn main() void {
    var w = World{};
    w.add(Position{ .x = 1 });
    w.add(Velocity{ .dx = 2 });
    w.add(Health{ .hp = 30 });
    io.println($"pos {w.pos.!.x} vel {w.vel.!.dx} hp {w.hp.!.hp}");
    io.println($"{kind(i32)} {kind([]const u8)} {kind(bool)}");
    io.println($"{#size_of(Wide(i8))} {#size_of(Wide(f32))} {#size_of(Wide([3]u8))}");
    io.println($"{half(14 as i32)} {half(3 as f32)}");
}
