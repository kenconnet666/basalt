// DWARF 读取（版本 2–5）：地址 → 函数名、源文件、行，内联的函数展开成好几层帧（最里面的在前）。
// 只读符号化要的：.debug_info 里的 compile_unit / subprogram / inlined_subroutine / lexical_block，.debug_line 的行号程序，
// ranges / rnglists、类型和变量位置。段的字节从 ELF（elf.bsl）或别的容器里取出来传进来。
//
// 读取器对坏数据不 panic：游标越界就记下 bad、之后的读都返回 0，一次查询结束时报 error.bad_dwarf。

import std.core.mem;
import std.core.mem.leb128;
import std.core.collections.{List, RawList};
import .frame;
import .frame.{Frame};

pub const Sections = struct {
    order: mem.Endian = .little,
    info: []const u8 = "",
    abbrev: []const u8 = "",
    str: []const u8 = "",
    line: []const u8 = "",
    line_str: []const u8 = "",
    loc: []const u8 = "",
    loclists: []const u8 = "",
    ranges: []const u8 = "",
    rnglists: []const u8 = "",
    addr: []const u8 = "",
    str_offsets: []const u8 = "",

    /// 装载时一节一节放进来（各种映像格式都是遍历 Section 来装）：加了一节，这里的 switch 不全就编不过，哪种格式都不会漏装。
    /// Mach-O 曾经漏了 loclists，macOS 上位置随指令变的变量（按引用传的参数、release 档寄存器里的）都成了“没有值”
    pub fn put(self: *Sections, which: Section, bytes: []const u8) void {
        switch (which) {
            .info => self.info = bytes,
            .abbrev => self.abbrev = bytes,
            .str => self.str = bytes,
            .line => self.line = bytes,
            .line_str => self.line_str = bytes,
            .loc => self.loc = bytes,
            .loclists => self.loclists = bytes,
            .ranges => self.ranges = bytes,
            .rnglists => self.rnglists = bytes,
            .addr => self.addr = bytes,
            .str_offsets => self.str_offsets = bytes,
        }
    }
};

/// 读取器用到的各节。名字是 debug_ 加成员名：ELF 的 .debug_info，Mach-O 的 __debug_info
pub const Section = enum { info, abbrev, str, line, line_str, loc, loclists, ranges, rnglists, addr, str_offsets };
pub const section_count = #fields(Section).len;

/// 一节在映像里叫什么，写进 buf：prefix 是 ".debug_"（ELF）或者 "__debug_"（Mach-O），max 是这种格式的节名最多几个字节
/// （Mach-O 是 16：__debug_str_offsets 截成 __debug_str_offs；不限就给 buf.len）
pub fn section_name(buf: *[32]u8, prefix: []const u8, which: Section, max: usize) []const u8 {
    var n: usize = 0;
    for ch in prefix {
        buf[n] = ch;
        n += 1;
    }
    for ch in #tag_name(which) {
        if (n == #min(max, buf.len)) break;
        buf[n] = ch;
        n += 1;
    }
    return buf[0..n];
}

// ---------------------------------------------------------------- 游标（越界不 panic）

const Cursor = struct {
    order: mem.Endian = .little,
    b: []const u8,
    at: usize = 0,
    bad: bool = false,

    fn eof(self: *const Cursor) bool {
        return self.at >= self.b.len;
    }

    fn u8_(self: *Cursor) u8 {
        if (self.at + 1 > self.b.len) {
            self.bad = true;
            return 0;
        }
        const v = self.b[self.at];
        self.at += 1;
        return v;
    }

    fn u16_(self: *Cursor) u16 {
        if (self.at + 2 > self.b.len) {
            self.bad = true;
            return 0;
        }
        const v = mem.read_ordered(u16, self.b[self.at..].ptr, self.order);
        self.at += 2;
        return v;
    }

    fn u32_(self: *Cursor) u32 {
        if (self.at + 4 > self.b.len) {
            self.bad = true;
            return 0;
        }
        const v = mem.read_ordered(u32, self.b[self.at..].ptr, self.order);
        self.at += 4;
        return v;
    }

    fn u64_(self: *Cursor) u64 {
        if (self.at + 8 > self.b.len) {
            self.bad = true;
            return 0;
        }
        const v = mem.read_ordered(u64, self.b[self.at..].ptr, self.order);
        self.at += 8;
        return v;
    }

    // 按文件字节序读 n 字节的无符号整数（1、2、3、4、8）
    fn uint(self: *Cursor, n: usize) u64 {
        switch (n) {
            1 => return self.u8_(),
            2 => return self.u16_(),
            3 => {
                const pair = self.u16_() as u64;
                const tail = self.u8_() as u64;
                return if (self.order == .little) pair | (tail << 16) else (pair << 8) | tail;
            },
            4 => return self.u32_(),
            8 => return self.u64_(),
            else => {
                self.bad = true;
                return 0;
            },
        }
    }

    // 偏移（32 位 DWARF 是 4 字节，64 位是 8）
    fn offset(self: *Cursor, size: u8) u64 {
        return if (size == 8) self.u64_() else self.u32_();
    }

    fn uleb(self: *Cursor) u64 {
        if (self.bad) return 0;
        return leb128.decode_unsigned(self.b, &self.at) ?? {
            self.bad = true;
            return 0;
        };
    }

    fn sleb(self: *Cursor) i64 {
        if (self.bad) return 0;
        return leb128.decode_signed(self.b, &self.at) ?? {
            self.bad = true;
            return 0;
        };
    }

    fn cstr(self: *Cursor) []const u8 {
        const start = self.at;
        while (self.at < self.b.len and self.b[self.at] != 0) self.at += 1;
        if (self.at >= self.b.len) {
            self.bad = true;
            return "";
        }
        const s = self.b[start..self.at];
        self.at += 1;
        return s;
    }

    fn skip(self: *Cursor, n: usize) void {
        if (self.at + n > self.b.len) {
            self.bad = true;
            self.at = self.b.len;
        } else {
            self.at += n;
        }
    }
};

// ---------------------------------------------------------------- 常量（DWARF 5 的编号）

const tag_formal_parameter: u64 = 0x05;
const tag_variable: u64 = 0x34;
const tag_lexical_block: u64 = 0x0b;
const tag_compile_unit: u64 = 0x11;
const tag_inlined_subroutine: u64 = 0x1d;
const tag_subprogram: u64 = 0x2e;

const at_name: u64 = 0x03;
const at_decl_line: u64 = 0x3b;
const at_location: u64 = 0x02;
const at_frame_base: u64 = 0x40;
const at_byte_size: u64 = 0x0b;
const at_type: u64 = 0x49;
const at_encoding: u64 = 0x3e;
const at_calling_convention: u64 = 0x36;
const cc_nocall: u64 = 0x03; // LLVM 的去掉没用的参数、把指针参数换成值这两趟优化给函数标的
const at_count: u64 = 0x37;
const at_upper_bound: u64 = 0x2f;
const at_lower_bound: u64 = 0x22;
const at_data_member_location: u64 = 0x38;
const at_bit_size: u64 = 0x0d;
const at_data_bit_offset: u64 = 0x6b;
const at_const_value: u64 = 0x1c;
const at_stmt_list: u64 = 0x10;
const at_low_pc: u64 = 0x11;
const at_high_pc: u64 = 0x12;
const at_comp_dir: u64 = 0x1b;
const at_abstract_origin: u64 = 0x31;
const at_call_file: u64 = 0x58;
const at_call_line: u64 = 0x59;
const at_linkage_name: u64 = 0x6e;
const at_specification: u64 = 0x47;
const at_ranges: u64 = 0x55;
const at_str_offsets_base: u64 = 0x72;
const at_addr_base: u64 = 0x73;
const at_rnglists_base: u64 = 0x74;
const at_loclists_base: u64 = 0x8c;
const at_mips_linkage_name: u64 = 0x2007;

// 一个属性的值：数、字符串或一段字节，以及它是哪一类（高 pc 是长度还是地址、ranges 是偏移还是下标要看 form）
const Value = struct {
    form: u64 = 0,
    num: u64 = 0,
    str: []const u8 = "",
};

const Abbrev = struct {
    tag: u64,
    children: bool,
    attrs: []AbbrevAttr,
};

const AbbrevAttr = struct { name: u64, form: u64, implicit: i64 };

// 一个编译单元：头里的版本、地址宽度，根 DIE 的几个属性
const Unit = struct {
    off: usize, // 单元在 .debug_info 里的开头
    end: usize,
    version: u16,
    addr_size: u8,
    offset_size: u8,
    die_start: usize,
    abbrevs: []Abbrev,
    // 根 DIE
    low_pc: u64 = 0,
    has_ranges: bool = false,
    ranges_form: u64 = 0,
    ranges_val: u64 = 0,
    high_pc: u64 = 0,
    has_high: bool = false,
    stmt_list: ?u64 = null,
    comp_dir: []const u8 = "",
    name: []const u8 = "",
    str_offsets_base: u64 = 8,
    addr_base: u64 = 8,
    rnglists_base: u64 = 12,
    loclists_base: ?u64 = null,
};

// 一个 DIE 里符号化要的属性
const Die = struct {
    off: usize = 0,
    tag: u64 = 0,
    children: bool = false,
    name: []const u8 = "",
    linkage: []const u8 = "",
    decl_line: u32 = 0,
    low_pc: u64 = 0,
    has_low: bool = false,
    high_pc: u64 = 0,
    high_is_len: bool = false,
    has_high: bool = false,
    has_ranges: bool = false,
    ranges_form: u64 = 0,
    ranges_val: u64 = 0,
    origin: ?usize = null, // abstract_origin / specification：.debug_info 里的绝对偏移
    call_file: u64 = 0,
    call_line: u64 = 0,
    frame_base: []const u8 = "",
    loc: []const u8 = "", // DW_AT_location 的表达式字节（exprloc）
    loc_index: ?u64 = null,
    loc_offset: ?u64 = null, // .debug_loc 或 .debug_loclists 的节内偏移
    type_ref: ?usize = null, // DW_AT_type：.debug_info 里的绝对偏移
    nocall: bool = false, // DW_AT_calling_convention 是 DW_CC_nocall：优化改过这个函数的参数
    byte_size: u64 = 0,
    encoding: u64 = 0,
    member_off: u64 = 0,
    bit_size: u64 = 0, // 位域：占几位、从结构体开头数第几位
    bit_off: u64 = 0,
    const_value: ?u64 = null, // 枚举成员的值
    count: ?u64 = null,
    upper: ?u64 = null,
    lower: u64 = 0,
};

pub const Dwarf = struct {
    a: mem.Allocator,
    s: Sections,
    units: []Unit,

    pub fn open(a: mem.Allocator, s: Sections) !Dwarf {
        var units = List(Unit).init(a);
        errdefer {
            for u in units.items { free_abbrevs(a, u.abbrevs); }
            units.deinit();
        }
        var cur = Cursor{ .order = s.order, .b = s.info };
        while (!cur.eof()) {
            const off = cur.at;
            var len: u64 = cur.u32_();
            var osz: u8 = 4;
            if (len == 0xffffffff) {
                len = cur.u64_();
                osz = 8;
            }
            if (cur.bad) return error.bad_dwarf;
            const body = cur.at;
            if (len < 4 or len > s.info.len - body) return error.bad_dwarf;
            const end = body + len as usize;
            const version = cur.u16_();
            var asz: u8 = 0;
            var abbrev_off: u64 = 0;
            if (version >= 5) {
                const unit_type = cur.u8_();
                asz = cur.u8_();
                abbrev_off = cur.offset(osz);
                if (unit_type == 4 or unit_type == 5) cur.skip(8); // skeleton / split_compile：dwo_id
                if (unit_type == 2 or unit_type == 6) cur.skip(8 + osz as usize); // type / split_type：签名、类型偏移
            } else {
                abbrev_off = cur.offset(osz);
                asz = cur.u8_();
            }
            if (cur.bad or cur.at > end or version < 2 or version > 5 or abbrev_off > s.abbrev.len)
                return error.bad_dwarf;
            var u = Unit{
                .off,
                .end,
                .version,
                .addr_size = asz,
                .offset_size = osz,
                .die_start = cur.at,
                .abbrevs = try parse_abbrevs(a, s.abbrev, abbrev_off as usize)
            };
            read_root(&u, s);
            units.push(u);
            cur.at = end;
        }
        return .{ .a, .s, .units = units.to_owned_slice() };
    }

    pub fn deinit(self: *Dwarf) void {
        for u in self.units { free_abbrevs(self.a, u.abbrevs); }
        mem.free(self.a, self.units);
    }

    // 地址 → 帧（最里面的在前；内联的每层一帧）。没有这个地址的信息是 false。字符串拷进 out
    pub fn lookup(self: *const Dwarf, out: mem.Allocator, addr: u64, frames: *RawList(Frame)) !bool {
        for *u in self.units {
            if (!self.unit_contains(u, addr)) continue;
            const first = frames.items.len;
            if (try self.lookup_unit(out, u, addr, frames)) {
                frame.drop_thunks(frames, first);
                return true;
            }
        }
        return false;
    }

    fn unit_contains(self: *const Dwarf, u: *const Unit, addr: u64) bool {
        if (u.has_ranges) return self.in_ranges(u, u.ranges_form, u.ranges_val, u.low_pc, addr);
        return u.has_high and addr >= u.low_pc and addr < u.high_pc;
    }

    // ranges（版本 5 的 rnglists 或版本 ≤4 的 ranges）里有没有 addr；base 是单元的 low_pc
    fn in_ranges(self: *const Dwarf, u: *const Unit, form: u64, val: u64, base0: u64, addr: u64) bool {
        return self.each_range(u, form, val, base0, |b, e| => addr >= b and addr < e);
    }

    // DW_AT_ranges 的一段段 [从, 到)：f 给 true 就停，返回停了没有
    fn each_range(self: *const Dwarf, u: *const Unit, form: u64, val: u64, base0: u64, f: Fn(u64, u64) bool) bool {
        const s = self.s;
        var base = base0;
        const asz = u.addr_size as usize;
        if (u.version < 5) {
            var c = Cursor{ .order = s.order, .b = s.ranges, .at = val as usize };
            const all_ones: u64 = if (asz == 8) 0xffffffffffffffff else 0xffffffff;
            while (!c.bad and !c.eof()) {
                const b = c.uint(asz);
                const e = c.uint(asz);
                if (b == 0 and e == 0) break;
                if (b == all_ones) {
                    base = e;
                    continue;
                }
                if (f(base + b, base + e)) return true;
            }
            return false;
        }
        var at = val as usize;
        if (form == 0x23) { // rnglistx：下标 → 偏移表（相对 rnglists_base）
            const osz = u.offset_size as usize;
            const slot = u.rnglists_base as usize + val as usize * osz;
            if (slot + osz > s.rnglists.len) return false;
            var c = Cursor{ .order = s.order, .b = s.rnglists, .at = slot };
            at = u.rnglists_base as usize + c.offset(u.offset_size) as usize;
        }
        var c = Cursor{ .order = s.order, .b = s.rnglists, .at };
        while (!c.bad and !c.eof()) {
            const k = c.u8_();
            switch (k) {
                0 => return false, // end_of_list
                1 => base = addrx(u, s, c.uleb()), // base_addressx
                2 => { // startx_endx
                    const b = addrx(u, s, c.uleb());
                    const e = addrx(u, s, c.uleb());
                    if (f(b, e)) return true;
                },
                3 => { // startx_length
                    const b = addrx(u, s, c.uleb());
                    const l = c.uleb();
                    if (f(b, b + l)) return true;
                },
                4 => { // offset_pair
                    const b = c.uleb();
                    const e = c.uleb();
                    if (f(base + b, base + e)) return true;
                },
                5 => base = c.uint(asz), // base_address
                6 => { // start_end
                    const b = c.uint(asz);
                    const e = c.uint(asz);
                    if (f(b, e)) return true;
                },
                7 => { // start_length
                    const b = c.uint(asz);
                    const l = c.uleb();
                    if (f(b, b + l)) return true;
                },
                else => return false,
            }
        }
        return false;
    }

    fn die_contains(self: *const Dwarf, u: *const Unit, d: *const Die, addr: u64) bool {
        if (d.has_ranges) return self.in_ranges(u, d.ranges_form, d.ranges_val, u.low_pc, addr);
        if (!d.has_low or !d.has_high) return false;
        if (addr < d.low_pc) return false;
        return if (d.high_is_len) addr - d.low_pc < d.high_pc else addr < d.high_pc;
    }

    // 一个 DIE 的属性（游标停在它后面）；code 是 0 的（子节点列表的结尾）tag 也是 0
    fn read_die(self: *const Dwarf, u: *const Unit, cur: *Cursor) Die {
        var d = Die{ .off = cur.at };
        const code = cur.uleb();
        if (code == 0 or code as usize > u.abbrevs.len) return d;
        const ab = u.abbrevs[code as usize - 1];
        d.tag = ab.tag;
        d.children = ab.children;
        for at in ab.attrs {
            const v = read_form(cur, u, self.s, at.form, at.implicit);
            if (cur.bad) return d;
            switch (at.name) {
                at_name => d.name = v.str,
                at_decl_line => d.decl_line = v.num as u32,
                at_linkage_name, at_mips_linkage_name => d.linkage = v.str,
                at_low_pc => {
                    d.low_pc = addr_value(u, self.s, v);
                    d.has_low = true;
                },
                at_high_pc => {
                    d.has_high = true;
                    d.high_is_len = !is_addr_form(v.form);
                    d.high_pc = if (d.high_is_len) v.num else addr_value(u, self.s, v);
                },
                at_ranges => {
                    d.has_ranges = true;
                    d.ranges_form = v.form;
                    d.ranges_val = v.num;
                },
                at_abstract_origin, at_specification => d.origin = v.num as usize,
                at_call_file => d.call_file = v.num,
                at_call_line => d.call_line = v.num,
                at_frame_base => d.frame_base = v.str,
                at_location => {
                    if (u.version == 5 and v.form == 0x22) d.loc_index = v.num
                    else if (u.version >= 4 and v.form == 0x17) d.loc_offset = v.num
                    else d.loc = v.str;
                },
                at_type => d.type_ref = v.num as usize,
                at_calling_convention => d.nocall = v.num == cc_nocall,
                at_byte_size => d.byte_size = v.num,
                at_encoding => d.encoding = v.num,
                at_count, at_upper_bound, at_lower_bound => {
                    // 表达式、引用等动态边界不能解释为常量长度。
                    switch (v.form) {
                        0x05, 0x06, 0x07, 0x0b, 0x0d, 0x0f, 0x21 => {
                            if (at.name == at_count) d.count = v.num
                            else if (at.name == at_upper_bound) d.upper = v.num
                            else d.lower = v.num;
                        },
                        else => {},
                    }
                },
                at_data_member_location => d.member_off = v.num,
                at_bit_size => d.bit_size = v.num,
                at_data_bit_offset => d.bit_off = v.num,
                at_const_value => d.const_value = v.num,
                else => {},
            }
        }
        return d;
    }

    fn unit_of(self: *const Dwarf, off: usize) ?*const Unit {
        for *u in self.units {
            if (off >= u.off and off < u.end) return u;
        }
        return null;
    }

    // 函数的名字：自己的，没有就顺着 abstract_origin / specification 找（内联的函数、类里声明的方法）；链接名优先
    fn name_of(self: *const Dwarf, u: *const Unit, d: Die, depth: u32) []const u8 {
        if (d.linkage.len != 0) return d.linkage;
        if (d.name.len != 0) return d.name;
        const o = d.origin ?? return "";
        if (depth >= 4) return "";
        const ou = self.unit_of(o) ?? return "";
        var c = Cursor{ .order = self.s.order, .b = self.s.info, .at = o };
        const od = self.read_die(ou, &c);
        _ = u;
        return self.name_of(ou, od, depth + 1);
    }

    // 声明在第几行：内联的那份自己没写，跟着原型找
    fn declared(self: *const Dwarf, d: Die, depth: u32) u32 {
        if (d.decl_line != 0 or depth >= 4) return d.decl_line;
        const o = d.origin ?? return 0;
        const ou = self.unit_of(o) ?? return 0;
        var c = Cursor{ .order = self.s.order, .b = self.s.info, .at = o };
        return self.declared(self.read_die(ou, &c), depth + 1);
    }

    fn lookup_unit(self: *const Dwarf, out: mem.Allocator, u: *const Unit, addr: u64, frames: *RawList(Frame)) !bool {
        const Match = struct { die: Die, depth: u32 };
        var stack = List(Match).init(out);
        defer stack.deinit();
        var best: RawList(Match) = .{}; // 走到过的最深的一串（走完整棵子树以后栈已经空了）
        defer best.deinit(out);
        var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
        var depth: u32 = 0;
        var skip_depth: ?u32 = null; // 在跳过的子树里：子树根的深度
        var first = true;
        while (cur.at < u.end and !cur.bad) {
            const d = self.read_die(u, &cur);
            if (cur.bad) return error.bad_dwarf;
            if (d.tag == 0) { // 子节点列表的结尾（或者读到编号 0）
                if (depth == 0) break;
                depth -= 1;
                if (skip_depth) |sd| {
                    if (depth <= sd) skip_depth = null;
                }
                while (stack.items.len != 0 and stack.items[^1].depth >= depth) _ = stack.pop();
                continue;
            }
            if (first) { // 根 DIE（compile_unit）：往里走
                first = false;
                if (d.children) depth += 1 else break;
                continue;
            }
            if (skip_depth != null) {
                if (d.children) depth += 1;
                continue;
            }
            if (d.tag == tag_subprogram or d.tag == tag_inlined_subroutine or d.tag == tag_lexical_block) {
                if (!self.die_contains(u, &d, addr)) {
                    if (d.children) {
                        skip_depth = depth;
                        depth += 1;
                    }
                    continue;
                }
                stack.push(.{ .die = d, .depth });
                best.clear();
                best.append_slice(out, stack.items);
                if (d.children) depth += 1 else _ = stack.pop();
            } else if (d.children) {
                // 别的带子节点的 DIE（类型、命名空间…）：函数可能写在里面（C++ 的类、命名空间），进去找
                depth += 1;
            }
        }
        // best 里：最外面的 subprogram、中间的 lexical_block 和 inlined_subroutine；每个内联进来的函数是一帧
        var funcs = List(Match).init(out);
        defer funcs.deinit();
        for m in best.items {
            if (m.die.tag != tag_lexical_block) funcs.push(m);
        }
        const lh = try self.line_header(out, u);
        var loc_file: []const u8 = "";
        var loc_line: u32 = 0;
        if (lh != null) {
            if (self.line_row(lh, addr)) |r| {
                loc_file = lh.path(out, u, r.file);
                loc_line = r.line;
            }
        }
        if (funcs.items.len == 0) { // 没有函数的 DIE 盖着它（没带调试信息的函数名的代码）：行号表里有就给一个没有名字的帧，有行号总比没有好（对拍 llvm-symbolizer 时看到的）
            if (loc_line == 0) return false;
            frames.push(out, .{ .file = loc_file, .line = loc_line });
            return true;
        }
        // 从里往外：最里面一帧的位置是行号表里的，往外一帧的位置是里面那个内联调用写的 call_file / call_line
        var k = funcs.items.len;
        while (k > 0) {
            k -= 1;
            const m = funcs.items[k];
            frames.push(out, .{
                .func = mem.dupe(out, u8, self.name_of(u, m.die, 0)),
                .file = loc_file,
                .line = loc_line,
                .site = if (m.die.tag == tag_inlined_subroutine) m.die.off else 0,
                .inlined = m.die.tag == tag_inlined_subroutine,
                .declared = if (m.die.tag == tag_inlined_subroutine) self.declared(m.die, 0) else 0,
            });
            if (m.die.tag == tag_inlined_subroutine) {
                loc_file = if (lh != null) (lh.path(out, u, m.die.call_file)) else "";
                loc_line = m.die.call_line as u32;
            }
        }
        return true;
    }

    // 单元的行号程序头：版本、各个常数、目录和文件表（字符串指回段里；表是从 out 分配的）
    fn line_header(self: *const Dwarf, @arena out: mem.Allocator, u: *const Unit) !?LineHeader {
        const off = u.stmt_list ?? return null;
        const sec = self.s.line;
        if (off as usize >= sec.len) return null;
        var c = Cursor{ .order = self.s.order, .b = sec, .at = off as usize };
        var len: u64 = c.u32_();
        var osz: u8 = 4;
        if (len == 0xffffffff) {
            len = c.u64_();
            osz = 8;
        }
        const end = c.at + len as usize;
        if (c.bad or end > sec.len) return error.bad_dwarf;
        const version = c.u16_();
        if (version < 2 or version > 5) return error.unsupported;
        var addr_size = u.addr_size;
        if (version >= 5) {
            addr_size = c.u8_();
            _ = c.u8_(); // segment_selector_size
        }
        const hlen = c.offset(osz);
        const prog = c.at + hlen as usize;
        var h = LineHeader{ .version, .addr_size, .prog = if (prog <= end) sec[prog..end] else "" };
        h.min_inst = c.u8_();
        if (version >= 4) _ = c.u8_(); // maximum_operations_per_instruction（VLIW 才用，不支持）
        h.default_is_stmt = c.u8_() != 0;
        h.line_base = #bit_cast(i8, c.u8_());
        h.line_range = c.u8_();
        h.opcode_base = c.u8_();
        if (c.bad or h.opcode_base == 0 or h.line_range == 0) return error.bad_dwarf;
        h.std_lengths = sec[c.at..#min(c.at + h.opcode_base as usize - 1, sec.len)];
        c.skip(h.opcode_base as usize - 1);
        var dirs: RawList([]const u8) = .{};
        var files: RawList(LineFile) = .{};
        if (version >= 5) {
            try entries(out, &c, u, self.s, &dirs, null);
            try entries(out, &c, u, self.s, null, &files);
        } else {
            while (true) {
                const d = c.cstr();
                if (c.bad or d.len == 0) break;
                dirs.push(out, d);
            }
            while (true) {
                const n = c.cstr();
                if (c.bad or n.len == 0) break;
                const dir = c.uleb();
                _ = c.uleb(); // 修改时间
                _ = c.uleb(); // 长度
                files.push(out, .{ .name = n, .dir });
            }
        }
        if (c.bad) return error.bad_dwarf;
        h.dirs = dirs.to_owned_slice(out);
        h.files = files.to_owned_slice(out);
        return h;
    }

    // 跑行号程序：addr 落在哪一行（取地址不超过 addr、下一行比 addr 大的那行）
    fn line_row(self: *const Dwarf, h: LineHeader, addr: u64) ?Row {
        var c = Cursor{ .order = self.s.order, .b = h.prog };
        var st = LineState{ .is_stmt = h.default_is_stmt };
        var prev: ?Row = null; // 上一行（地址已定，等下一行的地址来确定范围）
        var prev_addr: u64 = 0;
        while (next_row(h, &c, &st)) |e| {
            if (prev) |r| {
                if (prev_addr <= addr and addr < e.address) return r; // 上一行管到这一行的地址
            }
            if (e.end_seq) {
                prev = null;
            } else {
                prev = Row{ .file = e.file, .line = if (e.line > 0) e.line as u32 else 0 };
                prev_addr = e.address;
            }
        }
        return null;
    }

    // 行号程序的下一行（记了一行或者序列结束）；程序读完了是 null。序列结束以后状态回到初始
    fn next_row(h: LineHeader, c: *Cursor, st: *LineState) ?RowEvent {
        while (!c.eof() and !c.bad) {
            const op = c.u8_();
            var emit = false;
            var end_seq = false;
            if (op >= h.opcode_base) { // 特殊操作码：同时推地址和行
                const adj = (op - h.opcode_base) as u64;
                st.address += adj / h.line_range as u64 * h.min_inst as u64;
                st.line += h.line_base as i64 + (adj % h.line_range as u64) as i64;
                emit = true;
            } else if (op == 0) { // 扩展操作码
                const len = c.uleb() as usize;
                const next = c.at + len;
                if (len == 0) continue;
                const sub = c.u8_();
                switch (sub) {
                    1 => { // end_sequence
                        emit = true;
                        end_seq = true;
                    },
                    2 => st.address = c.uint(h.addr_size as usize), // set_address
                    else => {}, // define_file、set_discriminator 等：跳过
                }
                if (!c.bad) c.at = next;
            } else {
                switch (op) {
                    1 => emit = true, // copy
                    2 => st.address += c.uleb() * h.min_inst as u64, // advance_pc
                    3 => st.line += c.sleb(), // advance_line
                    4 => st.file = c.uleb(), // set_file
                    5 => _ = c.uleb(), // set_column
                    6 => st.is_stmt = !st.is_stmt,
                    7, 11 => {}, // basic_block、epilogue_begin
                    10 => st.prologue_end = true,
                    8 => st.address += (255 - h.opcode_base) as u64 / h.line_range as u64 * h.min_inst as u64, // const_add_pc
                    9 => st.address += c.u16_(), // fixed_advance_pc
                    12 => _ = c.uleb(), // set_isa
                    else => { // 不认识的标准操作码：按头里写的参数个数跳过
                        const n = if (op as usize - 1 < h.std_lengths.len) h.std_lengths[op as usize - 1] else 0;
                        for _ in [0..n) { _ = c.uleb(); }
                    },
                }
            }
            if (!emit) continue;
            const e = RowEvent{
                .address = st.address,
                .file = st.file,
                .line = st.line,
                .end_seq,
                .is_stmt = st.is_stmt,
                .prologue_end = st.prologue_end
            };
            st.prologue_end = false;
            if (end_seq) st.* = LineState{ .is_stmt = h.default_is_stmt };
            return e;
        }
        return null;
    }

    pub const Var = struct {
        name: []const u8,
        type_ref: u32,
        is_param: bool,
        indirect: ?i64 = null, // 先从内存槽读指针，再加这个偏移
        fbreg: i64 = 0, // 内存位置的有符号偏移，未指定 base_reg 时相对帧基址
        reg: ?u8 = null, // DW_OP_reg：寄存器里就是值
        frame_cfa: bool = false, // DW_OP_fbreg 相对调用帧地址，而非栈帧寄存器
        base_reg: ?u8 = null, // DW_OP_breg：寄存器里是基址，偏移后还要读内存
        halves: ?[2]u8 = null, // 16 字节的值拆在两个寄存器里（切片的 ptr、len）：DW_OP_reg DW_OP_piece 8 各一份
        constant: ?u64 = null, // DW_OP_stack_value：值就是这个常量
        lost: bool = false, // 这个地址上没有它的值（优化掉了，或位置的写法不认识）

        pub fn address(self: *const Var, base: u64) ?u64 {
            return frame.offset_address(base, self.fbreg);
        }

        // 词法块继承函数的帧基址。只有 DW_OP_fbreg 相对于它，寄存器自身和 DW_OP_breg 不叠加基址。
        fn decode_in_frame(self: *Var, expr: []const u8, base: []const u8) bool {
            if (!self.decode(expr)) return false;
            self.frame_cfa = false;
            if (expr[0] != 0x91 or base.len == 0) return true;
            if (base.len == 1 and base[0] == 0x9c) {
                self.frame_cfa = true;
                return true;
            }
            var reg = Var{ .name = "", .type_ref = 0, .is_param = false };
            if (!reg.decode(base) or reg.reg == null) return false;
            self.base_reg = reg.reg;
            return true;
        }

        // DW_OP_lit / constu / consts 接 DW_OP_stack_value
        fn decode_constant(loc: []const u8) ?u64 {
            if (loc.len < 2 or loc[^1] != 0x9f) return null;
            if (loc[0] >= 0x30 and loc[0] <= 0x4f) return if (loc.len == 2) (loc[0] - 0x30) as u64 else null;
            if (loc[0] != 0x10 and loc[0] != 0x11) return null;
            var c = Cursor{ .b = loc, .at = 1 };
            const v = if (loc[0] == 0x10) c.uleb() else #bit_cast(u64, c.sleb());
            return if (!c.bad and c.at == loc.len - 1) v else null;
        }

        // 只接受已知的寄存器和内存位置。协程帧、捕获变量可追加一次解引用和常量偏移。
        fn decode(self: *Var, loc: []const u8) bool {
            if (loc.len == 0) return false;
            self.constant = decode_constant(loc);
            self.halves = null;
            if (loc.len == 6
                    and loc[1] == 0x93
                    and loc[2] == 8
                    and loc[4] == 0x93
                    and loc[5] == 8
                    and loc[0] -% 0x50 < 32
                    and loc[3] -% 0x50 < 32)
                self.halves = .{ loc[0] - 0x50, loc[3] - 0x50 };
            if (self.constant != null or self.halves != null) return true;
            var c = Cursor{ .b = loc, .at = 1 };
            const op = loc[0];
            var reg: ?u8 = null;
            if (op >= 0x50 and op <= 0x8f) {
                reg = (op - 0x50) % 32; // DW_OP_reg0..31、DW_OP_breg0..31
            } else if (op == 0x90 or op == 0x92) { // DW_OP_regx、DW_OP_bregx
                const index = c.uleb();
                if (c.bad or c.at > 11 or index > 31 or (c.at == 11 and loc[10] != 0)) return false;
                reg = index as u8;
            } else if (op != 0x91) return false; // DW_OP_fbreg
            const value = op <= 0x6f or op == 0x90;
            var offset: i64 = 0;
            if (!value) {
                const start = c.at;
                offset = c.sleb();
                if (c.bad or c.at - start > 10) return false;
                if (c.at - start == 10 and loc[c.at - 1] != 0 and loc[c.at - 1] != 0x7f) return false;
            }
            var indirect: ?i64 = null;
            if (!c.eof()) {
                if (value or c.u8_() != 0x06) return false; // DW_OP_deref
                indirect = 0;
                if (!c.eof()) {
                    if (c.u8_() != 0x23) return false; // DW_OP_plus_uconst
                    const start = c.at;
                    const delta = c.uleb();
                    if (c.bad or c.at - start > 10 or delta > 0x7fffffffffffffff or !c.eof()) return false;
                    indirect = delta as i64;
                }
            }
            self.indirect = indirect;
            self.reg = if (value) reg else null;
            self.base_reg = if (value) null else reg;
            self.fbreg = offset;
            return true;
        }
    };

    // 优化后的内联变量常把名字和类型留在抽象定义，具体实例只描述位置。
    fn variable_type(self: *const Dwarf, entry: Die) ?usize {
        var d = entry;
        for _ in [0..5) {
            if (d.type_ref) |ref| return ref;
            const off = d.origin ?? return null;
            const u = self.unit_of(off) ?? return null;
            var c = Cursor{ .order = self.s.order, .b = self.s.info, .at = off };
            d = self.read_die(u, &c);
            if (c.bad) return null;
        }
        return null;
    }

    // 具体那份（内联进来的、拷出来的函数）没列、只在抽象定义里有的变量：优化掉了。out 里已有同名的跳过
    fn add_lost(self: *const Dwarf, a: mem.Allocator, out: *List(Var), origin: usize) void {
        const u = self.unit_of(origin) ?? return;
        var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = origin };
        const def = self.read_die(u, &cur);
        if (cur.bad or !def.children) return;
        var depth: u32 = 1;
        while (cur.at < u.end and !cur.bad) {
            const d = self.read_die(u, &cur);
            if (cur.bad) return;
            if (d.tag == 0) {
                depth -= 1;
                if (depth == 0) return;
                continue;
            }
            // 只看函数自己这一层的：套在块里的此刻不一定在作用域里
            if (depth == 1 and (d.tag == tag_formal_parameter or d.tag == tag_variable)) {
                const name = self.name_of(u, d, 0);
                var known = name.len == 0;
                for v in out.items { known = known or v.name == name; }
                if (!known) {
                    if (self.variable_type(d)) |t|
                        out.push(.{
                            .name = mem.dupe(a, u8, name),
                            .type_ref = t as u32,
                            .is_param = d.tag == tag_formal_parameter,
                            .lost = true
                        });
                }
            }
            if (d.children) depth += 1;
        }
    }

    // addr（映像里的地址）所在函数里此刻有效的形参和局部变量（帧相对、寄存器相对或寄存器内的值）
    pub fn locals_at(self: *const Dwarf, out: mem.Allocator, addr: u64, site: usize = 0) ![]Var {
        var vars = List(Var).init(out);
        errdefer vars.deinit();
        for *u in self.units {
            if (!self.unit_contains(u, addr)) continue;
            const Scope = struct { depth: u32, base: []const u8, site: usize };
            var scopes = List(Scope).init(out);
            defer scopes.deinit();
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            var depth: u32 = 0;
            var skip_depth: ?u32 = null;
            var origin: ?usize = null; // site 那一层的抽象定义
            var first = true;
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (d.tag == 0) {
                    if (depth == 0) break;
                    depth -= 1;
                    if (skip_depth) |sd| {
                        if (depth <= sd) skip_depth = null;
                    }
                    while (scopes.items.len != 0 and scopes.items[^1].depth >= depth) _ = scopes.pop();
                    continue;
                }
                if (first) {
                    first = false;
                    if (d.children) depth += 1 else break;
                    continue;
                }
                if (skip_depth != null) {
                    if (d.children) depth += 1;
                    continue;
                }
                if (d.tag == tag_subprogram or d.tag == tag_inlined_subroutine or d.tag == tag_lexical_block) {
                    if (!self.die_contains(u, &d, addr)) {
                        if (d.children) {
                            skip_depth = depth;
                            depth += 1;
                        }
                        continue;
                    }
                    const base = if (d.tag == tag_subprogram or scopes.items.len == 0) d.frame_base
                        else scopes.items[^1].base;
                    const owner = if (d.tag == tag_inlined_subroutine) d.off
                        else if (d.tag == tag_subprogram or scopes.items.len == 0) 0
                        else scopes.items[^1].site;
                    if (d.tag != tag_lexical_block and owner == site) origin = d.origin;
                    if (d.children) {
                        scopes.push(.{ .depth, .base, .site = owner });
                        depth += 1;
                    }
                } else if ((d.tag == tag_formal_parameter or d.tag == tag_variable)
                        and scopes.items.len != 0
                        and scopes.items[^1].depth + 1 == depth
                        and scopes.items[^1].site == site) {
                    if (self.variable_type(d)) |type_index| {
                        var v = Var{
                            .name = "",
                            .type_ref = type_index as u32,
                            .is_param = d.tag == tag_formal_parameter
                        };
                        var expr = d.loc;
                        if (d.loc_index) |index| {
                            const base = u.loclists_base ?? 0;
                            const list = location_list(
                                self.s.loclists, base, index, u.offset_size, u.addr_size, self.s.order
                            );
                            expr = location_v5(
                                list, 0, u.addr_size, u.low_pc, addr, self.s.order, self.s.addr, u.addr_base
                            );
                        } else if (d.loc_offset) |off| {
                            expr = if (u.version == 5) location_v5(
                                self.s.loclists, off, u.addr_size, u.low_pc, addr, self.s.order, self.s.addr,
                                u.addr_base
                            )
                                else location_at(self.s.loc, off, u.addr_size, u.low_pc, addr, self.s.order);
                        }
                        v.lost = !v.decode_in_frame(expr, scopes.items[^1].base);
                        v.name = mem.dupe(out, u8, self.name_of(u, d, 0));
                        if (v.name.len != 0) vars.push(v);
                    }
                    if (d.children) depth += 1;
                } else if (d.children) {
                    depth += 1;
                }
            }
            if (origin) |at| self.add_lost(out, &vars, at);
            return vars.to_owned_slice();
        }
        return vars.to_owned_slice();
    }

    /// addr 所在的函数里（不管现在走没走到那个块）叫 name 的变量声明在哪一行；没有是 null
    pub fn local_line(self: *const Dwarf, addr: u64, name: []const u8) ?u32 {
        for *u in self.units {
            if (!self.unit_contains(u, addr)) continue;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            var depth: u32 = 0;
            var inside: ?u32 = null; // 函数那一层的深度
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (d.tag == 0) {
                    if (depth == 0) break;
                    depth -= 1;
                    if (inside) |at| if (depth <= at) return null;
                    continue;
                }
                if (d.tag == tag_subprogram and inside == null and d.children and self.die_contains(u, &d, addr))
                    inside = depth;
                if (inside != null and d.tag == tag_variable and d.decl_line != 0 and self.name_of(u, d, 0) == name)
                    return d.decl_line;
                if (d.children) depth += 1;
            }
        }
        return null;
    }

    // DWARF 数组经常只记录元素类型和 DW_TAG_subrange_type。沿固定长度数组、
    // typedef 与限定符迭代求字节数，避免为计算布局递归创建类型名。
    fn array_bytes(self: *const Dwarf, off: usize) !u32 {
        var at = off;
        var count: u64 = 1;
        for _ in [0..32) {
            const unit = self.unit_of(at) ?? return 0;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at };
            const ty = self.read_die(unit, &cur);
            if (cur.bad) return error.bad_dwarf;
            if (ty.byte_size != 0 or ty.tag == 0x0f) {
                const size = if (ty.byte_size != 0) ty.byte_size else unit.addr_size as u64;
                const bytes = #checked_mul(count, size) ?? return 0;
                return if (bytes <= 0xffffffff) bytes as u32 else 0;
            }
            if (ty.tag == 0x01 and ty.children) {
                var dims: u32 = 0;
                while (cur.at < unit.end) {
                    const range = self.read_die(unit, &cur);
                    if (cur.bad) return error.bad_dwarf;
                    if (range.tag == 0) break;
                    if (range.tag != 0x21 or range.children or range.lower != 0) return 0;
                    const n = range.count ?? (#checked_add(range.upper ?? return 0, 1) ?? return 0);
                    count = #checked_mul(count, n) ?? return 0;
                    dims += 1;
                }
                if (dims == 0) return 0;
            } else if (ty.tag != 0x16 and ty.tag != 0x26 and ty.tag != 0x35) return 0;
            at = ty.type_ref ?? return 0;
        }
        return 0;
    }

    // 数组的 DIE 刚读完：只有一维、写了几个的给个数，别的是 0
    fn one_dimension(self: *const Dwarf, unit: *const Unit, cur: *Cursor) u32 {
        const range = self.read_die(unit, cur);
        if (cur.bad or range.tag != 0x21 or range.children or range.lower != 0) return 0;
        const after = self.read_die(unit, cur);
        if (cur.bad or after.tag != 0) return 0;
        const n = range.count ?? (#checked_add(range.upper ?? return 0, 1) ?? return 0);
        return if (n <= 0xffff_ffff) n as u32 else 0;
    }

    // 类型 DIE（.debug_info 里的绝对偏移）→ 名字、大小、种类；typedef / const / volatile 跟到底下的类型
    pub fn type_info(self: *const Dwarf, out: mem.Allocator, off: u32) !frame.TypeInfo {
        var at = off as usize;
        var hops: u32 = 0;
        while (hops < 16) : (hops += 1) {
            const u = self.unit_of(at) ?? break;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at };
            const d = self.read_die(u, &cur);
            if (cur.bad) return error.bad_dwarf;
            switch (d.tag) {
                0x16, 0x26, 0x35 => { // typedef、const、volatile
                    at = d.type_ref ?? return .{ .name = "void", .size = 0, .kind = .other };
                    continue;
                },
                0x24 => { // base_type：DW_ATE_*
                    const kind: frame.TypeKind = switch (d.encoding) {
                        2 => .boolean,
                        4 => .float,
                        5, 6 => .signed,
                        7, 8 => .unsigned,
                        else => .other,
                    };
                    return .{ .name = mem.dupe(out, u8, d.name), .size = #trunc(u32, d.byte_size), .kind };
                },
                0x15 => return .{ .name = "fn", .size = 0, .kind = .other }, // subroutine_type：指着它的指针叫 *fn
                0x0f => { // pointer_type：名字照指着的类型拼（结构体的名字到它自己为止，不会绕回来）
                    const sz: u32 = if (d.byte_size != 0) #trunc(u32, d.byte_size) else 8;
                    const target = if (d.type_ref) |t| t as u32 else 0;
                    const to = if (d.name.len != 0 or target == 0) "" else (try self.type_info(out, target)).name;
                    var name: []const u8 = "*";
                    if (d.name.len != 0) {
                        name = mem.dupe(out, u8, d.name);
                    } else if (to.len != 0 and to != "?") {
                        const joined = mem.alloc(out, u8, to.len + 1);
                        joined[0] = '*';
                        mem.copy(joined[1..], to);
                        name = joined;
                    }
                    return .{
                        .name,
                        .size = sz,
                        .kind = .pointer,
                        .target
                    };
                },
                0x13, 0x02, 0x17 => return .{
                    .name = mem.dupe(out, u8, d.name),
                    .size = #trunc(u32, d.byte_size),
                    .kind = .aggregate
                }, // structure、class、union
                0x04 => return .{
                    .name = mem.dupe(out, u8, d.name),
                    .size = #trunc(u32, d.byte_size),
                    .kind = .enumeration
                }, // enumeration_type
                0x01 => return .{
                    .name = "array",
                    .size = try self.array_bytes(at),
                    .kind = .array,
                    .target = if (d.type_ref) |t| #trunc(u32, t) else 0,
                    .count = if (d.children) self.one_dimension(u, &cur) else 0
                },
                else => break,
            }
        }
        return .{ .name = "?", .size = 0, .kind = .other };
    }

    // 结构体类型 DIE 的数据成员：名字、类型、偏移
    pub fn fields(self: *const Dwarf, out: mem.Allocator, off: u32) ![]frame.Field {
        var list = List(frame.Field).init(out);
        errdefer list.deinit();
        var at = off as usize;
        var hops: u32 = 0;
        // 先跟 typedef / const 到结构体本身
        while (hops < 16) : (hops += 1) {
            const u = self.unit_of(at) ?? break;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at };
            const d = self.read_die(u, &cur);
            if (cur.bad) return error.bad_dwarf;
            if (d.tag == 0x16 or d.tag == 0x26 or d.tag == 0x35) {
                at = d.type_ref ?? break;
                continue;
            }
            if (d.tag != 0x13 and d.tag != 0x02 and d.tag != 0x17) break;
            if (!d.children) break;
            var depth: u32 = 1;
            while (cur.at < u.end and !cur.bad and depth != 0) {
                const m = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (m.tag == 0) {
                    depth -= 1;
                    continue;
                }
                if (m.tag == 0x0d and depth == 1 and m.type_ref != null) { // DW_TAG_member
                    const bits = m.bit_size != 0;
                    list.push(.{
                        .name = mem.dupe(out, u8, m.name),
                        .type_index = m.type_ref as u32,
                        .offset = #trunc(u32, if (bits) m.bit_off / 8 else m.member_off),
                        .bit_size = #trunc(u8, m.bit_size),
                        .bit_offset = if (bits) #trunc(u16, m.bit_off % 8) else 0
                    });
                }
                if (m.children) depth += 1;
            }
            break;
        }
        return list.to_owned_slice();
    }

    // 枚举类型里值是 value 的那个成员的名字（DW_TAG_enumerator 的 DW_AT_const_value）；没有是 null。名字指着调试信息，不用拷
    pub fn enum_name(self: *const Dwarf, off: u32, value: u64) !?[]const u8 {
        const m = (try self.enum_member(off, value, "")) ?? return null;
        return m.name;
    }

    /// 枚举类型里叫这个名字的成员的值（截到枚举那么宽）
    pub fn enum_value(self: *const Dwarf, off: u32, name: []const u8) !?u64 {
        const m = (try self.enum_member(off, null, name)) ?? return null;
        return m.value;
    }

    // value 不是 null 就按值找，不然按名字找
    fn enum_member(self: *const Dwarf, off: u32, value: ?u64, name: []const u8) !?frame.EnumMember {
        var at = off as usize;
        for _ in [0..16) {
            const u = self.unit_of(at) ?? return null;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at };
            const d = self.read_die(u, &cur);
            if (cur.bad) return error.bad_dwarf;
            if (d.tag == 0x16 or d.tag == 0x26 or d.tag == 0x35) {
                at = d.type_ref ?? return null;
                continue;
            }
            if (d.tag != 0x04 or !d.children) return null;
            // 值按枚举的大小截到一样宽再比（负的成员、不同写法的常量）
            const mask: u64 = if (d.byte_size == 0 or d.byte_size >= 8) ~(0 as u64)
                else ((1 as u64) << #trunc(u6, d.byte_size * 8)) - 1;
            while (cur.at < u.end) {
                const m = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (m.tag != 0x28) return null; // 成员都是叶子，别的就是到头了
                const v = m.const_value ?? continue;
                if (if (value) |want| v & mask == want & mask else m.name == name)
                    return .{ .name = m.name, .value = v & mask };
            }
            return null;
        }
        return null;
    }

    // 函数体断点优先用编译器标出的序言终点。优化后的叶函数可能在入口就已进入正文。
    pub fn next_row_after(self: *const Dwarf, out: mem.Allocator, addr: u64) !?u64 {
        for *u in self.units {
            if (!self.unit_contains(u, addr)) continue;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            var owner: ?Die = null;
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (d.tag == tag_subprogram and self.die_contains(u, &d, addr)) {
                    owner = d;
                    break;
                }
            }
            if (cur.bad) return error.bad_dwarf;
            const proc = owner ?? continue;
            const h = (try self.line_header(out, u)) ?? continue;
            var c = Cursor{ .order = self.s.order, .b = h.prog };
            var st = LineState{ .is_stmt = h.default_is_stmt };
            var best: ?u64 = null;
            while (next_row(h, &c, &st)) |e| {
                if (e.end_seq or e.line <= 0 or e.address < addr or !self.die_contains(u, &proc, e.address)) continue;
                if (e.prologue_end) return e.address;
                if (e.is_stmt and e.address > addr and (best == null or e.address < best)) best = e.address;
            }
            return best;
        }
        return null;
    }

    // 反向：函数名 → 入口地址（映像里的，没加载偏移）。怎么算对得上见 frame.name_match；有一字不差的只要它，
    // 不然对得上的都要（泛型函数的各个实例、几个模块里同名的函数）
    // 给了 inlined 时它被内联进去的各处放在那里（每处最前面的一条指令）：优化过的代码里常常没有单独的一份，有的话也不一定从那里走
    pub fn functions_named(
        self: *const Dwarf, a: mem.Allocator, name: []const u8, all: *RawList(u64), inlined: ?*RawList(u64) = null
    ) !void {
        var best = frame.NameMatch.none;
        for *u in self.units {
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                const whole = d.tag == tag_subprogram and d.has_low;
                if (!whole and (inlined == null or d.tag != tag_inlined_subroutine)) continue;
                const how = frame.name_match(self.name_of(u, d, 0), name);
                if (how == .none) continue;
                var low: ?u64 = if (d.has_low and !d.has_ranges) d.low_pc else null;
                if (d.has_ranges)
                    _ = self.each_range(u, d.ranges_form, d.ranges_val, u.low_pc, |b, e| => {
                        if (b < e) low = #min(low ?? b, b);
                        return false;
                    });
                const at = if (whole) d.low_pc else low ?? continue;
                const k = how.keep(&best);
                if (k == .no) continue;
                if (k == .instead) {
                    all.clear();
                    if (inlined) |x| x.clear();
                }
                if (whole) all.push(a, at) else inlined.!.push(a, at);
            }
        }
    }

    /// 每个函数一次：名字、映像里的地址、机器码多少字节
    pub fn each_function(self: *const Dwarf, f: Fn([]const u8, u64, u64) void) !void {
        for *u in self.units {
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (d.tag != tag_subprogram or !d.has_low) continue;
                f(self.name_of(u, d, 0), d.low_pc, if (d.high_is_len) d.high_pc else d.high_pc -| d.low_pc);
            }
        }
    }

    /// addr（映像里的）所在的函数从哪到哪；不在有调试信息的函数里是 null
    pub fn function_range(self: *const Dwarf, addr: u64) ?[2]u64 {
        for *u in self.units {
            if (!self.unit_contains(u, addr)) continue;
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) break;
                if (d.tag != tag_subprogram or d.has_ranges or !self.die_contains(u, &d, addr)) continue;
                return .{ d.low_pc, if (d.high_is_len) d.low_pc + d.high_pc else d.high_pc };
            }
        }
        return null;
    }

    /// 补全用：最后一段是 typed 开头的函数（frame.completes），名字抄进 a，不重复，最多 most 个
    pub fn functions_like(
        self: *const Dwarf, a: mem.Allocator, typed: []const u8, most: usize, names: *RawList([]const u8)
    ) !void {
        for *u in self.units {
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (d.tag != tag_subprogram or !d.has_low) continue;
                if (names.items.len >= most) return;
                const name = frame.completes(self.name_of(u, d, 0), typed) ?? continue;
                if (!names.items.contains(name)) names.push(a, mem.dupe(a, u8, name));
            }
        }
    }

    /// 入口在 low_pc（映像里的）的函数的签名（调试器里调用它时用）：返回值是 DW_AT_type，参数是它底下的 formal_parameter
    pub fn signature_at(self: *const Dwarf, a: mem.Allocator, low_pc: u64) !?frame.Signature {
        for *u in self.units {
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (d.tag != tag_subprogram or !d.has_low or d.low_pc != low_pc) continue;
                var params: RawList(u32) = .{};
                errdefer params.deinit(a);
                var depth: u32 = if (d.children) 1 else 0;
                while (depth != 0 and cur.at < u.end) {
                    const c = self.read_die(u, &cur);
                    if (cur.bad) return error.bad_dwarf;
                    if (c.tag == 0) { depth -= 1; continue; }
                    if (depth == 1 and c.tag == tag_formal_parameter)
                        params.push(a, (self.variable_type(c) ?? return error.bad_dwarf) as u32);
                    if (c.children) depth += 1;
                }
                const ret = self.variable_type(d);
                return .{
                    .ret = if (ret) |x| x as u32 else null, .params = params.to_owned_slice(a), .altered = d.nocall
                };
            }
        }
        return null;
    }

    // 只要一个：一字不差的那个，不然第一个对得上的；找不到是 null
    pub fn find_function(self: *const Dwarf, name: []const u8) !?u64 {
        var best: ?u64 = null;
        for *u in self.units {
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (d.tag != tag_subprogram or !d.has_low) continue;
                const nm = self.name_of(u, d, 0);
                if (nm == name) return d.low_pc;
                if (best == null and nm.len > name.len and nm.ends_with(name) and nm[nm.len - name.len - 1] == '.')
                    best = d.low_pc;
            }
        }
        return best;
    }

    // 全局变量的地址（没加载入偏移）和类型：名字一样，或者是最后一段（"count" 对 "app.count"）；找不到是 null
    pub fn find_global(self: *const Dwarf, name: []const u8) !?Data {
        var best: ?Data = null;
        for *u in self.units {
            var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
            while (cur.at < u.end and !cur.bad) {
                const d = self.read_die(u, &cur);
                if (cur.bad) return error.bad_dwarf;
                if (d.tag != tag_variable or d.loc.len == 0) continue;
                const nm = self.name_of(u, d, 0);
                const last = nm.len > name.len and nm.ends_with(name) and nm[nm.len - name.len - 1] == '.';
                if (nm != name and (!last or best != null)) continue;
                var c = Cursor{ .order = self.s.order, .b = d.loc };
                const at = switch (c.u8_()) {
                    0x03 => c.uint(u.addr_size as usize), // DW_OP_addr
                    0xa1 => addrx(u, self.s, c.uleb()), // DW_OP_addrx
                    else => continue, // 局部变量
                };
                if (c.bad or !c.eof()) continue; // 后面还有运算的：线程局部变量
                best = .{ .address = at, .type_ref = (self.variable_type(d) ?? continue) as u32 };
                if (nm == name) return best;
            }
        }
        return best;
    }

    pub const Data = struct { address: u64, type_ref: u32 };

    // 同一语句可能因越界检查、协程恢复分派等被拆到多个不连续的区间。
    // 每个实体函数或内联调用点只取首地址，防止一次执行连续停在同一行。
    fn group_line(self: *const Dwarf, a: mem.Allocator, u: *const Unit, hits: *RawList(u64), start: usize) !void {
        const addresses = hits.items[start..];
        if (addresses.len < 2) return;
        const owners = mem.alloc(a, usize, addresses.len);
        defer mem.free(a, owners);
        for *owner in owners { owner.* = 0; }
        var cur = Cursor{ .order = self.s.order, .b = self.s.info, .at = u.die_start };
        while (cur.at < u.end and !cur.bad) {
            const d = self.read_die(u, &cur);
            if (d.tag != tag_subprogram and d.tag != tag_inlined_subroutine) continue;
            // 内层在外层之后出现，覆盖时保留更具体的调用点。
            for addr, i in addresses, [0..) { if (self.die_contains(u, &d, addr)) owners[i] = d.off; }
        }
        if (cur.bad) return error.bad_dwarf;
        var kept: usize = 0;
        for addr, i in addresses, [0..) {
            const owner = owners[i];
            var existing: ?usize = null;
            if (owner != 0) {
                for other, j in owners[0..kept], [0..) {
                    if (other == owner) {
                        existing = j;
                        break;
                    }
                }
            }
            if (existing) |j| {
                addresses[j] = #min(addresses[j], addr);
            } else {
                owners[kept] = owner;
                addresses[kept] = addr;
                kept += 1;
            }
        }
        hits.items = hits.items[0 .. start + kept];
    }

    // 反向：源文件（路径结尾对得上）的第 line 行 → 地址；没有这一行时取后面最近有代码的行；同一行取最低地址（只看 is_stmt 的行）
    pub fn find_line(
        self: *const Dwarf, out: mem.Allocator, file_suffix: []const u8, line: u32, all: ?*RawList(u64) = null
    ) !?u64 {
        if (all != null) all.clear();
        var best: ?u64 = null;
        var best_line: u32 = 0xffffffff;
        for *u in self.units {
            const h = (try self.line_header(out, u)) ?? continue;
            var c = Cursor{ .order = self.s.order, .b = h.prog };
            var st = LineState{ .is_stmt = h.default_is_stmt };
            var matches = List(?bool).init(out); // 文件号 → 路径结尾对不对（算过的缓存）
            defer matches.deinit();
            var start = if (all != null) all.items.len else 0;
            while (next_row(h, &c, &st)) |e| {
                if (e.end_seq or !e.is_stmt or e.line <= 0) continue;
                const ln = e.line as u32;
                if (ln < line or ln > best_line) continue;
                while (matches.items.len <= e.file as usize) matches.push(null);
                if (matches.items[e.file as usize] == null) {
                    const path = h.path(out, u, e.file);
                    matches.items[e.file as usize] = path_ends_with(path, file_suffix);
                }
                if (!matches.items[e.file as usize].!) continue;
                if (all != null) {
                    if (ln < best_line) {
                        all.clear();
                        start = 0;
                    }
                    all.push(out, e.address);
                }
                if (ln < best_line or (best != null and e.address < best)) {
                    best_line = ln;
                    best = e.address;
                }
            }
            if (all != null) (try self.group_line(out, u, all, start));
        }
        return best;
    }
};

// 调试信息里的路径的结尾是不是 suffix（按行下断点用；DWARF、PDB 共用）：/ 和 \ 当成一样；suffix 带盘符时盘符不分大小写
// （VS Code 的 file URI 会把盘符改成小写；目录和文件名照原样比，大小写敏感的目录里两个只差大小写的文件分得开）
pub fn path_ends_with(path: []const u8, suffix: []const u8) bool {
    if (path.len < suffix.len) return false;
    const tail = path[path.len - suffix.len ..];
    for c, i in tail, [0..) {
        const x = if (c == '\\') '/' else c;
        const y = if (suffix[i] == '\\') '/' else suffix[i];
        if (x == y) continue;
        if (i == 0
                and suffix.len >= 2
                and suffix[1] == ':'
                and (x | 32) >= 'a'
                and (x | 32) <= 'z'
                and (x | 32) == (y | 32))
            continue;
        return false;
    }
    return true;
}

const RowEvent = struct { address: u64, file: u64, line: i64, end_seq: bool, is_stmt: bool, prologue_end: bool };

const LineState = struct {
    prologue_end: bool = false,
    address: u64 = 0,
    file: u64 = 1,
    line: i64 = 1,
    is_stmt: bool,
};

const Row = struct { file: u64, line: u32 };

const LineFile = struct { name: []const u8, dir: u64 };

const LineHeader = struct {
    version: u16,
    addr_size: u8,
    prog: []const u8,
    min_inst: u8 = 1,
    default_is_stmt: bool = true,
    line_base: i8 = 0,
    line_range: u8 = 1,
    opcode_base: u8 = 1,
    std_lengths: []const u8 = "",
    dirs: []const []const u8 = &.{},
    files: []const LineFile = &.{},

    fn is_abs(p: []const u8) bool {
        return p.len != 0 and (p[0] == '/' or p[0] == '\\' or (p.len > 2 and p[1] == ':'));
    }

    // 文件号 → 完整路径（相对的拼上目录和单元的 comp_dir；从 out 分配）
    fn path(self: *const LineHeader, out: mem.Allocator, u: *const Unit, idx: u64) []const u8 {
        var name: []const u8 = "";
        var dir: []const u8 = "";
        if (self.version >= 5) {
            if (idx as usize >= self.files.len) return "";
            const f = self.files[idx as usize];
            name = f.name;
            if (f.dir as usize < self.dirs.len) dir = self.dirs[f.dir as usize];
        } else if (idx == 0) {
            name = u.name;
        } else {
            if (idx as usize - 1 >= self.files.len) return "";
            const f = self.files[idx as usize - 1];
            name = f.name;
            if (f.dir != 0 and f.dir as usize - 1 < self.dirs.len) dir = self.dirs[f.dir as usize - 1];
        }
        if (is_abs(name)) return mem.dupe(out, u8, name);
        var b = List(u8).init(out);
        if (dir.len != 0 and is_abs(dir)) {
            b.append_slice(dir);
        } else {
            if (u.comp_dir.len != 0) b.append_slice(u.comp_dir);
            if (dir.len != 0) {
                if (b.items.len != 0) b.push('/');
                b.append_slice(dir);
            }
        }
        if (b.items.len != 0) b.push('/');
        b.append_slice(name);
        return b.to_owned_slice();
    }
};

// 版本 5 的目录 / 文件表：先是格式（内容类型 + form 的几对），再是个数和各项
fn entries(
    out: mem.Allocator, c: *Cursor, u: *const Unit, s: Sections, dirs: ?*RawList([]const u8), files: ?*RawList(LineFile)
) !void {
    const nfmt = c.u8_() as usize;
    var fmts: [8]AbbrevAttr = undefined;
    if (nfmt > 8) return error.unsupported;
    for i in [0..nfmt) {
        fmts[i] = .{ .name = c.uleb(), .form = c.uleb(), .implicit = 0 };
    }
    const n = c.uleb();
    for _ in [0..n) {
        var name: []const u8 = "";
        var dir: u64 = 0;
        for i in [0..nfmt) {
            const v = read_form(c, u, s, fmts[i].form, 0);
            if (c.bad) return error.bad_dwarf;
            if (fmts[i].name == 1) name = v.str; // DW_LNCT_path
            if (fmts[i].name == 2) dir = v.num; // DW_LNCT_directory_index
        }
        if (dirs != null) dirs.push(out, name);
        if (files != null) files.push(out, .{ .name, .dir });
    }
}

fn free_abbrevs(a: mem.Allocator, abbrevs: []Abbrev) void {
    for ab in abbrevs { mem.free(a, ab.attrs); }
    mem.free(a, abbrevs);
}

// 缩写表：编号一般是 1、2、3… 连着的；不连着的不支持
fn parse_abbrevs(a: mem.Allocator, sec: []const u8, off: usize) ![]Abbrev {
    var out = List(Abbrev).init(a);
    errdefer {
        for ab in out.items { mem.free(a, ab.attrs); }
        out.deinit();
    }
    var cur = Cursor{ .b = sec, .at = off };
    while (true) {
        const code = cur.uleb();
        if (cur.bad) return error.bad_dwarf;
        if (code == 0) break;
        if (code != out.items.len as u64 + 1) return error.unsupported;
        const tag = cur.uleb();
        const children = cur.u8_() != 0;
        var attrs = List(AbbrevAttr).init(a);
        errdefer attrs.deinit();
        while (true) {
            const name = cur.uleb();
            const form = cur.uleb();
            var implicit: i64 = 0;
            if (form == 0x21) implicit = cur.sleb();
            if (cur.bad) return error.bad_dwarf;
            if (name == 0 and form == 0) break;
            attrs.push(.{ .name, .form, .implicit });
        }
        out.push(.{ .tag, .children, .attrs = attrs.to_owned_slice() });
    }
    return out.to_owned_slice();
}

// 一个属性值按 form 读出来（游标走到下一个）
fn read_form(cur: *Cursor, u: *const Unit, s: Sections, form: u64, implicit: i64) Value {
    var v = Value{ .form };
    switch (form) {
        0x01 => v.num = cur.uint(u.addr_size as usize), // addr
        0x03 => v.str = block(cur, cur.u16_() as usize), // block2
        0x04 => v.str = block(cur, cur.u32_() as usize), // block4
        0x05 => v.num = cur.u16_(), // data2
        0x06 => v.num = cur.u32_(), // data4
        0x07 => v.num = cur.u64_(), // data8
        0x08 => v.str = cur.cstr(), // string
        0x09, 0x18 => v.str = block(cur, cur.uleb() as usize), // block / exprloc
        0x0a => v.str = block(cur, cur.u8_() as usize), // block1
        0x0b => v.num = cur.u8_(), // data1
        0x0c => v.num = cur.u8_(), // flag
        0x0d => v.num = #bit_cast(u64, cur.sleb()), // sdata
        0x0e => v.str = mem.cstr_at(s.str, cur.offset(u.offset_size) as usize), // strp
        0x0f => v.num = cur.uleb(), // udata
        0x10 => v.num = cur.offset(u.offset_size), // ref_addr
        0x11 => v.num = cur.u8_() as u64 + u.off as u64, // ref1：单元内的偏移，换成 .debug_info 里的绝对偏移
        0x12 => v.num = cur.u16_() as u64 + u.off as u64,
        0x13 => v.num = cur.u32_() as u64 + u.off as u64,
        0x14 => v.num = cur.u64_() + u.off as u64,
        0x15 => v.num = cur.uleb() + u.off as u64,
        0x16 => return read_form(cur, u, s, cur.uleb(), 0), // indirect
        0x17 => v.num = cur.offset(u.offset_size), // sec_offset
        0x19 => v.num = 1, // flag_present
        0x1a, 0x25, 0x26, 0x27, 0x28 => { // strx
            const idx = if (form == 0x1a) cur.uleb() else cur.uint((form - 0x24) as usize);
            v.num = idx;
            v.str = strx(u, s, idx);
        },
        0x1b, 0x29, 0x2a, 0x2b, 0x2c => v.num = if (form == 0x1b) cur.uleb() else cur.uint((form - 0x28) as usize), // addrx：下标，用的时候查 .debug_addr
        0x1c => cur.skip(4), // ref_sup4
        0x1d => cur.skip(u.offset_size as usize), // strp_sup
        0x1e => cur.skip(16), // data16
        0x1f => v.str = mem.cstr_at(s.line_str, cur.offset(u.offset_size) as usize), // line_strp
        0x20 => cur.skip(8), // ref_sig8
        0x21 => v.num = #bit_cast(u64, implicit), // implicit_const
        0x22, 0x23 => v.num = cur.uleb(), // loclistx / rnglistx
        0x24 => cur.skip(8), // ref_sup8
        else => cur.bad = true,
    }
    return v;
}

// DWARF 5 的索引相对当前编译单元的位置列表偏移表。限制在本贡献范围内，不能读到下一张表。
fn location_list(data: []const u8, base: u64, index: u64, size: u8, width: u8, order: mem.Endian) []const u8 {
    if (size != 4 and size != 8) return "";
    const header: usize = if (size == 4) 12 else 20;
    if (base < header or base > data.len) return "";
    const start = base as usize;
    var cur = Cursor{ .order, .b = data, .at = start - header };
    if (size == 8 and cur.u32_() != 0xffffffff) return "";
    const length = cur.offset(size);
    if (length < 8 or length - 8 > data.len - start) return "";
    if (cur.u16_() != 5 or cur.u8_() != width or cur.u8_() != 0) return "";
    const count = cur.u32_() as u64;
    if (index >= count or count * size > length - 8) return "";
    cur.at = start + (index * size) as usize;
    const relative = cur.offset(size);
    if (cur.bad or relative < count * size or relative >= length - 8) return "";
    return data[start + relative as usize .. start + (length - 8) as usize];
}

fn indexed_addr(data: []const u8, base: u64, index: u64, width: u8, order: mem.Endian) ?u64 {
    if (width == 0 or width > 8 or base > data.len or index >= (data.len - base) / width) return null;
    var c = Cursor{ .order, .b = data, .at = (base + index * width) as usize };
    return c.uint(width);
}

fn location_v5(
    data: []const u8, offset: u64, width: u8, initial: u64, pc: u64, order: mem.Endian = .little,
    addresses: []const u8 = "", addr_base: u64 = 0
) []const u8 {
    if (offset >= data.len or (width != 4 and width != 8)) return "";
    var cur = Cursor{ .order, .b = data, .at = offset as usize };
    var base = initial;
    var fallback: []const u8 = "";
    while (!cur.eof()) {
        const kind = cur.u8_();
        var lo: u64 = 0;
        var hi: u64 = 0;
        switch (kind) {
            0 => return fallback,
            1 => { // DW_LLE_base_addressx
                base = indexed_addr(addresses, addr_base, cur.uleb(), width, order) ?? return "";
                if (cur.bad) return "";
                continue;
            },
            2, 3 => { // DW_LLE_startx_endx、DW_LLE_startx_length
                lo = indexed_addr(addresses, addr_base, cur.uleb(), width, order) ?? return "";
                hi = if (kind == 2) indexed_addr(addresses, addr_base, cur.uleb(), width, order) ?? return ""
                    else #checked_add(lo, cur.uleb()) ?? return "";
            },
            4 => { // DW_LLE_offset_pair
                lo = #checked_add(base, cur.uleb()) ?? return "";
                hi = #checked_add(base, cur.uleb()) ?? return "";
            },
            5 => {}, // DW_LLE_default_location
            6 => {
                base = cur.uint(width);
                if (cur.bad) return "";
                continue;
            },
            7, 8 => {
                lo = cur.uint(width);
                hi = if (kind == 7) cur.uint(width) else (#checked_add(lo, cur.uleb()) ?? return "");
            },
            else => return "",
        }
        const size = cur.uleb();
        if (cur.bad or hi < lo or size > data.len - cur.at) return "";
        const expr = block(&cur, size as usize);
        if (kind == 5) fallback = expr else if (pc >= lo and pc < hi) return expr;
    }
    return "";
}

// DWARF 4 §2.6.2。范围相对编译单元的 low_pc 或最近一次基址选择，结束地址不包含在内。
// 不完整的记录和空洞不提供变量，不能沿用上一区间的寄存器。
fn location_at(
    data: []const u8, offset: u64, width: u8, initial: u64, pc: u64, order: mem.Endian = .little
) []const u8 {
    if (offset >= data.len or (width != 4 and width != 8)) return "";
    var cur = Cursor{ .order, .b = data, .at = offset as usize };
    const marker: u64 = if (width == 8) 0xffffffffffffffff else 0xffffffff;
    var base = initial;
    while (!cur.eof()) {
        const lo = cur.uint(width);
        const hi = cur.uint(width);
        if (cur.bad or (lo == 0 and hi == 0)) break;
        if (lo == marker) {
            base = hi;
            continue;
        }
        const n = cur.u16_();
        const expr = block(&cur, n);
        if (cur.bad or hi < lo or hi > marker - base) return "";
        if (pc >= base and pc - base >= lo and pc - base < hi) return expr;
    }
    return "";
}

// 取 n 字节的块（表达式）：切片指回段里
fn block(cur: *Cursor, n: usize) []const u8 {
    const at = cur.at;
    cur.skip(n);
    if (cur.bad or at + n > cur.b.len) return "";
    return cur.b[at .. at + n];
}

fn strx(u: *const Unit, s: Sections, idx: u64) []const u8 {
    const osz = u.offset_size as usize;
    const at = u.str_offsets_base as usize + idx as usize * osz;
    if (at + osz > s.str_offsets.len) return "";
    const off = if (osz == 8) mem.read_ordered(u64, s.str_offsets[at..].ptr, s.order)
        else mem.read_ordered(u32, s.str_offsets[at..].ptr, s.order) as u64;
    return mem.cstr_at(s.str, off as usize);
}

fn addrx(u: *const Unit, s: Sections, idx: u64) u64 {
    return indexed_addr(s.addr, u.addr_base, idx, u.addr_size, s.order) ?? 0;
}

fn is_addr_form(form: u64) bool {
    return form == 0x01 or form == 0x1b or (form >= 0x29 and form <= 0x2c);
}

// 地址类的值（addr 或 addrx）
fn addr_value(u: *const Unit, s: Sections, v: Value) u64 {
    return if (v.form == 0x01) v.num else if (is_addr_form(v.form)) addrx(u, s, v.num) else v.num;
}

// 根 DIE（compile_unit）：名字、目录、地址范围、行号程序的位置，以及各个 _base
fn read_root(u: *Unit, s: Sections) void {
    var cur = Cursor{ .order = s.order, .b = s.info, .at = u.die_start };
    const code = cur.uleb();
    if (code == 0 or code as usize > u.abbrevs.len) return;
    const ab = u.abbrevs[code as usize - 1];
    if (ab.tag != tag_compile_unit and ab.tag != 0x41 and ab.tag != 0x4a) return; // compile_unit / type_unit / skeleton_unit
    // 先把 base 找出来（strx、addrx 要用），再读别的
    var pass: u32 = 0;
    while (pass < 2) : (pass += 1) {
        var c = Cursor{ .order = s.order, .b = s.info, .at = cur.at };
        for at in ab.attrs {
            const v = read_form(&c, u, s, at.form, at.implicit);
            if (c.bad) return;
            if (pass == 0) {
                if (at.name == at_str_offsets_base) u.str_offsets_base = v.num;
                if (at.name == at_addr_base) u.addr_base = v.num;
                if (at.name == at_rnglists_base) u.rnglists_base = v.num;
                if (at.name == at_loclists_base) u.loclists_base = v.num;
            } else {
                switch (at.name) {
                    at_name => u.name = v.str,
                    at_comp_dir => u.comp_dir = v.str,
                    at_stmt_list => u.stmt_list = v.num,
                    at_low_pc => u.low_pc = addr_value(u, s, v),
                    at_high_pc => {
                        u.has_high = true;
                        u.high_pc = if (is_addr_form(v.form)) addr_value(u, s, v) else v.num + u.low_pc;
                    },
                    at_ranges => {
                        u.has_ranges = true;
                        u.ranges_form = v.form;
                        u.ranges_val = v.num;
                    },
                    else => {},
                }
            }
        }
    }
}

test "调试信息的节名：ELF 的 .debug_*，Mach-O 的 __debug_* 截到 16 个字节；每一节都放得进 Sections" {
    var buf: [32]u8 = undefined;
    try #expect(section_name(&buf, ".debug_", .str_offsets, buf.len) == ".debug_str_offsets");
    try #expect(section_name(&buf, "__debug_", .str_offsets, 16) == "__debug_str_offs");
    try #expect(section_name(&buf, "__debug_", .loclists, 16) == "__debug_loclists");
    try #expect(section_name(&buf, "__debug_", .info, 16) == "__debug_info");
    var s = Sections{};
    for i in [0..section_count) { s.put(i as Section, "x"); }
    try #expect(s.info.len + s.abbrev.len + s.str.len + s.line.len + s.line_str.len + s.loc.len + s.loclists.len
        + s.ranges.len + s.rnglists.len + s.addr.len + s.str_offsets.len == section_count);
}

test "DWARF：拒绝溢出的单元长度和跨单元的头" {
    const a = mem.c_allocator();
    try #expect_error(error.bad_dwarf, Dwarf.open(a, .{ .info = "\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff" }));
    try #expect_error(error.bad_dwarf, Dwarf.open(a, .{ .info = "\x04\x00\x00\x00\x05\x00\x01\x08\x00\x00\x00\x00" }));
}

test "DWARF：大端的三字节索引、位置列表和不受字节序影响的变长整数" {
    var c = Cursor{ .order = .big, .b = "\x12\x34\x56\xe5\x8e\x26" };
    try #expect(c.uint(3) == 0x123456);
    try #expect(c.uleb() == 624485 and !c.bad);
    const old = "\x00\x00\x00\x04\x00\x00\x00\x08\x00\x01\x50";
    try #expect(location_at(old, 0, 4, 0x1000, 0x1004, .big) == "\x50");
    const current = "\x07\x00\x00\x10\x04\x00\x00\x10\x08\x01\x50\x00";
    try #expect(location_v5(current, 0, 4, 0, 0x1007, .big) == "\x50");
    try #expect(location_v5(current, 0, 4, 0, 0x1008, .big).len == 0);
}

test "DWARF：序言终点只属于紧接着的一条行记录" {
    const prog = "\x0a\x01\x02\x04\x01\x00\x01\x01";
    const header = LineHeader{ .version = 5, .addr_size = 8, .prog, .opcode_base = 13 };
    var cur = Cursor{ .b = prog };
    var state = LineState{ .is_stmt = true };
    const first = Dwarf.next_row(header, &cur, &state) ?? unreachable;
    const second = Dwarf.next_row(header, &cur, &state) ?? unreachable;
    const end = Dwarf.next_row(header, &cur, &state) ?? unreachable;
    try #expect(first.address == 0 and first.prologue_end);
    try #expect(second.address == 4 and !second.prologue_end);
    try #expect(end.end_seq and !end.prologue_end and !cur.bad);
}

test "DWARF：位置列表索引按贡献区和地址表寻址，拒绝截断和越界" {
    // 小端 DWARF32，偏移表只有一个槽。第二个贡献区的字节不能成为本列表的一部分。
    const bytes = [_]u8{
        20, 0, 0, 0, 5, 0, 4, 0, 1, 0, 0, 0, 4, 0, 0, 0,
        1, 1, 4, 0, 6, 1, 0x55, 0, 0xff, 0xff,
    };
    const table = "\x00\x00\x00\x00\x00\x10\x00\x00\x00\x20\x00\x00";
    const list = location_list(&bytes, 12, 0, 4, 4, .little);
    try #expect(list.len == 8);
    try #expect(location_v5(list, 0, 4, 0, 0x2005, .little, table, 4) == "\x55");
    try #expect(location_v5(list, 0, 4, 0, 0x2006, .little, table, 4).len == 0);
    try #expect(location_v5(list, 0, 4, 0, 0x2000, .little, table, 8).len == 0);
    try #expect(location_list(&bytes, 12, 1, 4, 4, .little).len == 0);
    try #expect(location_list(bytes[0..23], 12, 0, 4, 4, .little).len == 0);
    try #expect(indexed_addr(table, 4, 0xffffffffffffffff, 4, .little) == null);
    // 大端 DWARF64，先按两个地址下标，再按起点下标加长度。
    const wide = [_]u8{
        255, 255, 255, 255, 0, 0, 0, 0, 0, 0, 0, 27,
        0, 5, 8, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 8,
        2, 0, 1, 1, 0x50, 3, 1, 4, 1, 0x51, 0,
    };
    const addrs = [_]u8{ 0, 0, 0, 0, 0, 0, 16, 0, 0, 0, 0, 0, 0, 0, 16, 8 };
    const wide_list = location_list(&wide, 20, 0, 8, 8, .big);
    try #expect(location_v5(wide_list, 0, 8, 0, 0x1007, .big, &addrs) == "\x50");
    try #expect(location_v5(wide_list, 0, 8, 0, 0x1008, .big, &addrs) == "\x51");
    try #expect(location_v5(wide_list, 0, 8, 0, 0x100c, .big, &addrs).len == 0);
}

test "DWARF：按指令地址选取变量位置，识别基址切换、缺口和截断" {
    const list = [_]u8{
        0, 0, 0, 0, 4, 0, 0, 0, 1, 0, 0x50,
        255, 255, 255, 255, 0, 0x20, 0, 0,
        4, 0, 0, 0, 8, 0, 0, 0, 2, 0, 0x91, 0x7c,
        0, 0, 0, 0, 0, 0, 0, 0,
    };
    try #expect(location_at(&list, 0, 4, 0x1000, 0x1000)[0] == 0x50);
    try #expect(location_at(&list, 0, 4, 0x1000, 0x1004).len == 0);
    try #expect(location_at(&list, 0, 4, 0x1000, 0x2007)[0] == 0x91);
    try #expect(location_at(&list, 0, 4, 0x1000, 0x2008).len == 0);
    try #expect(location_at(list[0..30], 0, 4, 0x1000, 0x2007).len == 0);
    try #expect(location_at(&list, 0xffffffffffffffff, 8, 0, 1).len == 0);
}

test "DWARF：区分寄存器值、帧偏移和寄存器相对地址" {
    var v = Dwarf.Var{ .name = "b", .type_ref = 1, .is_param = true };
    // Apple arm64 的 hello.add：a 在 fp - 4，b 在 sp + 8。
    try #expect(v.decode_in_frame(&.{ 0x91, 0x7c }, &.{0x9c}) and v.frame_cfa and v.fbreg == -4);
    try #expect(v.decode_in_frame(&.{ 0x91, 0x7c }, &.{0x56}) and !v.frame_cfa and v.base_reg.! == 6);
    try #expect(!v.decode_in_frame(&.{ 0x91, 0x7c }, &.{ 0x9c, 0x06 }));
    try #expect(v.decode(&.{ 0x91, 0x7c }) and v.reg == null and v.base_reg == null and v.address(0x1010).! == 0x100c);
    try #expect(v.decode(&.{ 0x8f, 8 }) and v.reg == null and v.base_reg.! == 31 and v.address(0x1000).! == 0x1008);
    try #expect(v.decode(&.{0x6d}) and v.reg.! == 29 and v.base_reg == null);
    try #expect(v.decode(&.{ 0x92, 29, 0xff, 0x7e }) and v.base_reg.! == 29 and v.fbreg == -129);
    try #expect(v.address(128) == null);
    try #expect(v.decode(&.{ 0x77, 1 }) and v.address(0xffffffffffffffff) == null);
    try #expect(!v.decode(&.{0x8f}) and !v.decode(&.{ 0x8f, 0x80 }) and !v.decode(&.{ 0x8f, 8, 0x9f }));
    try #expect(!v.decode(&.{ 0x90, 32 })
        and !v.decode(&.{ 0x8f, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 2 }));
}

test "DWARF：帧指针间接位置、截断和额外操作" {
    var v = Dwarf.Var{ .name = "current", .type_ref = 1, .is_param = false };
    try #expect(v.decode_in_frame(&.{ 0x91, 0x78, 0x06, 0x23, 0x80, 2 }, &.{0x56}));
    try #expect(v.base_reg.! == 6 and v.address(0x1000).! == 0xff8 and v.indirect.! == 256);
    try #expect(v.decode(&.{ 0x77, 8, 6 }) and v.indirect.! == 0);
    try #expect(v.decode(&.{ 0x91, 0 }) and v.indirect == null);
    try #expect(!v.decode(&.{ 0x91, 0, 6, 0x23 }));
    try #expect(!v.decode(&.{ 0x91, 0, 6, 0x23, 0x80 }));
    try #expect(!v.decode(&.{ 0x91, 0, 6, 0x23, 5, 6 }));
    try #expect(!v.decode(&.{ 0x56, 6 }));
}
