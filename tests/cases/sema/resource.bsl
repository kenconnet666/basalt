// 资源检查（safety.md 第 3 节）
// S022 刚放掉又返回；S110 声明和释放之间有会跳过它的 return；
// S112 复制了别处的资源；S113 丢掉新拿到的资源；不该报的放在后面
import std.core.co;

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

var steps: u32 = 0;

fn step() !void {
    steps += 1;
    if (steps > 3) return error.too_many;
}

async fn managed() co.Gen(u32) {
    var r = make();
    #coro_on_close(|| => { r.deinit(); });
    yield r.n;
}

async fn conditional(stop: bool) co.Gen(u32) {
    var r = make(); // #error(S106): 'r' has a 'deinit' but is never released
    #coro_on_close(|| => {
        if (stop) return;
        r.deinit();
    });
    yield r.n;
}

fn released_then_returned() !Res {
    var r = make();
    step() catch |err| {
        r.deinit();
        return err;
    };
    r.deinit();
    return r; // #error(S022): already been released
}

fn released_then_returned_plain() Res {
    var r = make();
    r.deinit();
    return r; // #error(S022): already been released
}

fn early_manual(c: bool) !void {
    var r = make(); // #error(S110): a 'return' between 'r' and its 'r.deinit()'
    try step();
    if (c) return;
    r.deinit();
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

// 初始化失败时释放，成功时交给调用方
fn build() !Res {
    var r = make();
    step() catch |err| {
        r.deinit();
        return err;
    };
    return r;
}

// 就地使用后释放
fn adjacent() void {
    var r = make();
    r.n = 2;
    r.deinit();
}

// 分支里先放了再 return：不漏
fn branch_release(c: bool) void {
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

// 按值交给其他函数，由接收方负责释放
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
    for value in managed() { _ = value; }
    for value in conditional(true) { _ = value; }
    if (released_then_returned()) |r| _ = r.n else |_| {}
    _ = released_then_returned_plain().n;
    early_manual(true) catch {};
    var h = Holder{ .r = .{}, .rs = .{ .{}, .{} } };
    var r = make();
    copies(&h, &r);
    drops();
    if (build()) |b| param(b) else |_| {}
    adjacent();
    branch_release(false);
    handed(make());
    _ = look(&h);
    drop_copy(&h);
    r.deinit();
}
