// 调用栈里的一帧（符号读取的统一结果：PDB、DWARF 都给这个）
import std.core.collections.{RawList};

// 只存在于调试信息里。状态号的作用域是对应协程的恢复函数。

pub const Frame = struct {
    func: []const u8 = "",
    file: []const u8 = "",
    line: u32 = 0, // 0 = 没有行号
    site: usize = 0, // 内联调用在调试记录中的偏移。0 表示包含它的实体函数。
    inlined: bool = false, // 这一层是内联进去的函数（它的位置在 file:line，它的调用者在下一帧）
};

// 编译器造的转接函数（给 C 的入口、*fn 的转接，selfhost/llvm/cabi.bsl 的 c_thunk）没有对应的源码：和它转接的函数在一起时去掉这一层，
// 只剩它时留着名字。frames 从 first 起是同一个地址的各层
pub fn drop_thunks(frames: *RawList(Frame), first: usize) void {
    const mark = "[thunk] ";
    var n = first;
    for i in [first..frames.items.len) {
        const f = frames.items[i];
        if (f.func.starts_with(mark)) continue;
        frames.items[n] = f;
        n += 1;
    }
    if (n == first and frames.items.len > first) {
        const only = &frames.items[first];
        only.func = only.func[mark.len..];
        n += 1;
    }
    frames.items = frames.items[0..n];
}

// 地址加带符号的字节偏移。调试记录可能来自损坏的文件，禁止回绕到地址空间另一端。
pub fn offset_address(base: u64, delta: i64) ?u64 {
    if (delta < 0) return #checked_sub(base, (0 as u64) -% #bit_cast(u64, delta));
    return #checked_add(base, delta as u64);
}

// 类型的描述（PDB 的 TPI、DWARF 的类型 DIE 都给这个；调试器按它显示变量的值）
pub const TypeKind = enum { signed, unsigned, float, boolean, pointer, aggregate, array, enumeration, other };
pub const TypeInfo = struct {
    name: []const u8,
    size: u32,
    kind: TypeKind,
    target: u32 = 0,
    is_reference: bool = false
};
pub const Field = struct { name: []const u8, type_index: u32, offset: u32 };

// 词法块按先序排列，编号从 1 开始，0 是函数本身。坐标相对函数起点，右端不含。
// 变量按块号分组。DWARF 和 CodeView 按同一顺序开闭作用域，不需要递归遍历。
// site 指向函数内去重的被内联函数表。同一函数展开多次，各有独立的块和调用行。
pub const InlineSite = struct { origin: u32, call_line: u32 };
pub const Block = struct { parent: u32 = 0, begin: u64, end: u64, site: ?InlineSite = null };
pub const Scopes = struct {
    blocks: []const Block,
    active: u32 = 0,
    seen: u32 = 0,

    pub const Event = union(enum) { enter: Block, leave: Block };

    pub fn init(blocks: []const Block, extent: u64) !Scopes {
        var active: u32 = 0;
        for block, i in blocks, [0..) {
            if (block.site) |site| if (site.call_line == 0) return error.invalid_range;
            if (block.parent > i or block.begin >= block.end or block.end > extent) return error.invalid_range;
            while (active != block.parent) {
                if (active == 0) return error.invalid_range;
                const last = blocks[active - 1];
                if (block.begin < last.end) return error.invalid_range;
                active = last.parent;
            }
            if (active != 0) {
                const outer = blocks[active - 1];
                if (block.begin < outer.begin or block.end > outer.end) return error.invalid_range;
            }
            active = (i + 1) as u32;
        }
        return .{ .blocks };
    }

    // 按递增的指令位置查询最内层词法块。调用前后的 seen 界定本次经过的所有块，
    // 同地址开始的多层内联也逐一访问。和按变量编号遍历的 next 使用不同实例。
    pub fn at(self: *Scopes, offset: u64) u32 {
        while (self.seen < self.blocks.len and self.blocks[self.seen].begin <= offset) {
            self.seen += 1;
            self.active = self.seen;
        }
        while (self.active != 0 and self.blocks[self.active - 1].end <= offset) {
            self.active = self.blocks[self.active - 1].parent;
        }
        return self.active;
    }

    // 每次只发一个事件。到达变量所属的块时返回 null，末尾传 null 收齐各层的结束记录。
    pub fn next(self: *Scopes, target: ?u32) !?Event {
        if (target != null) {
            if (target < self.seen or target > self.blocks.len) return error.invalid_range;
            if (target == self.seen) return null;
            const block = self.blocks[self.seen];
            if (self.active == block.parent) {
                self.seen += 1;
                self.active = self.seen;
                return .{ .enter = block };
            }
        } else {
            if (self.seen != self.blocks.len) return error.invalid_range;
            if (self.active == 0) return null;
        }
        const last = self.blocks[self.active - 1];
        self.active = last.parent;
        return .{ .leave = last };
    }
};
