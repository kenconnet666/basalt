// 写学英语的软件时撞上的（2027-01-01）：两种里的同一个名字、整数转指针、从字段里取出来的不是漏放
const Go = union(enum) { read: u32, write: u32, home };

fn book_of(g: Go) u32 {
    if (g is .read b or g is .write b) return b; // #error(S002): 'switch (g) { .read, .write => |b| …, else => … }'
    return switch (g) { .read, .write => |b| b, else => 0 };
}

const Handle = ?*anyopaque;
extern fn RegCloseKey(key: Handle) i32;

fn close() void {
    _ = RegCloseKey(0x8000 as usize as Handle); // #error(S002): a pointer from an address is '#ptr_from_int(*anyopaque, n)', not 'as'
}

const Saves = struct {
    n: u32,
    fn save(self: *const Saves) u32 { return self.n; }
    pub fn deinit(self: *Saves) void { self.n = 0; }
};

const Study = struct {
    saves: ?Saves,
    spare: Saves,

    fn keep(self: *Study) u32 {
        const disk = self.saves ?? return 0; // #error(S112): still belongs to the struct it's a field of
        return disk.save();
    }

    // 没有就用另一个、现造一个：归谁说不准，不提
    fn either(self: *Study) u32 {
        const disk = self.saves ?? self.spare;
        return disk.save();
    }
};

pub fn main() void {
    var s = Study{ .saves = null, .spare = .{ .n = 1 } };
    defer s.spare.deinit();
    _ = s.keep() + s.either() + book_of(.home);
    close();
}
