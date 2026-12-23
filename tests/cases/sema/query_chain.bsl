// 链式查询（SQL 数据源上的子句链，编译器拼成查询）写错的地方：同一条查询里 lambda 的参数名要一样、then_by 紧跟 order_by、
// （select 后面再接子句是派生表：在投影的结果上再查）
const Tree = struct { nodes: []const u8 };
const Person = struct { id: i64, name: []const u8 };

fn Src(T: type) type {
    return struct {
        pub const Entity = T;
        pub fn param(self: Src(T), v: $V) i64 {
            _ = self;
            _ = v;
            return 0;
        }
        pub fn run_query(self: Src(T), tree: $Tr, params: $P, f: Fn(T) $R) R {
            _ = self;
            _ = tree;
            _ = params;
            _ = f;
            return undefined;
        }
    };
}

fn uses() void {
    const people = Src(Person){};
    const a = people.where(|p| => p.id > 1).select(|x| => x.name); // #error(S002): the lambdas of one query name the range variable the same: 'p'
    const c = people.then_by(|p| => p.id).select(|p| => p); // #error(S002): 'then_by' adds a key to an 'order_by' right before it
    // `_` 是用不到的那张表：不算名字不一样，名字由后面起了名的 lambda 定
    const e = people.where(|_| => 1 == 1).order_by(|p| => p.id).select(|x| => x.name); // #error(S002): the lambdas of one query name the range variable the same: 'p'
    _ = e;
    _ = a;
    _ = c;
}
