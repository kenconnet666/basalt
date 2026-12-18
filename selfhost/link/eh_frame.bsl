// 链接器里的 .eh_frame：各目标文件的 .eh_frame 接在一起（去掉末尾的结束记录——自己的后端的目标文件每个都写了一个，
// 接在中间展开器读到它就停了），再照它生成 .eh_frame_hdr（按函数起点排好的表，panic 的栈回溯、调试器二分查找 FDE；
// 格式同 LSB 的 Exception Frames 一节、lld 的 EhFrameHeader）。
import std.core.mem;

// 有内容的那一段有多长：读到长度是 0 的记录（结束记录）为止；64 位长度的记录不认（null）
pub fn content_size(data: []const u8) ?usize {
    var at: usize = 0;
    while (at + 4 <= data.len) {
        const len = mem.read(u32, data.ptr + at, .little);
        if (len == 0) return at;
        if (len == 0xffffffff or at + 4 + len > data.len) return null;
        at += 4 + len;
    }
    return at;
}

// FDE 有几个（.eh_frame_hdr 的表的大小）
pub fn count_fdes(data: []const u8) u32 {
    var n: u32 = 0;
    var at: usize = 0;
    while (at + 8 <= data.len) {
        const len = mem.read(u32, data.ptr + at, .little);
        if (len == 0 or len == 0xffffffff) break;
        if (mem.read(u32, data.ptr + at + 4, .little) != 0) n += 1;
        at += 4 + len;
    }
    return n;
}

pub fn hdr_size(fdes: u32) usize {
    return 12 + 8 * (fdes as usize);
}

const Entry = struct { pc: u64, fde: u64 };

// 写 .eh_frame_hdr：版本 1、.eh_frame 的地址（pcrel | sdata4）、FDE 个数（udata4）、表（datarel | sdata4：都相对 .eh_frame_hdr 自己）。
// frame 是已经重定位好的整个 .eh_frame，frame_va / hdr_va 是两节的地址；out 是 .eh_frame_hdr 在输出文件里的那一段
pub fn write_hdr(arena: *mem.Arena, frame: []const u8, frame_va: u64, hdr_va: u64, out: []u8) !void {
    var entries = arena.list(Entry);
    var cies = arena.list(Cie);
    var at: usize = 0;
    while (at + 8 <= frame.len) {
        const len = mem.read(u32, frame.ptr + at, .little) as usize;
        if (len == 0) break;
        if (len == 0xffffffff) return error.unsupported;
        const id = mem.read(u32, frame.ptr + at + 4, .little) as usize;
        if (id == 0) {
            cies.push(.{ .at, .enc = try fde_encoding(frame[at + 8 .. at + 4 + len]) });
        } else {
            const cie_at = at + 4 - id;
            var enc: ?u8 = null;
            for c in cies.items() {
                if (c.at == cie_at) enc = c.enc;
            }
            const e = enc ?? return error.unsupported;
            const field = at + 8;
            const pc = try decode(frame, field, e, frame_va + field as u64);
            entries.push(.{ .pc, .fde = frame_va + at as u64 });
        }
        at += 4 + len;
    }
    entries.items().sort_by(|x, y| => x.pc < y.pc);
    out[0] = 1; // 版本
    out[1] = 0x1b; // eh_frame_ptr：pcrel | sdata4
    out[2] = 0x03; // fde_count：udata4
    out[3] = 0x3b; // 表：datarel | sdata4
    mem.write(i32, out.ptr + 4, #trunc(i32, #bit_cast(i64, frame_va -% (hdr_va + 4))), .little);
    mem.write(u32, out.ptr + 8, entries.len() as u32, .little);
    for e, i in entries.items(), [0..) {
        mem.write(i32, out.ptr + 12 + 8 * i, #trunc(i32, #bit_cast(i64, e.pc -% hdr_va)), .little);
        mem.write(i32, out.ptr + 16 + 8 * i, #trunc(i32, #bit_cast(i64, e.fde -% hdr_va)), .little);
    }
}

const Cie = struct { at: usize, enc: u8 };

// CIE 里 FDE 的地址怎么写（增强串里的 'R'；没有时是绝对地址）
fn fde_encoding(body: []const u8) !u8 {
    if (body.len < 2) return error.unsupported;
    const version = body[0];
    var at: usize = 1;
    const aug_start = at;
    while (at < body.len and body[at] != 0) at += 1;
    const aug = body[aug_start..at];
    at += 1;
    _ = try uleb(body, &at); // 代码对齐
    _ = try uleb(body, &at); // 数据对齐（sleb，长度一样）
    if (version == 1) at += 1 else _ = try uleb(body, &at); // 返回地址的寄存器
    if (aug.len == 0 or aug[0] != 'z') return 0x00;
    _ = try uleb(body, &at); // 增强数据的长度
    for ch in aug[1..] {
        switch (ch) {
            'R' => {
                if (at >= body.len) return error.unsupported;
                return body[at];
            },
            'P' => { // 个人函数：编码 + 那个编码的值
                if (at >= body.len) return error.unsupported;
                const pe = body[at];
                at += 1 + (try value_size(body, at + 1, pe));
            },
            'L' => at += 1,
            'S', 'B' => {},
            else => return error.unsupported,
        }
    }
    return 0x00;
}

fn value_size(data: []const u8, at: usize, enc: u8) !usize {
    return switch (enc & 0x0f) {
        0x00, 0x04, 0x0c => 8,
        0x02, 0x0a => 2,
        0x03, 0x0b => 4,
        0x01, 0x09 => {
            var p = at;
            _ = try uleb(data, &p);
            return p - at;
        },
        else => error.unsupported,
    };
}

// 按编码读一个地址（只认绝对的和 pcrel 的，链接器写的 FDE 就这两种）
fn decode(data: []const u8, at: usize, enc: u8, field_va: u64) !u64 {
    if (enc & 0x80 != 0) return error.unsupported; // 间接
    var v: u64 = 0;
    switch (enc & 0x0f) {
        0x00, 0x04 => v = mem.read(u64, data.ptr + at, .little),
        0x03 => v = mem.read(u32, data.ptr + at, .little),
        0x0b => v = #bit_cast(u64, mem.read(i32, data.ptr + at, .little) as i64),
        0x0c => v = mem.read(u64, data.ptr + at, .little),
        else => return error.unsupported,
    }
    return switch (enc & 0x70) {
        0x00 => v,
        0x10 => field_va +% v,
        else => error.unsupported,
    };
}

fn uleb(data: []const u8, at: *usize) !u64 {
    var v: u64 = 0;
    var shift: u32 = 0;
    while (true) {
        if (at.* >= data.len or shift >= 64) return error.unsupported;
        const b = data[at.*];
        at.* += 1;
        v |= ((b & 0x7f) as u64) << #trunc(u6, shift);
        if (b & 0x80 == 0) return v;
        shift += 7;
    }
}
