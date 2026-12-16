// 对象文件的局部数据布局。按依赖顺序描述值类型，成员只能引用已经完成的类型。
// 这里只计算 x64 的自然对齐布局，参数与返回值的 ABI 分类仍由调用方处理。
import std.core.mem;

pub const Error = error{ out_of_memory, invalid_object };

pub const Type = union(enum) {
    i8, u8, i16, u16, i32, u32, i64, u64,
    composite: u32,

    pub fn width(self: Type) u8 {
        return switch (self) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .i32, .u32 => 4,
            .i64, .u64 => 8,
            .composite => unreachable,
        };
    }

    pub fn signed(self: Type) bool {
        return switch (self) {
            .i8, .i16, .i32, .i64 => true,
            .composite => unreachable,
            else => false,
        };
    }

    pub fn layout(self: Type, types: []const Layout) Error!Size {
        if (self == .composite) {
            if (self.composite >= types.len) return error.invalid_object;
            return types[self.composite].size;
        }
        return .{ .bytes = self.width(), .alignment = self.width() };
    }
};

pub const Member = struct { name: []const u8, ty: Type };
pub const Record = struct { name: []const u8, fields: []const Member };
pub const Array = struct { element: Type, count: u32 };
pub const Definition = union(enum) { structure: Record, overlay: Record, array: Array };
pub const Size = struct { bytes: u32, alignment: u32 };
pub const Layout = struct {
    size: Size,
    offsets: []const u32 = &.{},
};

pub fn valid_name(s: []const u8) bool {
    return s.len != 0 and s.len <= 65488 and s.index_of_byte(0) == null;
}

fn aligned(bytes: u32, alignment: u32) Error!u32 {
    if (bytes > 0xffffffff - (alignment - 1)) return error.invalid_object;
    return mem.align_forward(bytes, alignment) as u32;
}

pub fn resolve(arena: *mem.Arena, defs: []const Definition) Error![]const Layout {
    const a = arena.allocator();
    const types = mem.alloc(a, Layout, defs.len) catch |err| return err;
    var names = arena.map([]const u8, bool);
    for def, i in defs, [0..) {
        if (def == .array) {
            const elem = def.array.element.layout(types[0..i]) catch |err| return err;
            const bytes = #checked_mul(elem.bytes, def.array.count) orelse return error.invalid_object;
            if (bytes == 0) return error.invalid_object;
            types[i] = .{ .size = .{ .bytes, .alignment = elem.alignment } };
            continue;
        }
        const record = if (def == .structure) def.structure else def.overlay;
        if (!valid_name(record.name) or record.fields.len == 0 or record.fields.len > 65535) return error.invalid_object;
        const offsets = mem.alloc(a, u32, record.fields.len) catch |err| return err;
        var size = Size{ .bytes = 0, .alignment = 1 };
        names.clear();
        for field, j in record.fields, [0..) {
            if (!valid_name(field.name) or names.contains(field.name)) return error.invalid_object;
            names.put(field.name, true) catch |err| return err;
            const part = field.ty.layout(types[0..i]) catch |err| return err;
            const at = if (def == .overlay) 0 else aligned(size.bytes, part.alignment) catch |err| return err;
            offsets[j] = at;
            const end = #checked_add(at, part.bytes) orelse return error.invalid_object;
            size.bytes = #max(size.bytes, end);
            size.alignment = #max(size.alignment, part.alignment);
        }
        size.bytes = aligned(size.bytes, size.alignment) catch |err| return err;
        types[i] = .{ .size, .offsets };
    }
    return types;
}
