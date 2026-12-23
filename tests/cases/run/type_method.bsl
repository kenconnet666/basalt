// 值上的方法返回类型（comptime self）：链的末尾就是一个类型，不用外面再包一层类型函数
// #output: 3 Topic t_topic
// #output: 7 Pair t_pair
// #output: 5 9
// #output: true
import std.io;

const Col = struct {
    len: u32 = 0,

    pub fn length(self: Col, n: u32) Col {
        var c = self;
        c.len = n;
        return c;
    }
};

const Spec = struct {
    name: []const u8,
    upper: bool = false,

    pub fn loud(self: Spec) Spec {
        var s = self;
        s.upper = true;
        return s;
    }

    pub fn fields(comptime self: Spec, comptime fs: $F) type {
        comptime var out: [#fields(F).len]#StructField = undefined;
        comptime {
            for f, i in #fields(F), [0..) { out[i] = .{ .name = f.name, .type = if (self.upper) u64 else i32 }; }
        }
        return #Struct(&out);
    }

    pub fn repeat(comptime self: Spec, n: usize) usize {
        return self.name.len * n;
    }
};

fn table(name: []const u8) Spec {
    return .{ .name };
}

const topic_spec = comptime table("t_topic");
const Topic = topic_spec.fields(.{ .id = Col{}, .stars = Col{}.length(3) });
const Pair = table("t_pair").loud().fields(.{ .a = Col{}, .b = Col{} });

fn sum(p: Pair) u64 {
    return p.a + p.b;
}

fn made(p: *const table("x").fields(.{ .n = Col{} })) i32 {
    return p.n;
}

pub fn main() void {
    const t = Topic{ .id = 1, .stars = 2 };
    io.println($"{t.id + t.stars} {#type_name(Topic)} {topic_spec.name}");
    io.println($"{sum(.{ .a = 3, .b = 4 })} {#type_name(Pair)} {table("t_pair").name}");
    const Local = table("x").fields(.{ .n = Col{} });
    const l = Local{ .n = 5 };
    io.println($"{made(&l)} {table("abc").repeat(3)}");
    io.println($"{Local == table("x").fields(.{ .n = Col{} })}");
}
