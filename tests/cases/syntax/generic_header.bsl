// 尖括号里的类型参数：说这里怎么写，带改法（整个头换成 $T、where，见 selfhost 的 rewrite 测试）
fn first<T>(xs: []const T) T { // #error(P001): type parameters are ordinary parameters here
    return xs[0];
}

fn total<T: Shape>(items: []const T) f64 { // #error(P001): type parameters are ordinary parameters here
    return 0;
}
