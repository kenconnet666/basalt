// x86-64 整数类的参数分配与帧槽搬运。限定为 schema 能描述的自然对齐整数、结构体和联合。
// Windows 的间接参数占一个普通参数位置。SysV 的内存参数不消耗寄存器。
import ..platform;
import .schema;
import .x64.{Bytes, Error, Local, Call, max_stack};

const rax: u8 = 0;
const rdx: u8 = 2;
const rsp: u8 = 4;
const rbp: u8 = 5;
const r10: u8 = 10;
const r11: u8 = 11;

pub const Place = struct {
    first: ?u8 = null,
    second: ?u8 = null,
    stack: u32 = 0, // 相对 call 之前的 rsp，进入函数后相对 rbp 再加 16
    indirect: bool = false,
    size: u32,
};

pub const Cursor = struct {
    windows: bool,
    used: usize = 0,
    stack: u32,
    hidden: ?u8,

    pub fn init(windows: bool, result_size: u32) Cursor {
        const indirect = if (windows) !platform.win64_direct_record(result_size) else result_size > 16;
        return .{ .windows, .used = if (indirect) 1 else 0, .stack = if (windows) 32 else 0, .hidden = if (indirect) (if (windows) 1 else 7) else null };
    }

    pub fn next(self: *Cursor, size: u32) Place {
        const win = [_]u8{ 1, 2, 8, 9 };
        const sysv = [_]u8{ 7, 6, 2, 1, 8, 9 };
        const regs = if (self.windows) win[0..] else sysv[0..];
        const indirect = self.windows and !platform.win64_direct_record(size);
        const words: u32 = if (indirect) 1 else (size + 7) / 8;
        // SysV 若只剩一个寄存器而参数要两个，整个参数转栈，剩余寄存器留给后续参数。
        if (words <= 2 and self.used + words <= regs.len) {
            const start = self.used;
            self.used += words;
            return .{ .size, .indirect, .first = regs[start], .second = if (words == 2) regs[start + 1] else null };
        }
        const offset = self.stack;
        self.stack += words * 8;
        return .{ .size, .indirect, .stack = offset };
    }
};

fn displacement(out: *Bytes, reg: u8, base: u8, offset: i32) Error!void {
    const short = offset >= -128 and offset <= 127;
    const mode: u8 = if (short) 0x40 else 0x80;
    try out.byte(mode | ((reg & 7) << 3) | (base & 7));
    if ((base & 7) == rsp) (try out.byte(0x24)); // rsp 要 SIB
    if (short) (try out.byte(#trunc(u8, offset))) else try out.dword(#bit_cast(u32, offset));
}

fn prefix(out: *Bytes, reg: u8, base: u8, wide: bool, force: bool) Error!void {
    const rex: u8 = 0x40 | (if (wide) 8 else 0) | (if (reg >= 8) 4 else 0) | (if (base >= 8) 1 else 0);
    if (rex != 0x40 or force) (try out.byte(rex));
}

// 读到整数寄存器，窄值按调用约定扩展。写入 eax 等 32 位寄存器时高位自动清零。
pub fn load(out: *Bytes, reg: u8, base: u8, offset: i32, width: u32, signed: bool) Error!void {
    try prefix(out, reg, base, width == 8 or signed, false);
    switch (width) {
        1 => try out.add(&.{ 0x0f, if (signed) 0xbe else 0xb6 }),
        2 => try out.add(&.{ 0x0f, if (signed) 0xbf else 0xb7 }),
        4 => try out.byte(if (signed) 0x63 else 0x8b),
        8 => try out.byte(0x8b),
        else => return error.invalid_object,
    }
    try displacement(out, reg, base, offset);
}

pub fn store(out: *Bytes, reg: u8, base: u8, offset: i32, width: u32) Error!void {
    if (width == 2) (try out.byte(0x66));
    try prefix(out, reg, base, width == 8, width == 1 and reg >= 4);
    try out.byte(if (width == 1) 0x88 else 0x89);
    try displacement(out, reg, base, offset);
}

fn address(out: *Bytes, reg: u8, base: u8, offset: i32) Error!void {
    try prefix(out, reg, base, true, false);
    try out.byte(0x8d);
    try displacement(out, reg, base, offset);
}

fn chunk(left: u32) u32 {
    return if (left >= 8) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
}

// mov reg, [base + r10 + offset] 或反方向。REX.X 固定选 r10，SIB 的倍率为 1。
fn indexed(out: *Bytes, write: bool, reg: u8, base: u8, offset: i32) Error!void {
    const rex: u8 = 0x4a | (if (reg >= 8) 4 else 0) | (if (base >= 8) 1 else 0);
    try out.add(&.{ rex, if (write) 0x89 else 0x8b, 0x84 | ((reg & 7) << 3), 0x10 | (base & 7) });
    try out.dword(#bit_cast(u32, offset));
}

// ABI 的源和目标互不重叠。大块按八字节倒序循环，剩余尾部与小对象一样只读写实际字节。
fn copy(out: *Bytes, to: u8, dest: i32, from: u8, src: i32, size: u32) Error!void {
    var i: u32 = 0;
    if (size >= 64) {
        // 隐藏返回地址在 rax，栈上传入的间接指针在 r11。只用空闲的那一个搬数据。
        const tmp = if (to == rax or from == rax) r11 else rax;
        i = size & 0xfffffff8;
        try out.add(&.{ 0x41, 0xba }); // mov r10d, i
        try out.dword(i);
        const loop = out.pos();
        try out.add(&.{ 0x49, 0x83, 0xea, 8 }); // sub r10, 8，随后的 mov 保留零标志
        try indexed(out, false, tmp, from, src);
        try indexed(out, true, tmp, to, dest);
        try out.jne_back(loop);
    }
    while (i < size) {
        const width = chunk(size - i);
        try load(out, r10, from, src + i as i32, width, false);
        try store(out, r10, to, dest + i as i32, width);
        i += width;
    }
}

// 进入内联调用时把实参放进自己的帧槽，返回时把结果送回调用方。两端都已分配。
pub fn move_local(out: *Bytes, types: []const schema.Layout, dst: Local, src: Local) Error!void {
    const size = (try dst.storage(types)).bytes;
    if ((try src.storage(types)).bytes != size or #max(dst.slot, src.slot) - #min(dst.slot, src.slot) < size) return error.invalid_object;
    try copy(out, rbp, -(dst.slot as i32), rbp, -(src.slot as i32), size);
}

fn shift(out: *Bytes, reg: u8, left: bool, n: u32) Error!void {
    try prefix(out, 0, reg, true, false);
    try out.add(&.{ 0xc1, (if (left) 0xe0 else 0xe8) | (reg & 7), (n * 8) as u8 });
}

// 从一个最多 8 字节的参数块写入帧。寄存器已经消费，可以右移取出剩下的字节。
fn unpack(out: *Bytes, reg: u8, dest: i32, size: u32) Error!void {
    var i: u32 = 0;
    while (i < size) {
        const width = chunk(size - i);
        try store(out, reg, rbp, dest + i as i32, width);
        i += width;
        if (i < size) (try shift(out, reg, false, width));
    }
}

// 3、5、6、7 字节的块从高位开始拼，不能为凑满寄存器越界读取。
fn pack(out: *Bytes, reg: u8, src: i32, size: u32, signed: bool) Error!void {
    var left = size;
    var first = true;
    while (left != 0) {
        const width = left & ((0 as u32) -% left);
        left -= width;
        if (first) {
            try load(out, reg, rbp, src + left as i32, width, signed);
            first = false;
        } else {
            try shift(out, reg, true, width);
            try load(out, r10, rbp, src + left as i32, width, false);
            try prefix(out, r10, reg, true, false);
            try out.add(&.{ 0x09, 0xc0 | ((r10 & 7) << 3) | (reg & 7) });
        }
    }
}

pub fn save_hidden(out: *Bytes, reg: u8, slot: u32) Error!void {
    try store(out, reg, rbp, -(slot as i32), 8);
}

pub fn receive(out: *Bytes, place: Place, slot: u32) Error!void {
    const dest = -(slot as i32);
    const incoming = 16 + place.stack as i32;
    if (place.indirect) {
        if (place.first == null) (try load(out, r11, rbp, incoming, 8, false));
        try copy(out, rbp, dest, place.first orelse r11, 0, place.size);
    } else if (place.first) |reg| {
        try unpack(out, reg, dest, #min(8, place.size));
        if (place.second) |high| (try unpack(out, high, dest + 8, place.size - 8));
    } else {
        try copy(out, rbp, dest, rbp, incoming, place.size);
    }
}

// 被调用方返回聚合。间接返回还要把调用者提供的地址送回 rax。
pub fn send_result(out: *Bytes, slot: u32, size: u32, hidden_slot: ?u32) Error!void {
    const src = -(slot as i32);
    if (hidden_slot) |hidden| {
        try load(out, rax, rbp, -(hidden as i32), 8, false);
        try copy(out, rax, 0, rbp, src, size);
    } else {
        try pack(out, rax, src, #min(size, 8), false);
        if (size > 8) (try pack(out, rdx, src + 8, size - 8, false));
    }
}

// 把帧槽中的实参交给外部 C 函数。返回的 Call 和正文一起传给 Function，
// 多个调用复用最大的一块传出区。所有实参都已求值，不会在摆放参数期间调用其他函数。
pub fn invoke(out: *Bytes, windows: bool, types: []const schema.Layout, symbol: u32, args: []const Local, result: Local) Error!Call {
    const size = try result.storage(types);
    var top = result.slot;
    var cursor = Cursor.init(windows, size.bytes);
    // 第一遍算完整个栈参数区。Win64 的每一份间接实参副本必须单独 16 字节对齐。
    for v in args {
        top = #max(top, v.slot);
        _ = cursor.next((try v.storage(types)).bytes);
        if (cursor.stack > max_stack) return error.invalid_object;
    }
    var space = cursor.stack;
    cursor = Cursor.init(windows, size.bytes);
    if (cursor.hidden) |reg| (try address(out, reg, rbp, -(result.slot as i32)));
    for v in args {
        const part = cursor.next((try v.storage(types)).bytes);
        const src = -(v.slot as i32);
        if (part.indirect) {
            space = (space + 15) & 0xfffffff0;
            if (space + part.size > max_stack) return error.invalid_object;
            try copy(out, rsp, space as i32, rbp, src, part.size);
            try address(out, part.first orelse r11, rsp, space as i32);
            if (part.first == null) (try store(out, r11, rsp, part.stack as i32, 8));
            space += part.size;
        } else if (part.first) |reg| {
            const signed = !windows and v.ty != .composite and part.size < 4 and v.ty.signed();
            try pack(out, reg, src, #min(part.size, 8), signed);
            if (part.second) |high| (try pack(out, high, src + 8, part.size - 8, false));
        } else {
            try copy(out, rsp, part.stack as i32, rbp, src, part.size);
        }
    }
    const offset = out.pos();
    try out.add(&.{ 0xe8, 0, 0, 0, 0 });
    if (cursor.hidden == null) {
        const dest = -(result.slot as i32);
        try unpack(out, rax, dest, #min(8, size.bytes));
        if (size.bytes > 8) (try unpack(out, rdx, dest + 8, size.bytes - 8));
    }
    return .{ .offset, .symbol, .stack = space, .top };
}

test "目标文件写出：间接返回、寄存器不足与整块转栈" {
    var win = Cursor.init(true, 7);
    try #expect(win.hidden.! == 1);
    try #expect(win.next(8).first.! == rdx);
    try #expect(win.next(12).indirect);
    try #expect(win.next(4).first.! == 9);
    const last = win.next(16);
    try #expect(last.indirect and last.first == null and last.stack == 32 and win.stack == 40);

    var sysv = Cursor.init(false, 16);
    try #expect(sysv.hidden == null);
    for _ in [0..5) { (try #expect(sysv.next(8).first != null)); }
    const pair = sysv.next(16);
    try #expect(pair.first == null and !pair.indirect and pair.stack == 0);
    try #expect(sysv.next(8).first.! == 9 and sysv.stack == 16);
    sysv = Cursor.init(false, 17);
    try #expect(sysv.hidden.! == 7);
    try #expect(sysv.next(17).first == null and sysv.stack == 24);
    const split = sysv.next(9);
    try #expect(split.first.! == 6 and split.second.! == rdx);
}
