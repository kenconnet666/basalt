// 资源（有 deinit 的类型）的检查（safety.md 第 3 节，照 Zig 的 var + defer / errdefer）：
// S022 defer 放掉了又 return 出去；S110 声明和释放之间有会跳过它的 return / try；S111 defer 隔着几句（弱警告）；
// S112 复制了别处的资源；S113 丢掉新拿到的资源；不该报的放在后面
const Res = struct {
    n: u32 = 0,

    pub fn deinit(self: *Res) void {
        self.n = 0;
    }
};

const Holder = struct {
    r: Res,
    rs: [2]Res,
};

fn make() Res {
    return .{};
}

fn step() anyerror!void {}

fn released_then_returned() anyerror!Res {
    var r = make();
    defer r.deinit();
    step() catch |err| return err;
    return r; // #error(S022): use 'errdefer'
}

fn released_then_returned_plain() Res {
    var r = make();
    defer r.deinit();
    return r; // #error(S022): drop the 'defer'
}

fn early_manual(c: bool) anyerror!void {
    var r = make(); // #error(S110): a 'return' between 'r' and its 'r.deinit()'
    step() catch |err| return err;
    if (c) return;
    r.deinit();
}

fn early_defer() anyerror!void {
    var r = make(); // #error(S110): a 'return' between 'r' and its 'defer'
    step() catch |err| return err;
    defer r.deinit();
}

fn late() void {
    var r = make(); // #error(S111): released by a 'defer' a few lines down
    r.n = 1;
    defer r.deinit();
}

fn copies(h: *Holder, p: *Res) void {
    const a = h.r; // #error(S112): still belongs to the struct it's a field of
    const b = h.rs[1]; // #error(S112): the array or slice it's an element of
    const c = p.*; // #error(S112): the place the pointer points to
    _ = a.n + b.n + c.n;
}

fn drops() void {
    _ = make(); // #error(S113): '_ =' drops it without releasing it
    make(); // #error(S113): ignoring it leaks it
}

// ---------------------------------------------------------------- 不该报的

// 造好再交出去：errdefer 只在出错时放
fn build() anyerror!Res {
    var r = make();
    errdefer r.deinit();
    step() catch |err| return err;
    return r;
}

// 紧跟着声明的 defer
fn adjacent() void {
    var r = make();
    defer r.deinit();
    r.n = 2;
}

// 分支里先放了再 return：不漏
fn branch_release(c: bool) anyerror!void {
    var r = make();
    if (c) {
        r.deinit();
        return;
    }
    r.deinit();
}

// 按值传进来的参数是这个函数的：照常要放（这里放了）；从别的局部变量拿过来（var x = r）是交给 x，不算复制
fn param(r: Res) void {
    var x = r;
    x.deinit();
}

// 交出去过（按值当实参）：放不放由那边管，不提示挪 defer
fn handed(r: Res) void {
    var x = make();
    x.n = 1;
    param(x);
    param(r);
}

// 看别处的资源用指针：不复制
fn look(h: *Holder) u32 {
    const p = &h.r;
    return p.n;
}

// 丢掉的是复制来的（不归这里管）：不算漏
fn drop_copy(h: *Holder) void {
    _ = h.r;
}

pub fn main() void {
    if (released_then_returned()) |r| _ = r.n else |_| {}
    _ = released_then_returned_plain().n;
    early_manual(true) catch {};
    early_defer() catch {};
    late();
    var h = Holder{ .r = .{}, .rs = .{ .{}, .{} } };
    var r = make();
    defer r.deinit();
    copies(&h, &r);
    drops();
    if (build()) |b| param(b) else |_| {}
    adjacent();
    branch_release(false) catch {};
    handed(make());
    _ = look(&h);
    drop_copy(&h);
}
