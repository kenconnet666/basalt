// @delegate 的编译期检查（syntax.md 第 12.2 节）：两个字段转发同一个名字、字段的类型没有这个方法、参数不对
const A = struct {
    pub fn go(self: *A) void {
        _ = self;
    }
};

const B = struct {
    pub fn go(self: *B) void {
        _ = self;
    }
};

const Both = struct {
    a: A @delegate(.{ .go }),
    b: B @delegate(.{ .go }), // #error(S003): both delegate 'go'
};

const Chosen = struct {
    a: A @delegate(.{ .go }),
    b: B @delegate(.{ .go }),

    pub fn go(self: *Chosen) void { // 自己写了一个：决定转给谁，不报
        self.b.go();
    }
};

const Missing = struct {
    a: A @delegate(.{ .stop }), // #error(S012): 'A' has no method 'stop' to delegate
};

const NotIface = struct {
    a: A @delegate(A), // #error(S025): takes an interface or '.{ .name, … }'
};

const Ptr = struct {
    a: *A @delegate(.{ .go }), // 经指针放着的也能转发
};

const Num = struct {
    n: u32 @delegate(.{ .go }), // #error(S025): delegates to a field whose type is a struct, union or enum
};

fn use(x: Both, c: Chosen, y: Missing, z: NotIface, p: *Ptr, k: Num) void {
    _ = x;
    _ = c;
    _ = y;
    _ = z;
    p.go();
    _ = k;
}
