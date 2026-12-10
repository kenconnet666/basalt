// scope 的编译期检查（syntax.md 第 10.1 节）：要有 deinit、不能整个交出去
// #batch: 2
const File = struct {
    fd: i32,
    pub fn deinit(self: *File) void {
        _ = self;
    }
};

const Plain = struct { x: i32 };

fn leak() File {
    scope f = File{ .fd = 1 };
    return f; // #error(S022): released at the end of its block
}

fn missing() void {
    scope p = Plain{ .x = 1 }; // #error(S012): has no 'deinit' method
}
