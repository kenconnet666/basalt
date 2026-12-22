// 类型函数里的 #fields 总要拿到全部字段：
// - 类型甲的字段绕一圈用到类型乙，乙的方法签名里的类型函数又要 #fields(甲)：等甲解析完再定签名，拿到的不是残缺的；
// - ?*const Patch(…) 这种指针指着的类型本来只建对象，类型函数体里用到的类型照样要解析全
// #output: a b handler 
// #output: x=7
// #output: later=3
import std.io;

fn Names(T: type) type {
    comptime var out: [#fields(T).len]#StructField = undefined;
    for f, i in #fields(T), [0..) { out[i] = .{ .name = f.name, .type = i32, .default = 0 }; }
    return #Struct(out[0..]);
}

const Attrs = struct {
    a: i32 = 0,
    b: i32 = 0,
    handler: Handler = .{}
};

const Handler = struct { context: Context = .{}, x: i32 = 7 };

const Context = struct {
    depth: i32 = 0,

    fn merge(_: *const Context, more: Names(Attrs)) void {
        for f in #fields(#TypeOf(more)) { io.print($"{f.name} "); }
        io.println("");
    }
};

const Widget = struct { part: ?*const Names(Later) = null };

const Later = struct { x: i32, y: i32, z: i32 };

pub fn main() void {
    const attrs = Attrs{ .a = 1 };
    attrs.handler.context.merge(.{ .a = 1, .handler = 2 });
    io.println($"x={attrs.handler.x}");
    const w = Widget{ .part = &.{ .z = 3 } };
    io.println($"later={w.part.!.z}");
}
