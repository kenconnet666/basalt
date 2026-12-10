// scope 的编译期检查（syntax.md 第 10.1 节）：要有 deinit、实参对得上；不能复制、不能重新赋值；
// 交出去以后不能再用、不能再交；只在一部分路上交了的汇合以后不能用；循环里不能交循环外面的；return x 是交出去，不报错
const File = struct {
    fd: i32,
    pub fn deinit(self: *File) void {
        _ = self;
    }
};

const Plain = struct { x: i32 };

const Pooled = struct {
    id: i32,
    pub fn deinit(self: *Pooled, pool: u32) void {
        _ = self;
        _ = pool;
    }
};

fn keep(f: File) void {
    _ = f;
}

fn missing() void {
    scope p = Plain{ .x = 1 }; // #error(S012): has no 'deinit' method
}

fn no_args() void {
    scope p = Pooled{ .id = 1 }; // #error(S010): write it in 'scope(…)'
}

fn copies() void {
    scope f = File{ .fd = 1 };
    const g = f; // #error(S022): can't be copied
    f = File{ .fd = 2 }; // #error(S022): can't be reassigned
    keep(g);
}

fn after() void {
    scope f = File{ .fd = 1 };
    keep(take f);
    _ = f.fd; // #error(S022): was handed over earlier on this path
}

fn twice() void {
    scope f = File{ .fd = 1 };
    keep(take f);
    keep(take f); // #error(S022): was handed over earlier on this path
}

fn some(c: bool) void {
    scope f = File{ .fd = 1 };
    if (c) keep(take f);
    _ = f.fd; // #error(S022): handed over on some paths
}

fn in_loop(n: u32) void {
    scope f = File{ .fd = 1 };
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        keep(take f); // #error(S022): handed over inside the loop
    }
}

fn not_scope() void {
    const f = File{ .fd = 1 };
    keep(take f); // #error(S022): is not a scope variable
}

fn in_defer() void {
    scope f = File{ .fd = 1 };
    defer keep(take f); // #error(S022): 'take' can't be used here
}

fn handed() File {
    scope f = File{ .fd = 1 };
    return f;
}

fn inner_loop(n: u32) void {
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        scope f = File{ .fd = 1 };
        keep(take f); // 每一圈是新的一个：不报错
    }
}
