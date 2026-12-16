//*
对象池（docs/std.md 第 5 节）：同样大小的 T。destroy 放回来的格子串成空闲链表，create 先用它们；
内存按块从后备分配器要（每块的格子数翻倍），deinit 一次全还掉。只给一个线程用。

    var nodes = mem.Pool(Node).init(a);
    // 用完后调用 nodes.deinit()，提前返回也要释放。
    const n = try nodes.create();
*//

// 空着的格子：开头放下一个空格子的指针（所以格子至少一个指针大）
const FreeSlot = struct { next: ?*FreeSlot };

// 块的头：块串成链表（最新的在前），后面是格子
const Block = struct {
    next: ?*Block,
    size: usize, // 整块的大小（含头）
};

const first_slots: usize = 64;

pub const Pool(T: type) = struct {
    backing: Allocator,
    free_slots: ?*FreeSlot = null,
    blocks: ?*Block = null,
    used: usize = 0, // 最新那块用到哪（从块的开头算，含头）

    pub fn init(backing: Allocator) Self {
        return .{ .backing = backing };
    }

    // 全还给后备分配器（create 出去的都不能再用）
    pub fn deinit(self: *Self) void {
        var it = self.blocks;
        while (it) |block| {
            it = block.next;
            self.backing.free(block as [*]u8, block.size, Self.slot_align());
        }
        self.blocks = null;
        self.free_slots = null;
        self.used = 0;
    }

    // 一个 T（没初始化）；用完 destroy
    pub fn create(self: *Self) Error!*T {
        if (self.free_slots) |slot| {
            self.free_slots = slot.next;
            return slot as *T;
        }
        const size = Self.slot_size();
        if (self.blocks) |block| {
            if (block.size - self.used >= size) {
                const p = (block as [*]u8) + self.used;
                self.used += size;
                return p as *T;
            }
        }
        self.grow() catch |err| return err;
        return self.create();
    }

    // 放回 create 拿到的
    pub fn destroy(self: *Self, p: *T) void {
        const slot = p as *FreeSlot;
        slot.next = self.free_slots;
        self.free_slots = slot;
    }

    // 新的一块：格子数是上一块的两倍
    fn grow(self: *Self) Error!void {
        const head = align_forward(#size_of(Block), Self.slot_align());
        var slots = first_slots;
        if (self.blocks) |block| slots = (block.size - head) / Self.slot_size() * 2;
        const size = head + slots * Self.slot_size();
        const p = self.backing.alloc(size, Self.slot_align()) orelse return error.out_of_memory;
        const block = p as *Block;
        block.* = .{ .next = self.blocks, .size = size };
        self.blocks = block;
        self.used = head;
    }

    fn slot_align() usize {
        const a = #align_of(T);
        return if (a > #align_of(Block)) a else #align_of(Block);
    }

    fn slot_size() usize {
        const s = #size_of(T);
        return align_forward(if (s > #size_of(FreeSlot)) s else #size_of(FreeSlot), Self.slot_align());
    }
};
