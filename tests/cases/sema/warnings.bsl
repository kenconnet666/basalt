// 警告（build.md 第 4.5 节）：没用到的局部变量和参数（_ 开头的、_ = x; 的不算）、走不到的代码、返回值没用、while (true) 里的 break
import builtin;

fn helper(x: u32, unused: u32, _ctx: u32) u32 { // #error(S103): 'unused' is never used
    const y: u32 = 1; // #error(S103): 'y' is never used
    const z: u32 = 2;
    _ = z;
    return x;
    _ = x; // #error(S104): never reached
}

pub fn caller() void {
    helper(1, 2, 3); // #error(S101): the return value
}

// 编译期就知道不走的那支（别的平台）不查，但里面用到的参数算用过
pub fn per_os(on_windows: u32, elsewhere: u32) u32 {
    if (builtin.os == .windows) {
        return on_windows;
    } else {
        return elsewhere;
    }
}

// 表达式形式的 if 一样：只查走得到的那支（另一支的类型、引用的符号都不管），里面用到的参数算用过
pub fn per_os_expr(on_windows: u32, elsewhere: i64) u64 {
    return if (builtin.os == .windows) on_windows as u64 else elsewhere as u64;
}

// 左边编译期就定了结果的 and / or（两个平台上都是 false and …）：右边不查，里面用到的参数算用过
pub fn never_both(n: u32) bool {
    return (builtin.os == .windows and builtin.os == .linux) and n > 3;
}

pub fn loops() u32 {
    var i: u32 = 0;
    while (true) {
        i += 1;
        if (i > 3) break;
    }
    return i;
}

pub fn forever() u32 {
    while (true) {}
}

// 只经 ?? break 出循环：后面的 return 走得到（不报 S104）
pub fn first_none(xs: []const ?u32) u32 {
    var i: usize = 0;
    var sum: u32 = 0;
    while (true) : (i += 1) {
        if (i >= xs.len) return sum;
        const x = xs[i];
        if (x == null) break;
        sum += x;
    }
    return sum;
}

// ?? break 套在别的表达式里（i + (… ?? break)、调用的实参）：也是出口，后面的 return 走得到（以前当成死循环：
// 报 S104，后面的代码也不生成，跑起来停不下来）
pub fn after_nested_break(xs: []const ?u32) u32 {
    var i: usize = 0;
    var sum: u32 = 0;
    while (true) {
        sum = sum + (xs[i] ?? break);
        i = #min(i + 1, xs.len - 1);
    }
    return sum;
}

// 有 deinit 的局部变量：没调用 x.deinit()、也没交出去时警告（S106）
const Buffer = struct {
    len: u32,

    pub fn init() Buffer {
        return .{ .len = 0 };
    }

    pub fn deinit(self: *Buffer) void {
        self.len = 0;
    }

    pub fn push(self: *Buffer) void {
        self.len += 1;
    }
};

fn keep(b: Buffer) u32 {
    return b.len;
}

pub fn buffers() Buffer {
    var leaked = Buffer.init(); // #error(S106): 'leaked' has a 'deinit' but is never released
    leaked.push();
    var freed = Buffer.init();
    freed.push();
    freed.deinit();
    var scoped = Buffer.init();
    _ = scoped.len;
    scoped.deinit();
    const passed = Buffer.init();
    _ = keep(passed);
    const returned = Buffer.init();
    return returned;
}

// 命名约定（syntax.md 第 1.1 节，S107）
pub const bad_type = struct { x: u32 }; // #error(S107): type 'bad_type' should be PascalCase: 'BadType'
pub const HTTPServer = struct { // #error(S107): type 'HTTPServer' should be PascalCase: 'HttpServer'
    maxDepth: u32, // #error(S107): field 'maxDepth' should be snake_case: 'max_depth'
};
pub const Mode = enum { fastMode, slow }; // #error(S107): enum member 'fastMode' should be snake_case: 'fast_mode'

pub fn parseJson( // #error(S107): function 'parseJson' should be snake_case: 'parse_json'
    inputText: u32, // #error(S107): parameter 'inputText' should be snake_case: 'input_text'
) u32 {
    const totalCount: u32 = inputText; // #error(S107): variable 'totalCount' should be snake_case: 'total_count'
    return totalCount;
}

pub extern fn GetTickCount() u32; // C 的名字照原样
