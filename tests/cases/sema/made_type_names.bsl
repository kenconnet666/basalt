// @also_called 跟着 #fields 到照它造的类型里：写了别处的叫法照样说得出这里叫什么（2027-01-01）
const Rules = struct {
    @also_called("font_variant_numeric") tabular_nums: ?bool = null,
    width: ?u32 = null,
};

fn More(R: type) type {
    const rules = #fields(R);
    var out: [rules.len + 1]#StructField = undefined;
    for f, i in rules, [0..) { out[i] = f; }
    out[rules.len] = .{ .name = "hover", .type = ?R, .default = null };
    return #Struct(&out);
}

const Style = More(Rules);

pub fn main() void {
    const s = Style{ .font_variant_numeric = true }; // #error(S012): did you mean 'tabular_nums'?
    _ = s;
}
