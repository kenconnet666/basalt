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

fn helper(x: i64) i64 { // 体不止一句 return：不内联，照旧翻不了（体是一句 return 的会内联成 SQL）
    const y = x + 1;
    return y;
}

fn uses() void {
    const people = Src(Person){};
    const plain = [_]i64{ 1, 2 };
    const a = from p in people where p.agee > 3 select p; // #error(S012): 'Person' has no field 'agee'
    const b = from p in people where helper(p.id) > 3 select p; // #error(S002): this can't be translated to SQL: helper(p.id)
    const c = from p in people select p collect list(a); // #error(S002): this collector isn't supported on a SQL source
    const d = from p in people join q in people on p.id equals q.id join r in people on p.id equals r.id join s in people on p.id equals s.id select p; // #error(S002): a query on a SQL source joins at most two other sources so far
    const e = from p in people join q in plain on p.id equals q select p; // #error(S002): a join on a SQL source takes another SQL source
    // ?? / if / % / 字符串和数的方法翻得了（basalt-query 的真库测试）；带捕获的 if 翻不了
    const g = from p in people where (if (p.age) |v| v > 3 else false) select p; // #error(S002): this can't be translated to SQL
    // 嵌套投影是另一条查询：条件里不能读外层的行
    const h = from p in people select .{ .kids = from k in p.kids where k.name == p.name select k.id }; // #error(S002): a nested projection runs as its own query and can't read the outer row's 'p'
    _ = h;
    // select 里套着的对象按列拆开；嵌套投影要写在 select 的最外层
    const i = from p in people select .{ .o = .{ .kids = from k in p.kids select k.id } }; // #error(S002): a nested projection goes at the top level of select
    _ = i;
    // 标量子查询的 at(i)：i 是整数字面量（主查询的计划在编译期定）
    const nth: i64 = 1;
    const j = from p in people select .{ .k = (from k in p.kids orderby k.id select k.name).at(nth) }; // #error(S002): this can't be translated to SQL: at(i) takes an integer literal
    _ = j;
    _ = g;
    _ = a;
    _ = b;
    _ = c;
    _ = d;
    _ = e;
}
