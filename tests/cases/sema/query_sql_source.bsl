// 查询在 SQL 数据源上的编译期检查（selfhost/front/sema/query_sql.bsl）：字段名对着实体查，翻不了的写法报错
const Person = struct { id: i64, name: []const u8, age: ?i32 };

fn Src(E: type) type {
    return struct {
        pub const Entity = E;
        pub fn param(self: *const Src(E), v: $T) i64 {
            _ = self;
            return v as i64;
        }
        pub fn run_query(self: *const Src(E), tree: struct { nodes: []const u8 = &.{} }, params: []const i64, f: Fn(E) $R) R {
            _ = self;
            _ = tree;
            _ = params;
                    return undefined;
        }
    };
}

const State = enum(i32) {
    open = 1, done = 5,

    pub const DbType = i32;
};
const Rank = enum {
    low, high,

    pub const DbType = i64;

    pub fn to_db(self: Rank) i64 {
        return if (self == .low) 10 else 20;
    }
};
const Task = struct { id: i64, state: State, rank: Rank };

fn helper(x: i64) i64 { // 体不止一句 return：不内联，照旧翻不了（体是一句 return 的会内联成 SQL）
    const y = x + 1;
    return y;
}

const SqlFn = struct { any: []const u8 = "" };
const tpl = "md5($1)";

@SqlFn(.{ .any = "md5($1)" })
fn md5(s: []const u8) []const u8 {
    return s;
}

@SqlFn(.{ .any = tpl })
fn by_const(s: []const u8) []const u8 {
    return s;
}

fn uses() void {
    const nth: i64 = 1;
    const people = Src(Person){};
    const plain = [_]i64{ 1, 2 };
    const a = people.where(|p| => p.agee > 3).select(|p| => p); // #error(S012): Person has no field 'agee'
    const b = people.where(|p| => helper(p.id) > 3).select(|p| => p); // #error(S002): this can't be translated to SQL: helper(p.id)
    const d = people.join(people, |p0, p1| => p0.id == p1.id).join(people, |p0, p1, p2| => p0.id == p2.id).join(people, |p0, p1, p2, p3| => p0.id == p3.id).join(people, |p0, p1, p2, p3, p4| => p0.id == p4.id).join(people, |p0, p1, p2, p3, p4, p5| => p0.id == p5.id).join(people, |p0, p1, p2, p3, p4, p5, p6| => p0.id == p6.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7| => p0.id == p7.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8| => p0.id == p8.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9| => p0.id == p9.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10| => p0.id == p10.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11| => p0.id == p11.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12| => p0.id == p12.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13| => p0.id == p13.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14| => p0.id == p14.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14, p15| => p0.id == p15.id).join(people, |p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14, p15, p16| => p0.id == p16.id).select(|p0, p1, p2, p3, p4, p5, p6, p7, p8, p9, p10, p11, p12, p13, p14, p15, p16| => p0); // #error(S002): a query on a SQL source joins at most 15 other sources
    const e = people.join(plain, |p, q| => p.id == q).select(|p, q| => p); // #error(S002): a join on a SQL source takes another SQL source
    // ?? / if / % / 字符串和数的方法翻得了（basalt-query 的真库测试）；带捕获的 if 翻不了
    const g = people.where(|p| => (if (p.age) |v| v > 3 else false)).select(|p| => p); // #error(S002): this can't be translated to SQL
    // 嵌套投影是另一条查询：条件里不能读外层的行
    const h = people.select(|p| => .{ .kids = p.kids.where(|k| => k.name == p.name).select(|k| => k.id)}); // #error(S002): a nested projection runs as its own query and can't read the outer row's 'p'
    _ = h;
    // @SqlFn 的函数：不看体，参数照声明查；模板在翻译时就要，得是字面量
    const k1 = people.where(|p| => md5() == "x").select(|p| => p); // #error(S010): 'md5' takes 1 argument, got 0
    const k2 = people.where(|p| => md5(p.name, 1) == "x").select(|p| => p); // #error(S010): 'md5' takes 1 argument, got 2
    const k3 = people.where(|p| => md5(p.age) == "x").select(|p| => p); // #error(S002): expected []const u8, found i32
    const k4 = people.where(|p| => by_const(p.name) == "x").select(|p| => p); // #error(S002): the SQL of an @SqlFn function must be a string literal
    _ = k1;
    _ = k2;
    _ = k3;
    _ = k4;
    const k5 = people.where(|p| => p.id == 1 and md5(nth) == "x").select(|p| => p); // #error(S002): expected []const u8, found i64
    _ = k5;
    // select 里套着的对象按列拆开；嵌套投影要写在 select 的最外层
    const i = people.select(|p| => .{ .o = .{ .kids = p.kids.select(|k| => k.id)} }); // #error(S002): a nested projection goes at the top level of select
    _ = i;
    // 标量子查询的 at(i)：i 是整数字面量（主查询的计划在编译期定）
    const j = people.select(|p| => .{ .k = (p.kids.order_by(|k| => k.id).select(|k| => k.name)).at(nth) }); // #error(S002): this can't be translated to SQL: at(i) takes an integer literal
    _ = j;
    // 枚举的列和 .名字 比：成员名对着枚举查；自己写了 to_db 的不知道存成什么，要写全
    const tasks = Src(Task){};
    const n1 = tasks.where(|t| => t.state == .opne).select(|t| => t); // #error(S012): State has no member 'opne'
    const n2 = tasks.where(|t| => t.rank == .low).select(|t| => t); // #error(S002): this enum has its own to_db: write the member with its type
    _ = n1;
    _ = n2;
    _ = g;
    _ = a;
    _ = b;
    _ = d;
    _ = e;
}
