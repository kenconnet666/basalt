//*
在被调试程序里调一个函数：

    p add(1, 2)          p scale(2.5, x)        p greet("bob")       p make(3).x
    p list.len()         p point.sum()          p first(&xs, .red)   p find(names, "k")

做法：存下停着的线程的全部寄存器，照调用约定摆好参数，在它的栈上往下留一块（字符串、放返回值的地方、栈上的参数），
返回地址写成一个不能执行的地址（null 那一页里），rip 指到函数入口，放开跑。函数返回时取指令出错、停下来——这就是“调完了”：
读返回值，把寄存器原样放回去。断点先都拿掉，调用里不停（同 LLDB 的默认）；函数自己崩了，一样放回去、报错；
别的线程出了事、按了暂停，放回去、报 interrupted（这时停的地方是那件事）。被调用的函数改过的内存不还原。

参数和返回值怎么传照编译器自己的约定（selfhost/llvm/emit.bsl 的 abi_cat、lower_fn）：标量直接传；成对的（切片、
标量的 ?T / !T、Fn）拆成两个；结构体、数组、联合传地址，返回它们写进调用方给的地方（多出来的第一个参数）。
调试信息里函数的类型写的是语言里的类型（debug.bsl 的 signature），这里按同样的规则分；
调用的结果接着往下走（make(3).x、self.peek(0).name.len、a.first().next()）：先算前面那次调用，结果放在它的栈上、
当一个叫 $1 的局部变量，式子换成 $1.x（unchain）；后一次调用从放着的东西下面开始，不会盖掉。
认不准的（接口值、128 位整数、f16 / f80 / f128）不调，报错。只在 x86_64 的 Windows、Linux 上做了。
*//

import builtin;
import std.core.mem;
import std.core.fmt;
import std.core.collections.{RawList};
import std.core.testing;
import std.io;
import std.sys.posix;
import ..sym.frame.{TypeInfo};
import .values.{LocalValue, Evaluation, value_at, shape_of, encode, loose_value, read_value, register_value, trim};

/// 调用时要读写的寄存器；在存下来的那一块里的位置由平台层给（os_state_at）。xmm0 后面每 16 字节一个
pub const CallReg = enum { rax, rcx, rdx, rsp, rsi, rdi, r8, r9, rip, xmm0 };

// 返回地址：null 那一页里（Windows 头 64K、Linux 的 mmap_min_addr 以下都不映射），一取指令就出错
const landing: u64 = 0x1f0;

// 寄存器里的一份：整数的还是浮点的、几个字节、在这个类型的内存样子里的偏移
const Part = struct { float: bool = false, size: u8 = 8, offset: u32 = 0 };

// 一个类型怎么传
const Pass = union(enum) {
    none, // 不占地方的
    scalar: Part,
    pair: [2]Part,
    address, // 传地址；返回时写进调用方给的地方
    unknown,
};

fn classify(symbols: *Symbols, out: mem.Allocator, index: u32) Pass {
    const ti = os_type_info(symbols, out, index) catch return .unknown;
    if (ti.size == 0) return .none;
    switch (ti.kind) {
        .signed, .unsigned, .boolean, .pointer, .enumeration =>
            return if (ti.size <= 8) .{ .scalar = .{ .size = ti.size as u8 } } else .unknown,
        .float =>
            return if (ti.size == 4 or ti.size == 8) .{ .scalar = .{ .float = true, .size = ti.size as u8 } }
            else .unknown,
        .array => return .address,
        .other => return .unknown,
        .aggregate => {},
    }
    const fs = os_fields(symbols, out, index) catch return .unknown;
    var bits_only = fs.len != 0; // packed struct（字段全是位域）：就是它底下那个整数
    for f in fs { bits_only = bits_only and f.bit_size != 0; }
    if (bits_only) return if (ti.size <= 8) .{ .scalar = .{ .size = ti.size as u8 } } else .unknown;
    const shape = shape_of(symbols, out, ti, fs);
    switch (shape) {
        .slice => return .{ .pair = .{ .{}, .{ .offset = 8 } } },
        .optional_ptr => return .{ .scalar = .{} },
        .optional, .error_union => {
            if (fs.len == 1) return .{ .scalar = .{ .size = 2 } }; // !void：只有错误编号
            const flag = Part{ .size = if (shape == .optional) 1 else 2, .offset = fs[1].offset };
            return switch (classify(symbols, out, fs[0].type_index)) {
                .scalar => |p| .{ .pair = .{ .{ .float = p.float, .size = p.size, .offset = fs[0].offset }, flag } },
                .none, .unknown => .unknown,
                else => .address,
            };
        },
        .tagged => return .address,
        .plain => {},
    }
    if (fs.len == 2 and ti.size == 16 and fs[0].offset == 0 and fs[1].offset == 8) {
        if (fs[0].name == "fn" and fs[1].name == "ctx") return .{ .pair = .{ .{}, .{ .offset = 8 } } }; // Fn 的值
        // 接口值也是成对传的，可是自己写的结构体也能长成这样（那就是传地址）：认不准
        if (fs[0].name == "ctx" and fs[1].name == "vtable") return .unknown;
    }
    return .address;
}

// 一个寄存器参数。scratch：bits 是留的那一块里的偏移，摆的时候换成地址
const Arg = struct { bits: u64, float: bool = false, scratch: bool = false };

const Plan = struct {
    args: RawList(Arg) = .{},
    scratch: RawList(u8) = .{}, // 要放到它栈上的字节：字符串、返回值的地方

    // 留 n 个字节（对齐到 16）；给偏移
    fn reserve(self: *Plan, a: mem.Allocator, n: usize) u64 {
        while (self.scratch.items.len % 16 != 0) self.scratch.push(a, 0);
        const at = self.scratch.items.len;
        for _ in [0..n) { self.scratch.push(a, 0); }
        return at as u64;
    }
};

const Returned = struct { ints: [2]u64, floats: [2]u64, scratch: u64 };

fn le(b: []const u8) u64 {
    var v: u64 = 0;
    for x, i in b, [0..) { if (i < 8) v |= (x as u64) << #trunc(u6, i * 8); }
    return v;
}

fn put(b: []u8, at: usize, v: u64) void {
    mem.write(u64, b[at..].ptr, v, .little);
}

fn get(b: []const u8, at: usize) u64 {
    return mem.read(u64, b[at..].ptr, .little);
}

// 第 i 个 xmm 在存下来的那一块里的位置
fn xmm(i: usize) usize {
    return os_state_at(.xmm0) + i * 16;
}

// 调用：args 照顺序，一个占一个寄存器（整数的、浮点的各排各的；装不下的上栈）。out 是区（这个文件里都是）
fn run(d: *Debugger, out: mem.Allocator, entry: u64, plan: *const Plan) !Returned {
    if (builtin.arch != "x86_64") return error.unsupported;
    if (d.done or d.pending_exception or d.tid != d.event_tid) return error.bad_state;
    const saved = try os_thread_state(d, out);
    const door = .{ d.door_pc, d.hidden }; // 停在一次内联的门口：跑这一趟会清掉，回来还站在那儿（不然 bt 多出还没进去的一层）
    const live = try os_thread_state(d, out);
    const sysv = builtin.os != .windows;
    const int_regs: []const CallReg = if (sysv) &.{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 } else &.{ .rcx, .rdx, .r8, .r9 };

    // SysV：rsp 底下 128 字节当前的函数还在用（red zone），让开
    var top = if (d.kept != 0) d.kept else get(live, os_state_at(.rsp)) - (if (sysv) 128 as u64 else 0);
    top = (top - plan.scratch.items.len as u64) & ~(15 as u64);
    const scratch = top;
    @allow(.deinit) // 在区里
    var on_stack: RawList(u64) = .{};
    var ints: usize = 0;
    var floats: usize = 0;
    for a, i in plan.args.items, [0..) {
        const bits = if (a.scratch) scratch + a.bits else a.bits;
        if (sysv) {
            if (a.float and floats < 8) {
                put(live, xmm(floats), bits);
                floats += 1;
            } else if (!a.float and ints < int_regs.len) {
                put(live, os_state_at(int_regs[ints]), bits);
                ints += 1;
            } else on_stack.push(out, bits);
        } else if (i < 4) { // Win64：第几个参数就用第几个寄存器，整数的、浮点的共用位置
            put(live, if (a.float) xmm(i) else os_state_at(int_regs[i]), bits);
        } else on_stack.push(out, bits);
    }
    const shadow: usize = if (sysv) 0 else 32; // Win64：给被调用的函数存头四个参数的地方
    top = ((top - (shadow + on_stack.items.len * 8) as u64) & ~(15 as u64)) - 8; // 进函数时 rsp + 8 是 16 的倍数
    const frame = mem.alloc(out, u8, 8 + shadow + on_stack.items.len * 8);
    mem.set(frame, 0);
    put(frame, 0, landing);
    for v, i in on_stack.items, [0..) { put(frame, 8 + shadow + i * 8, v); }
    try os_poke(d, top, frame);
    if (plan.scratch.items.len != 0) (try os_poke(d, scratch, plan.scratch.items));
    put(live, os_state_at(.rsp), top);
    put(live, os_state_at(.rip), entry);
    if (sysv) put(live, os_state_at(.rax), floats as u64); // 给变参函数看的：用了几个浮点寄存器
    os_state_for_call(live);

    // 断点先都拿掉；停在断点上的那个本来就拿掉了，继续时由 at_bp 负责越过、插回
    @allow(.deinit) // 在区里
    var held: RawList(u64) = .{};
    for *b in d.bps.items {
        if (!b.inserted) continue;
        os_remove(d, b);
        held.push(out, b.addr);
    }
    const stopped_at = mem.replace(&d.at_bp, null);
    const tid = d.tid;
    try os_set_thread_state(d, live);
    const ev = d.advance(false) catch |e| {
        if (!d.done) { for *b in d.bps.items { if (held.items.contains(b.addr)) os_insert(d, b) catch {}; } }
        return e;
    };
    if (d.done) return error.process_exited;
    const ours = d.tid == tid;
    d.tid = tid; // 下面读写的都是去调用的那个线程
    const after = try os_thread_state(d, out);
    const back = ours and ev == .exception and get(after, os_state_at(.rip)) == landing;
    try os_set_thread_state(d, saved);
    .{ d.door_pc, d.hidden } = door;
    if (!ours) d.tid = d.event_tid; // 出事的是别的线程：现在看的是它
    for *b in d.bps.items { if (held.items.contains(b.addr)) (try os_insert(d, b)); }
    if (ours) {
        d.pending_exception = false; // 那次出错是我们安排的（或者是被调用的函数自己崩的）：线程已经放回原处，不交给程序
        d.at_bp = stopped_at;
    } else if (stopped_at) |p| {
        // 停的地方换成了别的线程的事：原来那个断点插回去（去调用的线程接着跑时会在它上面再停一次，总比丢了强）
        for *b in d.bps.items { if (b.addr == p and !b.inserted) os_insert(d, b) catch {}; }
    }
    if (!back) return if (ours and ev == .exception) error.call_failed else error.interrupted;
    d.kept = scratch; // 写在这里的返回值，同一个式子里后面还要用
    return .{
        .ints = .{ get(after, os_state_at(.rax)), get(after, os_state_at(.rdx)) },
        .floats = .{ get(after, xmm(0)), get(after, xmm(1)) },
        .scratch
    };
}

// ---------------------------------------------------------------- 写的参数变成寄存器里的东西

// 这个值在内存里的地址；指针的话是它指着的（要结构体、给的是指针）
fn address_of(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, text: []const u8) !u64 {
    var t = trim(text);
    const explicit = t.starts_with("&");
    if (explicit) t = trim(t[1..]);
    const v = try value_at(d, out, vars, t);
    if (v.lost) return error.optimized_out;
    if (!explicit and v.ref.pointee != 0) return v.ref.pointee;
    if (v.address == 0) return error.read_only; // 在寄存器里、优化掉了：没有地址
    return v.address;
}

fn scalar_bits(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, symbols: *Symbols, index: u32, text: []const u8
) !u64 {
    const t = trim(text);
    const ti = try os_type_info(symbols, out, index);
    if (t.starts_with("&")) return address_of(d, out, vars, t);
    if (value_at(d, out, vars, t)) |v| {
        if (v.lost) return error.optimized_out;
        const vt = try os_type_info(v.ref.symbols, out, v.ref.type_index);
        if (ti.kind == .float) { // 变量是浮点的：照它自己的宽度读出来再换；是整数的：换成浮点
            var x: f64 = 0;
            if (vt.kind != .float) x = (v.number ?? return error.unsupported) as f64
            else if (v.address == 0) return encode(d, out, vars, symbols, ti, index, v.text)
            else {
                const b = try os_read(d, out, v.address, vt.size as usize);
                x = if (b.len == 4) #bit_cast(f32, le(b) as u32) as f64 else #bit_cast(f64, le(b));
            }
            return if (ti.size == 4) #bit_cast(u32, x as f32) as u64 else #bit_cast(u64, x);
        }
        if (ti.kind == .pointer and (vt.kind == .aggregate or vt.kind == .array)) {
            // 要指针、给的是结构体、数组本身：传它的地址（?*T 的变量例外，它自己就是那个指针）
            const fs = os_fields(v.ref.symbols, out, v.ref.type_index) catch &.{};
            if (vt.kind == .array or shape_of(v.ref.symbols, out, vt, fs) != .optional_ptr)
                return if (v.address != 0) v.address else error.read_only;
        }
        if (ti.kind == .pointer and vt.kind != .pointer and vt.kind != .aggregate and vt.size != 8)
            return error.unsupported; // 把一个 i32 当地址传多半是少写了 &
        if (v.number) |n| return #bit_cast(u64, n);
        if (v.address != 0 and vt.size == ti.size) return le(try os_read(d, out, v.address, ti.size as usize));
        return error.unsupported;
    } else |_| {}
    if (ti.kind == .aggregate) { // ?*T：null 或者一个地址；packed struct：一个整数
        if (t == "null") return 0;
        return encode(d, out, vars, symbols, .{ .name = "", .size = ti.size, .kind = .unsigned }, index, t);
    }
    return encode(d, out, vars, symbols, ti, index, t);
}

/// "…" 里的字节（认 \n \t \r \0 \\ \" \xNN）接到 into 后面
pub fn unquote(a: mem.Allocator, t: []const u8, into: *RawList(u8)) !void {
    if (t.len < 2 or t[0] != '"' or t[t.len - 1] != '"') return error.bad_state;
    var i: usize = 1;
    while (i < t.len - 1) : (i += 1) {
        if (t[i] != '\\') { into.push(a, t[i]); continue; }
        i += 1;
        if (i >= t.len - 1) return error.bad_state;
        switch (t[i]) {
            'n' => into.push(a, '\n'),
            't' => into.push(a, '\t'),
            'r' => into.push(a, '\r'),
            '0' => into.push(a, 0),
            'x' => {
                if (i + 2 >= t.len - 1) return error.bad_state;
                into.push(a, fmt.parse_int(u8, t[i + 1 .. i + 3], 16) catch return error.bad_state);
                i += 2;
            },
            else => into.push(a, t[i]),
        }
    }
}

// 这种类型的变量能不能当那种类型的参数传：同一种，或者只差参数那边多一个 const（[]Entry 给 []const Entry：两半一样，照搬）
fn fits_as(given: []const u8, wanted: []const u8) bool {
    if (given == wanted) return true;
    const close = wanted.index_of_byte(']') ?? return false;
    if (!wanted.starts_with("[") or given.len <= close or given[0 .. close + 1] != wanted[0 .. close + 1]) return false;
    const rest = wanted[close + 1 ..];
    return rest.starts_with("const ") and rest[6..] == given[close + 1 ..];
}

fn add_arg(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, symbols: *Symbols, plan: *Plan, index: u32,
    text: []const u8
) !void {
    const t = trim(text);
    switch (classify(symbols, out, index)) {
        .none => {},
        .unknown => return error.unsupported,
        .address => plan.args.push(out, .{ .bits = try address_of(d, out, vars, t) }),
        .scalar => |p|
            plan.args.push(out, .{ .bits = try scalar_bits(d, out, vars, symbols, index, t), .float = p.float }),
        .pair => |ps| {
            const ti = try os_type_info(symbols, out, index);
            const fs = try os_fields(symbols, out, index);
            const shape = shape_of(symbols, out, ti, fs);
            if (shape == .slice and t.starts_with("\"")) { // 字符串：字节放到它的栈上，后面补个 0（[:0] 的也能用）
                @allow(.deinit) // 在区里
                var bytes: RawList(u8) = .{};
                try unquote(out, t, &bytes);
                const at = plan.reserve(out, bytes.items.len + 1);
                mem.copy(plan.scratch.items[at as usize ..], bytes.items);
                plan.args.push(out, .{ .bits = at, .scratch = true });
                plan.args.push(out, .{ .bits = bytes.items.len as u64 });
                return;
            }
            if (shape == .optional and t == "null") {
                plan.args.push(out, .{ .bits = 0, .float = ps[0].float });
                plan.args.push(out, .{ .bits = 0 });
                return;
            }
            if (value_at(d, out, vars, t)) |v| { // 同一种类型的变量：照搬它的两半
                if (v.lost) return error.optimized_out;
                const same = fits_as((os_type_info(v.ref.symbols, out, v.ref.type_index) catch ti).name, ti.name);
                if (same and v.address != 0 and v.ref.size == ti.size) {
                    const b = try os_read(d, out, v.address, ti.size as usize);
                    for p in ps {
                        const part = b[p.offset as usize .. (p.offset + p.size) as usize];
                        plan.args.push(out, .{ .bits = le(part), .float = p.float });
                    }
                    return;
                }
            } else |_| {}
            if (shape != .optional and shape != .error_union) return error.unsupported;
            // 写的是里面的值：有值、没出错
            const bits = try scalar_bits(d, out, vars, symbols, fs[0].type_index, t);
            plan.args.push(out, .{ .bits, .float = ps[0].float });
            plan.args.push(out, .{ .bits = if (shape == .optional) 1 else 0 });
        },
    }
}

// ---------------------------------------------------------------- 写法

const Written = struct { callee: []const u8, args: [][]const u8 };

// "名字(参数, …)"：整句就是一次调用才算（n * (a + b)、f(1) + 2 都不是）。最后那对括号里的是参数，按最外层的逗号分，
// 引号、括号里的不算；前面的都是名字（泛型函数的实例名字里自己带括号：twice(i32)(4)）
fn written(out: mem.Allocator, input: []const u8) ?Written {
    const t = trim(input);
    if (t.len < 3 or t[t.len - 1] != ')') return null;
    // 和最后那个 ) 配对的 (
    @allow(.deinit) // 在区里
    var opens: RawList(usize) = .{};
    var open: ?usize = null;
    var quoted = false;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        const c = t[i];
        if (quoted) {
            if (c == '\\') i += 1 else if (c == '"') quoted = false;
        } else if (c == '"') quoted = true
        else if (c == '(' or c == '[') opens.push(out, i)
        else if (c == ')' or c == ']') {
            const at = opens.pop() ?? return null;
            if (i == t.len - 1) open = at;
        }
    }
    const from = open ?? return null;
    if (quoted or opens.items.len != 0 or t[from] != '(') return null;
    const callee = trim(t[0..from]);
    if (callee.len == 0 or callee[0] >= '0' and callee[0] <= '9') return null;
    for c in callee {
        // 名字里能有的：字母数字、下划线、点、下标，泛型实例的括号、逗号、空格、类型里的 * ? 不放进来的是运算符
        const mark = c == '.' or c == '[' or c == ']' or c == '(' or c == ')' or c == ',' or c == ' ';
        if (!word_char(c) and !mark) return null;
    }
    @allow(.deinit) // 在区里
    var args: RawList([]const u8) = .{};
    var depth: usize = 0;
    var start = from + 1;
    i = from + 1;
    while (i < t.len - 1) : (i += 1) {
        const c = t[i];
        if (quoted) {
            if (c == '\\') i += 1 else if (c == '"') quoted = false;
        } else if (c == '"') quoted = true
        else if (c == '(' or c == '[') depth += 1
        else if (c == ')' or c == ']') depth -= 1
        else if (c == ',' and depth == 0) {
            args.push(out, trim(t[start..i]));
            start = i + 1;
        }
    }
    const last = trim(t[start .. t.len - 1]);
    if (last.len != 0 or args.items.len != 0) args.push(out, last);
    return .{ .callee, .args = args.items };
}

/// 程序里没有这个函数（没人调过、没编进去）时调试器自己答得上来的：值.len()（容器、切片、字符串：就是显示出来的 len=），
/// #tag_name(值)（枚举成员、联合现在装的那一种的名字），哈希表.get(键)、哈希表 / 集合.contains(键)（一格一格地找，
/// 同 m[键]）。不是这几种、答不上来是 null
pub fn known_call(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) ?Evaluation {
    const t = trim(input);
    if (t.starts_with("#tag_name(") and t.ends_with(")")) {
        const v = value_at(d, out, vars, trim(t[10 .. t.len - 1])) catch return null;
        if (v.text.len < 2 or v.text[0] != '.') return null; // 枚举是 .名字，联合是 .名字 = …
        var n: usize = 1;
        while (n < v.text.len and v.text[n] != ' ') n += 1;
        return .{ .text = fmt.alloc_print(out, $"\"{v.text[1..n]}\" len={n - 1}"), .type_name = "[]const u8" };
    }
    if (keyed_call(t, ".get(")) |at| {
        if (in_map(d, out, vars, t[0..at], trim(t[at + 5 .. t.len - 1]), false)) |e| return e;
    }
    if (keyed_call(t, ".contains(")) |at| {
        if (in_map(d, out, vars, t[0..at], trim(t[at + 10 .. t.len - 1]), true)) |e| return e;
    }
    if (!t.ends_with(".len()")) return null;
    const v = value_at(d, out, vars, t[0 .. t.len - 6]) catch return null;
    const n = shown_len(v.text) ?? return null;
    return .{ .text = fmt.alloc_print(out, $"{n}"), .type_name = "usize" };
}

// t 是不是 值.方法(一个实参)、整个就是这一次调用（method 是 ".get(" 这样的）：方法名的点在哪；不是是 null
fn keyed_call(t: []const u8, method: []const u8) ?usize {
    const at = t.last_index_of(method) ?? return null;
    // 这个括号要配到最后一个字符：m.get(k).x()、m.get(a) + f(b) 不是
    const close = closing(t, at + method.len - 1) ?? return null;
    return if (close == t.len - 1) at else null;
}

// 哈希表.get(键)（有：值，类型写成 ?V；没有：null）、哈希表 / 集合.contains(键)。base 不是哈希表、集合是 null
fn in_map(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, base: []const u8, key: []const u8, only_has: bool
) ?Evaluation {
    var m = value_at(d, out, vars, base) catch return null;
    const set = is_set(m.ref.symbols, out, m.ref.type_index);
    if (set) m = value_at(d, out, vars, fmt.alloc_print(out, $"{base}.map")) catch return null;
    if (!is_map(m.ref.symbols, out, m.ref.type_index)) return null;
    const want = key_shown(d, out, vars, key) catch return null;
    const has = has_key(d, out, m, want) catch return null;
    if (only_has) return .{ .text = if (has) "true" else "false", .type_name = "bool" };
    if (set) return null;
    if (!has) return .{ .text = "null", .type_name = fmt.alloc_print(out, $"?{value_type(m.type_name)}") };
    const v = map_value(d, out, m, want) catch return null;
    return .{ .text = v.text, .type_name = fmt.alloc_print(out, $"?{v.type_name}"), .local = v };
}

// HashMap(K, V) 这个名字里的 V（最外面那一层的逗号后面）
fn value_type(name: []const u8) []const u8 {
    const open = name.index_of("(") ?? return name;
    var depth: usize = 0;
    var cut: ?usize = null;
    for ch, i in name[open..], [0..) {
        if (ch == '(' or ch == '[' or ch == '{') depth += 1;
        if (ch == ')' or ch == ']' or ch == '}') depth -= 1;
        if (ch == ',' and depth == 1) cut = open + i;
    }
    const at = cut ?? return name;
    return trim(name[at + 1 .. name.len - 1]);
}

// 显示出来的文字里的 len=：容器、切片写在开头（len=3 […]），字符串写在最后（"src" len=3）；指针带着的内容也认
pub fn shown_len(text: []const u8) ?u64 {
    var t = text;
    if (t.index_of(" -> ")) |at| t = t[at + 4 ..];
    var from: usize = 4;
    const leading = t.starts_with("len=");
    if (!leading) from = (t.last_index_of(" len=") ?? return null) + 5;
    var end = from;
    while (end < t.len and t[end] >= '0' and t[end] <= '9') end += 1;
    if (end == from or (!leading and end != t.len)) return null;
    return fmt.parse_int(u64, t[from..end], 10) catch null;
}

// 开头是一次调用、后面还接着 .x、[i]、.y(…)：这次调用写到哪为止（text[0..n]）；不是这样是 null。from：从哪往后找
// （mod.Box(i32).init(4)：Box(i32) 是类型，不是调用，要再往后看）；compared：后面是 ==、!=、is 的也算（拿结果比名字、比文字）
fn leading_call(text: []const u8, from: usize, compared: bool) ?usize {
    var i = if (from == 0 and text.starts_with("#")) 1 else from;
    if (from == 0 and (i >= text.len or !word_char(text[i]) or text[i] >= '0' and text[i] <= '9')) return null;
    while (i < text.len) {
        const c = text[i];
        if (c == '[') {
            i = (closing(text, i) ?? return null) + 1;
            continue;
        }
        if (c == '(') {
            i = (closing(text, i) ?? return null) + 1;
            if (i < text.len and text[i] == '(') continue; // 泛型的实例：twice(i32)(4)
            if (i >= text.len) return null;
            if (text[i] == '[' or (text[i] == '.' and i + 1 < text.len and text[i + 1] != '.')) return i;
            const next = trim(text[i..]);
            return if (compared and (next.starts_with("==") or next.starts_with("!=") or next.starts_with("is "))) i
                else null;
        }
        const after_dot = i != 0 and text[i - 1] == '.' and (c == '!' or c == '*');
        if (!word_char(c) and c != '.' and !after_dot) return null;
        i += 1;
    }
    return null;
}

fn word_char(c: u8) bool {
    return c >= '0' and c <= '9' or c >= 'a' and c <= 'z' or c >= 'A' and c <= 'Z' or c == '_' or c == '$' or c >= 128;
}

/// 没有这个函数、或者这里不去调它（自动算的地方：监视、悬停、断点的条件）
pub fn no_call(out: mem.Allocator, head: []const u8, calls: bool) []const u8 {
    if (!calls)
        return fmt.alloc_print(out, $"'{head}' is a call: watches and conditions don't run the program's functions");
    return fmt.alloc_print(
        out,
        $"no function '{head[0 .. head.index_of("(") ?? head.len]}' (only the ones the program itself uses are in it)"
    );
}

pub const Chain = struct { vars: []const LocalValue, text: []const u8 };

/// 开头的调用（后面还接着往下走的）一次次先算出来，换成一个叫 $n 的局部变量。calls 是 false：只算调试器自己答得上来的
/// （m.get(k).x），被调试程序的函数不调。compared：后面跟着比较的也换（f(x) == .red）
pub fn unchain(
    d: *Debugger, out: mem.Allocator, vars: []const LocalValue, text: []const u8, calls: bool, compared: bool = false
) !Chain {
    var c = Chain{ .vars, .text = trim(text) };
    var from: usize = 0;
    while (leading_call(c.text, from, compared)) |cut| {
        const head = c.text[0..cut];
        const got = result(d, out, c.vars, head, calls) catch |e| {
            if (e != error.not_found and e != error.ambiguous) return e;
            from = cut; // 可能是名字里带括号的（类型的实例）：再往后看；都不是就由后面的人报
            d.why = no_call(out, head, calls);
            continue;
        };
        const local = got.local ?? {
            if (c.text[cut] not in .{ '.', '[' }) return c; // 比较的左边：没有别的可取，照算式算
            d.why = fmt.alloc_print(out, $"'{head}' gives {got.type_name}: there is nothing further in it");
            return error.unsupported;
        };
        // 表.get(键) 自己答的：给的已经是里面的值，写着的 .! 不用再剥一层
        var rest = c.text[cut..];
        const open = got.type_name.starts_with("?") and !local.type_name.starts_with("?");
        if (open and (rest.starts_with(".!") or rest.starts_with(".?"))) rest = rest[2..];
        c = bind(out, c.vars, local, rest);
        from = 0;
    }
    return c;
}

// 算出来的值当一个叫 $n 的局部变量，式子写成 $n 接着 rest
fn bind(out: mem.Allocator, vars: []const LocalValue, value: LocalValue, rest: []const u8) Chain {
    const more = mem.alloc(out, LocalValue, vars.len + 1);
    mem.copy(more, vars);
    const name = fmt.alloc_print(out, $"${more.len}");
    more[vars.len] = .{ ..value, .name };
    return .{ .vars = more, .text = fmt.alloc_print(out, $"{name}{rest}") };
}

// 实参里的调用（f(g(x))、f(g(x).y)）先算好
fn settled(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, args: [][]const u8) ![]const LocalValue {
    var c = Chain{ .vars, .text = "" };
    for *arg in args {
        c = try unchain(d, out, c.vars, arg.*, true);
        if (is_call(out, c.text)) {
            if (call_kept(d, out, c.vars, c.text)) |found| {
                if (found) |v| c = bind(out, c.vars, v.local ?? return error.unsupported, "");
            } else |e| if (e != error.not_found and e != error.ambiguous) return e; // 调试器自己答得上来的（xs.len()）后面照算式算
        }
        arg.* = c.text;
    }
    return c.vars;
}

/// 只查写法的时候（下断点、还没停下）：开头那次调用当一个不知道是什么的名字
pub fn skip_calls(out: mem.Allocator, text: []const u8) []const u8 {
    var rest = trim(text);
    while (leading_call(rest, 0, true)) |cut| rest = fmt.alloc_print(out, $"$0{rest[cut..]}");
    return rest;
}

// 一次调用的结果，放在有地址的地方（要接着取成员、当接收者）
fn result(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, text: []const u8, calls: bool) !Evaluation {
    if (calls) {
        if (call_kept(d, out, vars, text)) |found| {
            if (found) |v| return v;
        } else |e| {
            if (e != error.not_found and e != error.ambiguous) return e;
        }
    }
    return known_call(d, out, vars, text) ?? return error.not_found;
}

/// input 是不是一次调用的写法（不算、不找函数）：下断点条件、悬停这些自动算的地方拿它挡掉
pub fn is_call(out: mem.Allocator, input: []const u8) bool {
    return written(out, input) != null;
}

// ctx：调的是一个 Fn 值（闭包）——它带着的上下文，当第一个参数传
const Target = struct { entry: u64, name: []const u8, self_arg: ?[]const u8 = null, ctx: ?u64 = null };

// callee 是一个 Fn 值（局部的闭包、字段里的回调）：它指的函数和带着的上下文。不是是 null
fn closure(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, callee: []const u8) ?Target {
    const v = value_at(d, out, vars, callee) catch return null;
    if (!v.type_name.starts_with("Fn(")) return null;
    const f = value_at(d, out, vars, fmt.alloc_print(out, $"{callee}.fn")) catch return null;
    const c = value_at(d, out, vars, fmt.alloc_print(out, $"{callee}.ctx")) catch return null;
    const entry = #bit_cast(u64, f.number ?? return null);
    if (entry == 0) return null;
    const at = d.locate(out, entry) ?? return null;
    if (at.func.len == 0) return null;
    return .{ .entry, .name = at.func, .ctx = #bit_cast(u64, c.number ?? 0) };
}

// 找要调的函数：局部的 Fn 值（闭包）；值.方法（名字是 类型名.方法，值当第一个参数）；都不是就整个当函数名。要正好一个
fn target(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, callee: []const u8) !Target {
    if (closure(d, out, vars, callee)) |found| return found;
    @allow(.deinit) // 在区里
    var all: RawList(u64) = .{};
    if (callee.last_index_of(".")) |dot| {
        if (value_at(d, out, vars, callee[0..dot])) |v| {
            var vt = try os_type_info(v.ref.symbols, out, v.ref.type_index);
            while (vt.kind == .pointer and vt.target != 0) vt = try os_type_info(v.ref.symbols, out, vt.target);
            const name = fmt.alloc_print(out, $"{vt.name}{callee[dot..]}");
            d.find_functions(out, name, &all) catch {};
            if (all.items.len == 1) return .{ .entry = all.items[0], .name, .self_arg = callee[0..dot] };
            if (all.items.len > 1) return error.ambiguous;
        } else |_| {}
    }
    try d.find_functions(out, callee, &all);
    if (all.items.len != 1) return error.ambiguous;
    return .{ .entry = all.items[0], .name = callee };
}

/// 算 input 这次调用；不是调用的写法给 null
pub fn call_text(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !?Evaluation {
    return invoke(d, out, vars, input, false);
}

// 同 call_text，结果一定有地址：寄存器里返回的也写到它的栈上
fn call_kept(d: *Debugger, out: mem.Allocator, vars: []const LocalValue, input: []const u8) !?Evaluation {
    return invoke(d, out, vars, input, true);
}

fn invoke(d: *Debugger, out: mem.Allocator, given: []const LocalValue, input: []const u8, keep: bool) !?Evaluation {
    const w = written(out, input) ?? return null;
    const f = try target(d, out, given, w.callee);
    const symbols = d.symbols(f.entry);
    const sig = (try os_signature(symbols, out, f.name, f.entry)) ?? return error.no_symbols;
    if (sig.altered) return error.altered;
    // 闭包的上下文是第一个参数：CodeView 的签名里有它，DWARF 的没有（只有写出来的那几个）——没有的也照样先传它
    const ctx_listed = f.ctx != null and sig.params.len == w.args.len + 1;
    const lead: usize = if (f.self_arg != null or ctx_listed) 1 else 0; // 签名里写出来的参数前面还有一个：接收者、闭包的上下文
    if (w.args.len + lead != sig.params.len) return error.wrong_count;
    const vars = try settled(d, out, given, w.args); // 函数对得上了才去算实参：算它们会真的跑程序

    @allow(.deinit) // 在区里
    var plan = Plan{};
    const ret: Pass = if (sig.ret) |r| classify(symbols, out, r) else .none;
    const rt: ?TypeInfo = if (sig.ret) |r| try os_type_info(symbols, out, r) else null;
    var into: u64 = 0; // 返回值写进内存的：留的那一块里的偏移
    switch (ret) {
        .unknown => return error.unsupported,
        .address => {
            into = plan.reserve(out, rt.!.size as usize);
            plan.args.push(out, .{ .bits = into, .scratch = true });
        },
        else => {},
    }
    if (f.ctx) |ctx| plan.args.push(out, .{ .bits = ctx }); // 闭包的上下文：一个指针，原样传
    for index, i in sig.params, [0..) {
        if (i == 0 and ctx_listed) continue;
        const text = if (lead == 1) (if (i == 0) f.self_arg.! else w.args[i - 1]) else w.args[i];
        try add_arg(d, out, vars, symbols, &plan, index, text);
    }
    const got = try run(d, out, f.entry, &plan);

    const ti = rt ?? return .{ .text = "void", .type_name = "void" };
    const index = sig.ret.!;
    if (ret == .none or ret == .unknown) return .{ .text = "void", .type_name = "void" };
    var at = got.scratch + into; // 返回值在内存里的哪
    const bytes = joined(out, ti, ret, got);
    if (ret != .address and keep) { // 放到它的栈上，再从那里读：有了地址，成员、元素、接收者都好取
        d.kept = (d.kept - bytes.len as u64) & ~(15 as u64);
        try os_poke(d, d.kept, bytes);
        at = d.kept;
    }
    // 数、指针照寄存器里的读；?*T、!void、packed struct、成对的在调试信息里是结构体：照拼回去的字节读
    const v = if (ret == .address or keep) read_value(d, symbols, out, "", false, at, ti, index)
        else if (ti.kind == .aggregate) loose_value(d, symbols, out, "", false, ti, index, bytes)
        else register_value(d, symbols, out, "", false, ti, index, le(bytes));
    return .{ .text = v.text, .type_name = v.type_name, .local = v };
}

// 寄存器里返回的：整数的依次在 rax、rdx，浮点的在 xmm0；照类型在内存里的样子拼回去
fn joined(out: mem.Allocator, ti: TypeInfo, ret: Pass, got: Returned) []u8 {
    const b = mem.alloc(out, u8, ti.size as usize);
    mem.set(b, 0);
    const ps: []const Part = switch (ret) {
        .scalar => |p| mem.dupe(out, Part, &.{p}),
        .pair => |*two| two,
        else => &.{},
    };
    var ints: usize = 0;
    var floats: usize = 0;
    for p in ps {
        const bits = if (p.float) got.floats[floats] else got.ints[ints];
        if (p.float) floats += 1 else ints += 1;
        for k in [0 .. p.size as usize) { b[p.offset as usize + k] = #trunc(u8, bits >> #trunc(u6, k * 8)); }
    }
    return b;
}

/// 调不了的时候给人看的话
pub fn call_problem(e: anyerror) []const u8 {
    if (e == error.not_found)
        return "no such function or variable (only the functions the program itself uses are in it)";
    if (e == error.ambiguous)
        return "more than one function has this name: write the full name (module.Type.method), or the instance of a generic one: twice(i32)(4)";
    if (e == error.no_symbols) return "this function has no debug info: its parameters aren't known";
    if (e == error.wrong_count) return "wrong number of arguments";
    if (e == error.altered)
        return "the optimizer changed this function's parameters (dropped or replaced some): it can't be called from here; use a debug build";
    if (e == error.unsupported)
        return "can't pass this value as that parameter, or the function takes / returns a type the debugger can't (interface values, 128-bit integers, f16 / f80 / f128)";
    if (e == error.read_only) return "this value has no address (it's in a register): can't pass it by address";
    if (e == error.optimized_out) return "a variable in the arguments was optimized out here";
    if (e == error.access_denied) return "can't write to the thread's stack";
    if (e == error.out_of_range) return "the value doesn't fit in the parameter's type";
    if (e == error.bad_state)
        return "can't call now: the program isn't stopped on this thread, or it's stopped at an exception";
    if (e == error.call_failed) return "the function crashed; the thread was put back where it was";
    if (e == error.interrupted) return "the call was interrupted by another event; the thread was put back";
    if (e == error.process_exited) return "the program exited during the call";
    return "invalid call (write name(arg, …): numbers, variables, &variable, .member, \"text\", true / false / null)";
}

// ---------------------------------------------------------------- 测试

// 下面的测试启动测试程序自己，停在 callee_stop 里，从调试器调这些函数
test const CallPoint = struct {
    x: i32,
    y: i32,
    z: i64 = 0,

    @inline(.never)
    fn sum(self: *const CallPoint) i64 {
        return self.x as i64 + self.y as i64 + self.z;
    }

    @inline(.never)
    fn moved(self: CallPoint, dx: i32) CallPoint {
        return .{ .x = self.x + dx, .y = self.y, .z = self.z };
    }
};

test const CallColor = enum { red, green, blue };

@inline(.never)
test fn callee_add(a: i32, b: i32) i32 {
    return #black_box(a) + b;
}

@inline(.never)
test fn callee_scale(x: f64, k: f32) f64 {
    return #black_box(x) * k as f64;
}

@inline(.never)
test fn callee_len(s: []const u8) usize {
    return #black_box(s).len;
}

@inline(.never)
test fn callee_tail(s: []const u8, n: usize) []const u8 {
    return #black_box(s)[s.len - n ..];
}

@inline(.never)
test fn callee_point(x: i32, y: i32) CallPoint {
    return .{ .x = #black_box(x), .y, .z = 100 };
}

@inline(.never)
test fn callee_find(xs: []const i32, want: i32) ?usize {
    for x, i in #black_box(xs), [0..) { if (x == want) return i; }
    return null;
}

@inline(.never)
test fn callee_check(n: i32) !i32 {
    if (#black_box(n) < 0) return error.out_of_range;
    return n * 2;
}

@inline(.never)
test fn callee_many(a: i64, b: i64, c: i64, d: i64, e: i64, f: i64, g: i64, h: f64, i: i64) i64 {
    return #black_box(a) + b * 10 + c * 100 + d * 1000 + e * 10000 + f * 100000 + g * 1000000 + (h as i64) * 10000000
        + i * 100000000;
}

@inline(.never)
test fn callee_next(c: CallColor, wrap: bool, step: ?i32) CallColor {
    const from = #black_box(c);
    const n = ((from as u8) as i32 + (step ?? 1)) as u32;
    const m = if (wrap) n % 3 else #min(n, 2);
    return if (m == 0) .red else if (m == 1) .green else .blue;
}

// spare 没用：优化档会把这个参数去掉，照原来的类型摆参数就错位了（这个函数碰巧不受影响：a 还在第一个）
@inline(.never)
test fn callee_spare(a: i32, spare: i32) i32 {
    _ = spare;
    return #black_box(a) * 2;
}

@inline(.never)
test fn callee_bump(p: *i32) void {
    #black_box(p).* += 1;
}

@inline(.never)
test fn callee_crash(p: *volatile i32) i32 {
    return #black_box(p).*;
}

// 读一遍 p 指着的：变量的地址交出去过，优化档下它也留在内存里（调试器里看得见）
@inline(.never)
test fn kept(p: *const $T) T {
    return #black_box(p).*;
}

@inline(.never)
test fn callee_stop(pt: *const CallPoint, xs: []const i32, n: i32, half: f64) i64 {
    var total: i32 = kept(&n);
    callee_bump(&total); // 测试停在这次调用里、跑出来：这时四个参数都已经放进各自的地方
    return kept(&pt)
        .sum() + kept(&xs).len as i64 + kept(&total) as i64 + kept(&half) as i64 + kept(&n) as i64 - n as i64;
}

// 编译器看不穿的值。目标函数在程序里只有下面这一处调用，参数写死的话优化档会把它们按这一处改掉
// （参数换成常数，函数体只剩 return 3），从调试器给别的参数调出来的就不对了
@inline(.never)
test fn any(x: $T) T {
    return kept(&x);
}

test "调用的目标 callee fixture" {
    const pt = callee_point(any(3 as i32), any(4 as i32));
    const xs = [_]i32{ 5, 6, 7 };
    const text: []const u8 = "abc";
    try #expect(callee_stop(any(&pt), any(xs[0..]), any(20 as i32), any(2.5 as f64)) == 107 + 3 + 21 + 2);
    // 别的也都留在程序里
    try #expect(callee_add(any(1 as i32), any(2 as i32)) == 3 and callee_scale(any(1.5 as f64), any(2 as f32)) == 3);
    try #expect(callee_len(any(text)) == 3 and callee_tail(any(text), any(1 as usize)) == "c");
    try #expect(callee_find(any(xs[0..]), any(7 as i32)) == 2 and (try callee_check(any(2 as i32))) == 4);
    const k = any(1 as i64);
    try #expect(callee_many(k, k * 2, k * 3, k * 4, k * 5, k * 6, k * 7, any(8 as f64), k * 9) == 987654321);
    try #expect(any(pt).moved(any(1 as i32)).x == 4);
    try #expect(callee_next(any(CallColor.red), any(true), any(null as ?i32)) == .green);
    try #expect(callee_spare(any(4 as i32), any(0 as i32)) == 8);
    var one: i32 = 1;
    try #expect(callee_crash(any(&one)) == 1);
}

test fn called(d: *Debugger, a: mem.Allocator, vars: []const LocalValue, text: []const u8, want: []const u8) !void {
    const v = (try call_text(d, a, vars, text)) ?? return error.not_a_call;
    if (v.text != want) {
        io.println($"{text}: got {v.text} ({v.type_name}), want {want}");
        return error.wrong_value;
    }
}

test "调试器：停着的时候调用程序里的函数，参数、返回值照各自的传法，调完线程原样（Windows、Linux）" {
    if (posix.darwin or builtin.arch != "x86_64") return;
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    var d = try launch(a, (try io.process.exe_path(a)).!, "callee fixture");
    defer d.deinit();
    const at = try d.break_function("callee_bump");
    try #expect((try d.resume()) == .breakpoint);
    d.clear_break(at);
    _ = try d.step_out();
    try #expect(d.location(a).!.func.contains("callee_stop"));
    const vars = try d.locals(a);
    const before = try d.backtrace(a, 8);

    try called(&d, a, vars, "callee_add(1, 2)", "3");
    try called(&d, a, vars, "callee_add(n, -4 * 2)", "12"); // 变量、算式
    try called(&d, a, vars, "callee_scale(1.5, 2)", "3"); // f64、f32
    try called(&d, a, vars, "callee_scale(1.25, n)", "25"); // 整数的变量当浮点
    for v in vars { // 浮点的变量（优化档下它在寄存器里、这时已经没有了：那就说得出来）
        if (v.name != "half") continue;
        if (v.lost) (try #expect_error(error.optimized_out, call_text(&d, a, vars, "callee_scale(half, 2)")))
        else (try called(&d, a, vars, "callee_scale(half, 2)", "5"));
    }
    try called(&d, a, vars, "callee_len(\"h\\x41llo, (\\\"x\\\")\\n\")", "13"); // 字符串：放到它的栈上
    try called(&d, a, vars, "callee_tail(\"hello\", 3)", "\"llo\" len=3"); // 成对返回的切片
    try called(&d, a, vars, "callee_find(xs, 7)", "2"); // 切片的变量；?usize 有值
    try called(&d, a, vars, "callee_find(xs, 9)", "null");
    try called(&d, a, vars, "callee_check(21)", "42"); // !i32
    try called(&d, a, vars, "callee_check(-1)", "error.out_of_range");
    try called(&d, a, vars, "callee_many(1, 2, 3, 4, 5, 6, 7, 8, 9)", "987654321"); // 寄存器装不下的上栈
    try called(&d, a, vars, "callee_next(.green, true, null)", ".blue"); // 枚举、布尔、?i32
    try called(&d, a, vars, "callee_next(.green, false, 5)", ".blue");
    try called(&d, a, vars, "callee_next(.blue, true, 2)", ".green");
    try called(&d, a, vars, "pt.sum()", "107"); // 方法：值当第一个参数
    try called(&d, a, vars, "CallPoint.sum(pt)", "107");
    const made = (try call_text(&d, a, vars, "callee_point(8, 9)")).!; // 结构体：写进留给它的地方
    try #expect(made.type_name.ends_with("CallPoint"));
    try #expect(made.text.contains("8") and made.text.contains("9") and made.text.contains("100"));
    const moved = (try call_text(&d, a, vars, "pt.moved(10)")).!; // 结构体传地址、返回结构体
    try #expect(moved.text.contains("13") and moved.text.contains("4") and moved.text.contains("100"));

    // 调用的结果接着往下走：结构体的成员、方法，切片的元素，可空里的值；和名字比
    const shown: Fn([]const u8, []const u8) !void = |text, want| => {
        const v = d.typed(a, vars, text) catch |e| {
            io.println($"{text}: {d.problem(a, text, e)}, want {want}");
            return e;
        };
        if (v.text != want) {
            io.println($"{text}: got {v.text} ({v.type_name}), want {want}");
            return error.wrong_value;
        }
    };
    try shown("callee_point(8, 9).x", "8");
    try shown("callee_point(8, 9).sum()", "117");
    try shown("pt.moved(10).moved(1).sum()", "118");
    try shown("callee_point(8, 9).moved(1).x + callee_point(1, 2).y * 10", "29");
    try shown("callee_tail(\"hello\", 3)[1]", "108");
    try shown("callee_len(callee_tail(\"hello\", 3)) - 1", "2");
    try shown("callee_find(xs, 7).!", "2");
    try shown("callee_next(.green, true, null) == .blue", "true");
    try shown("callee_check(-1) is error.out_of_range", "true");
    try shown("xs[n - 20 .. xs.len - 1]", "[5, 6]");
    // 不行的：说得出是哪一步
    const refused: Fn([]const u8, []const u8, bool) !void = |text, want, calls| => {
        if (if (calls) d.typed(a, vars, text) else d.expression(a, vars, text)) |v| {
            io.println($"{text}: got {v.text}");
            return error.wrong_value;
        } else |e| if (!d.problem(a, text, e).contains(want)) {
            io.println($"{text}: {d.problem(a, text, e)}, want {want}");
            return error.wrong_value;
        };
    };
    try refused("pt.nope", "has no field 'nope'; it has x, y, z", true);
    try refused("n + nosuch", "no variable 'nosuch' here", true);
    try refused("xs[7]", "[7] is past the end: it has 3", true);
    try refused("xs[1..9]", "[1..9] is outside: it has 3", true);
    try refused("callee_point(8, 9).w", "has no field 'w'", true);
    try refused("callee_find(xs, 9).!", "it's null", true);
    try refused("no_such_function(1).x", "no function 'no_such_function'", true);
    try refused("callee_point(8, 9).x", "is a call", false);

    // 不是调用的写法：不管
    try #expect((try call_text(&d, a, vars, "n * (2 + 1)")) == null);
    try #expect((try call_text(&d, a, vars, "pt.x")) == null);
    try #expect(!is_call(a, "f(1) + 2")
        and is_call(a, " f ( ) ")
        and !is_call(a, "(a + b) * (c)")
        and !is_call(a, "(x)"));
    try #expect(written(a, "twice(i32)(4, \"a,)\", g(1, 2))").!.callee == "twice(i32)");
    try #expect(written(a, "twice(i32)(4, \"a,)\", g(1, 2))").!.args.len == 3);
    try #expect(written(a, "xs[0].sum()").!.args.len == 0);
    // 调不了的：说得出为什么，线程不动
    try #expect_error(error.wrong_count, call_text(&d, a, vars, "callee_add(1)"));
    try #expect_error(error.not_found, call_text(&d, a, vars, "no_such_function(1)"));
    try #expect_error(error.out_of_range, call_text(&d, a, vars, "callee_add(1, 99999999999)"));
    // 优化改过参数的函数：调试信息里有标记的（DWARF）认得出、不调；没改过的（开发档）照常
    if (call_text(&d, a, vars, "callee_spare(4, 0)")) |v| (try #expect(v.!.text == "8"))
    else |e| (try #expect(e == error.altered and builtin.os != .windows));
    // 函数自己崩了：放回去，还能接着调、接着跑
    try #expect_error(error.call_failed, call_text(&d, a, vars, "callee_crash(null)"));
    try called(&d, a, vars, "callee_add(40, 2)", "42");

    // 线程原样：栈一样，变量没变（改内存的函数除外：callee_bump 真的把它加了一）
    const after = try d.backtrace(a, 8);
    try #expect(after.len == before.len);
    for x, y in before, after { try #expect(x == y); }
    for v, w in vars, try d.locals(a) { try #expect(v.text == w.text); }
    // 接着跑：程序照常做完（测试通过，退出码 0）
    switch (try d.resume()) {
        .exited => |code| try #expect(code == 0),
        else => return error.unexpected_event,
    }
}
