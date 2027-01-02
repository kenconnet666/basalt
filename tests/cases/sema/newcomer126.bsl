// 照会用的人写“用反射自己做一个 MessagePack 编解码”撞出来的提示（2027-01-01）
const Shape = union(enum) { empty, circle: f32, name: []const u8 };

fn Inside(T: type) type {
    return #child(T); // #error(S001): unknown builtin '#child': what's inside a type is '#elem(T)': of a pointer, a slice, an array, a vector, '?T' and '!T' alike
}

fn size(v: $T) usize {
    return switch (v) {
        else => |x| #size_of(#TypeOf(x)), // #error(S002): '.empty' carries no value: code for any union goes through its variants, 'for f in #fields(T) { if (#tag_name(v) != f.name) continue;
    };
}

pub fn main() void {
    const a: Inside(?u32) = 1;
    _ = a;
    _ = size(Shape{ .circle = 1 });
}
