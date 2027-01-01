// 查询在 SQL 数据源上的编译期检查（selfhost/front/sema/query_sql.bsl）：字段名对着实体查，翻不了的写法报错
import std.core.math;
import std.core.mem;
import std.core.time;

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

@SqlFn(.{ .any = "crc($1)" })
@also_called("digest")
pub fn checksum(s: []const u8) []const u8 {
    return s;
}

// 日期的 - 和 +（2026-12-30：以前当普通的减号写进 SQL）；调模块的函数写错了按平常的报
const Visit = struct { id: i64, at: time.DateTime, day: time.Date, seconds: i32 };

fn dates_in() void {
    const visits = Src(Visit){};
    const a = visits.where(|v| => v.at - v.at > time.Duration.from_hours(1)).select(|v| => v); // #error(S002): 'earlier.seconds_until(later)'
    const b = visits.where(|v| => v.at + time.Duration.from_secs(v.seconds as u64) > v.at).select(|v| => v); // #error(S002): 't.add_seconds(row.seconds)'
    const c = visits.where(|v| => mem.dupe_text(v.day) == 1).select(|v| => v); // #error(S012): module 'mem' has no 'dupe_text'
    const d = visits.where(|v| => math.lerp(v.id) == 1).select(|v| => v); // #error(S010): 'math.lerp' takes 3 arguments, got 1
    _ = .{ a, b, c, d };
}

fn uses() void {
    const nth: i64 = 1;
    const people = Src(Person){};
    const plain = [_]i64{ 1, 2 };
    const a = people.where(|p| => p.agee > 3).select(|p| => p); // #error(S012): Person has no field 'agee'
    const b = people.where(|p| => helper(p.id) > 3).select(|p| => p); // #error(S002): this can't be translated to SQL: helper(p.id)
    const e = people.join(plain, |p, q| => p.id == q).select(|p, q| => p); // #error(S002): a join on a SQL source takes another SQL source
    const e2 = people.join(Person, |p, q| => p.id == q.id).select(|p, q| => p); // #error(S002): a table goes through the session, 'join(db.from(Person), …)'
    // ?? / if / % / 字符串和数的方法翻得了（basalt-query 的真库测试）；带捕获的 if 翻不了
    const g = people.where(|p| => (if (p.age) |*v| v.* > 3 else false)).select(|p| => p); // #error(S002): this can't be translated to SQL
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
    const i0 = people.select(|p| => .{ .kids = p.kids.select(|k| => k.id).to_list() }); // #error(S002): leave out '.to_list()': the related rows come along
    _ = i0;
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
    // 翻不成 SQL 的调用：库里有同一件事的函数就说它；这个类型上没有的方法说这里叫什么
    const w1 = people.where(|p| => p.name.digest() == "x").select(|p| => p); // #error(S002): p.name.digest(); in a query it's 'checksum(…)'
    const w2 = people.where(|p| => p.name.substring(1, 2) == "x").select(|p| => p); // #error(S002): []const u8 has no method 'substring': a part of it is written 'xs[from..to]'
    // 走两层：从那头的表开始写；外面的变量自己出过错的不接着报
    const w3 = people.where(|p| => p.kids.flat_map(|k| => k.toys).count() > 1).select(|p| => p); // #error(S002): for rows two steps away, start from their table
    const broken = nowhere(); // #error(S001): unknown function 'nowhere'
    const w4 = people.where(|p| => broken.any(|x| => x.id == p.id)).select(|p| => p);
    // 分组后面写成别的库里的名字：先说名字，不怪前面的键；几列的键没写 select 的说要写
    const w5 = people.group_by(|p| => .{ .a = p.age, .n = p.name }).having(|g| => g.count() > 1).select(|g| => g.key.n); // #error(S012): a query has no method 'having'; here it's where
    const w6 = people.group_by(|p| => .{ .a = p.age, .n = p.name }); // #error(S002): groups by several columns need a 'select' that says what each row is
    const w7 = people.group_by(|p| => .{ .a = p.age, .n = p.name }).select(|g| => .{ .k = g.key }); // #error(S002): a key of several columns is read a column at a time: g.key.a
    _ = .{ w5, w6, w7 };
    _ = w1;
    _ = w2;
    _ = w3;
    _ = w4;
    _ = g;
    _ = a;
    _ = b;
    _ = e;
}
