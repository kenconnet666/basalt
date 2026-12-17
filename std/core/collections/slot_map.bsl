//*
槽表（docs/std.md 第 1、5 节）：放进去拿到一个句柄（下标 + 代数），拿掉以后旧句柄失效（代数对不上），槽位回收再用。
实体、资源这种互相用句柄指着的：句柄能存起来，不怕指着的东西被删、被换成别的。放、拿、找都是 O(1)。
全 0（.{}）就是空的；要分配的方法收分配器。只给一个线程用。

    var meshes: SlotMap(Mesh) = .{};
    // 用完后调用 meshes.deinit(a)，提前返回也要释放。
    const h = try meshes.insert(a, mesh);
    if (meshes.get(h)) |m| …
    _ = meshes.remove(h);
*//

import std.core.mem;
import std.core.collections.list.{List};

// 句柄：下标和代数（槽每回收一次代数加一）；全 0 的句柄不指着任何东西
pub const Handle = struct {
    index: u32 = 0,
    generation: u32 = 0,
};

pub const SlotMap(T: type) = struct {
    slots: List(Slot(T)) = .{},
    free_head: u32 = 0xffffffff, // 空着的槽串成一串（没有是 max）
    count: usize = 0,

    pub fn deinit(self: *Self, a: mem.Allocator) void {
        self.slots.deinit(a);
        self.* = .{};
    }

    pub fn len(self: *const Self) usize {
        return self.count;
    }

    pub fn is_empty(self: *const Self) bool {
        return self.count == 0;
    }

    // 放进去，给回句柄
    pub fn insert(self: *Self, a: mem.Allocator, x: T) !Handle {
        if (self.free_head != 0xffffffff) {
            const i = self.free_head;
            const s = &self.slots.items[i];
            self.free_head = s.next_free;
            s.value = x;
            s.occupied = true;
            self.count += 1;
            return .{ .index = i, .generation = s.generation };
        }
        // 代数从 1 起：全 0 的句柄永远无效
        try self.slots.push(a, .{ .value = x, .generation = 1, .occupied = true });
        self.count += 1;
        return .{ .index = (self.slots.items.len - 1) as u32, .generation = 1 };
    }

    // 句柄指着的（拷一份；有 deinit 的不给拷，用 get_ptr）；失效了是 null
    pub fn get(self: *const Self, h: Handle) ?T {
        if (comptime #has_method(T, "deinit")) #compile_error($"SlotMap.get gives a copy, and {#type_name(T)} has a 'deinit' (the copy still belongs to the container): use get_ptr");
        const s = self.slot(h);
        if (s == null) return null;
        return s.value;
    }

    // 句柄指着的指针（能改；增删以后不能再用）；失效了是 null
    pub fn get_ptr(self: *const Self, h: Handle) ?*T {
        const s = self.slot(h);
        if (s == null) return null;
        return &s.value;
    }

    pub fn contains(self: *const Self, h: Handle) bool {
        return self.slot(h) != null;
    }

    // 拿掉，给回它的值；失效了是 null。之后这个句柄（和它的拷贝）都失效
    pub fn remove(self: *Self, h: Handle) ?T {
        const s = self.slot(h);
        if (s == null) return null;
        const x = s.value;
        s.occupied = false;
        s.generation +%= 1;
        if (s.generation == 0) s.generation = 1;
        s.next_free = self.free_head;
        self.free_head = h.index;
        self.count -= 1;
        return x;
    }

    // 遍历还在的：while (it.next()) |e| … e.handle … e.value
    pub fn iter(self: *const Self) SlotIter(T) {
        return .{ .map = self };
    }

    fn slot(self: *const Self, h: Handle) ?*Slot(T) {
        if (h.index >= self.slots.items.len) return null;
        const s = &self.slots.items[h.index];
        if (!s.occupied or s.generation != h.generation) return null;
        return s;
    }
};

pub const Slot(T: type) = struct {
    value: T = undefined,
    generation: u32 = 0,
    next_free: u32 = 0xffffffff,
    occupied: bool = false,
};

pub const SlotEntry(T: type) = struct {
    handle: Handle,
    value: *T,
};

pub const SlotIter(T: type) = struct {
    map: *const SlotMap(T),
    next_index: usize = 0,

    pub fn next(self: *Self) ?SlotEntry(T) {
        while (self.next_index < self.map.slots.items.len) {
            const i = self.next_index;
            self.next_index += 1;
            const s = &self.map.slots.items[i];
            if (s.occupied) return .{ .handle = .{ .index = i as u32, .generation = s.generation }, .value = &s.value };
        }
        return null;
    }
};
