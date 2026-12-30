//*
从一个类型造另一个类型的几个函数（std.core.types；syntax.md 第 16.2 节，照 TypeScript 的那一套）。都在编译期跑，不留代码：

    const Patch = types.Partial(User);                      // 每个字段都能不写：{ name: ?[]const u8 = null, … }
    const Card = types.Pick(User, &.{ "id", "name" });      // 只要这几个
    const NewUser = types.Omit(User, &.{ "id" });           // 除了这几个
    const Row = types.Merge(User, Stats);                   // 两个的字段合在一起，同名的用后一个的
    const Column = types.KeyOf(User);                       // 字段名的枚举：.id、.name
    fn serve(o: types.FieldType(Command, "serve")) void     // 一个字段、联合的一种带着的东西的类型
    var args: types.ArgsOf(F) = undefined;                  // 函数的参数排成的元组，配 #call(f, args)
    const Pair = types.TupleOf(&.{ u8, f32 });              // 一串类型排成的元组：.{ u8, f32 }

字段的类型、默认值、属性原样抄过去；名字写错了是编译错误，说有哪些。返回的是没有方法的结构体。函数的返回类型是内建的 #return_type(F)。
*//

/// 每个字段都变成可空的、默认是 null（本来就可空的不再套一层）：改一部分的请求、逐层盖上去的配置
pub fn Partial(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    for f, i in #fields(T), [0..) {
        fs[i] = f;
        fs[i].type = if (#type_kind(f.type) == .optional) f.type else ?f.type;
        fs[i].default = null;
    }
    return #Struct(&fs);
}

/// 反过来：可空的字段去掉那一层，都得写（默认值也去掉）
pub fn Required(T: type) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    for f, i in #fields(T), [0..) {
        fs[i] = .{ .name = f.name, .type = if (#type_kind(f.type) == .optional) #elem(f.type) else f.type };
    }
    return #Struct(&fs);
}

/// 只要 names 里的，照 names 的顺序
pub fn Pick(T: type, comptime names: []const []const u8) type {
    comptime var fs: [names.len]#StructField = undefined;
    for name, i in names, [0..) { fs[i] = field(T, name); }
    return #Struct(&fs);
}

/// 除了 names 里的
pub fn Omit(T: type, comptime names: []const []const u8) type {
    comptime var fs: [#fields(T).len]#StructField = undefined;
    comptime var n: usize = 0;
    for name in names { _ = field(T, name); } // 写错的名字要说
    for f in #fields(T) {
        if (listed(names, f.name)) continue;
        fs[n] = f;
        n += 1;
    }
    return #Struct(fs[0..n]);
}

/// A 的字段接上 B 的；两边都有的名字用 B 的（位置还在 A 的那里）
pub fn Merge(A: type, B: type) type {
    comptime var fs: [#fields(A).len + #fields(B).len]#StructField = undefined;
    comptime var n: usize = 0;
    for f in #fields(A) {
        fs[n] = if (#has_field(B, f.name)) field(B, f.name) else f;
        n += 1;
    }
    for f in #fields(B) {
        if (#has_field(A, f.name)) continue;
        fs[n] = f;
        n += 1;
    }
    return #Struct(fs[0..n]);
}

/// 字段名做成的枚举（联合的是变体名）：列名、排序的键
pub fn KeyOf(T: type) type {
    comptime var ms: [#fields(T).len]#EnumField = undefined;
    for f, i in #fields(T), [0..) { ms[i] = .{ .name = f.name, .value = i as i64 }; }
    return #Enum(&ms);
}

/// 字段 name 的类型；联合的是那一种带着的东西（不带的是 void）
pub fn FieldType(T: type, comptime name: []const u8) type {
    return field(T, name).type;
}

/// 函数 F（也可以是它的类型）的参数排成的元组：一个个填好再 #call(f, args)
pub fn ArgsOf(F: type) type {
    comptime var fs: [#params(F).len]#StructField = undefined;
    for p, i in #params(F), [0..) { fs[i] = .{ .name = comptime $"{i}", .type = p.type }; }
    return #Struct(&fs);
}

/// T 是不是元组（.{ A, B }，元素没有名字）；空的 .{} 不算。编译期问：if (comptime types.is_tuple(T)) …
pub fn is_tuple(T: type) bool {
    if (#type_kind(T) != .struct_) return false;
    for f in #fields(T) { return f.name[0] in ['0'..'9']; }
    return false;
}

/// 一串类型排成的元组：TupleOf(&.{ u8, f32 }) 就是 .{ u8, f32 }；这串可以是编译期算出来的（按组件表生成存储）
pub fn TupleOf(comptime list: []const type) type {
    comptime var fs: [list.len]#StructField = undefined;
    for T, i in list, [0..) { fs[i] = .{ .name = comptime $"{i}", .type = T }; }
    return #Struct(&fs);
}

fn listed(names: []const []const u8, name: []const u8) bool {
    for x in names { if (x == name) return true; }
    return false;
}

// 叫 name 的那个字段；没有的话说有哪些
fn field(T: type, name: []const u8) #StructField {
    for f in #fields(T) { if (f.name == name) return f; }
    #compile_error($"{#type_name(T)} has no field '{name}': it has {comptime names_of(T)}");
}

fn names_of(T: type) []const u8 {
    comptime var all: []const u8 = "";
    for f, i in #fields(T), [0..) { comptime { all = all ++ (if (i == 0) "" else ", ") ++ f.name; } }
    return all;
}

test const Account = struct { id: u32, name: []const u8, note: ?[]const u8 = null, level: u8 = 3 };
test const Extra = struct { level: u16 = 9, seen: i64 = 0 };
test const Command = union(enum) { serve: struct { port: u16 = 80 }, stop };

test "Partial、Required：可空和不可空，默认值" {
    const p = Partial(Account){ .name = "a" };
    try #expect(p.id == null and p.name.! == "a" and p.note == null and p.level == null);
    try #expect(FieldType(Partial(Account), "note") == ?[]const u8);
    const r = Required(Account){ .id = 1, .name = "b", .note = "c", .level = 2 };
    try #expect(r.note == "c" and FieldType(Required(Account), "note") == []const u8);
}

test "Pick、Omit、Merge：留哪些字段，默认值跟着走" {
    const c = Pick(Account, &.{ "level", "id" }){ .id = 7 };
    try #expect(c.level == 3 and #fields(#TypeOf(c)).len == 2 and #fields(#TypeOf(c))[0].name == "level");
    const n = Omit(Account, &.{"id"}){ .name = "x" };
    try #expect(!#has_field(#TypeOf(n), "id") and n.level == 3 and #fields(#TypeOf(n)).len == 3);
    const m = Merge(Account, Extra){ .id = 1, .name = "y" };
    try #expect(m.level == 9 and #TypeOf(m.level) == u16 and m.seen == 0 and #fields(#TypeOf(m)).len == 5);
}

test "KeyOf、FieldType、ArgsOf" {
    const k: KeyOf(Account) = .note;
    try #expect(#tag_name(k) == "note" and k as u32 == 2);
    const o = FieldType(Command, "serve"){};
    try #expect(o.port == 80 and FieldType(Command, "stop") == void);
    const add = |a: i32, b: i64| => a as i64 + b;
    var args: ArgsOf(#TypeOf(add)) = undefined;
    args.0 = 3;
    args.1 = 4;
    try #expect(#call(add, args) == 7);
}
