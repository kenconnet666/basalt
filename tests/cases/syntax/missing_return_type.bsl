// 返回类型不能省（没有值写 void）：报一条，体照常解析（模糊测试找到过：以前把体当成了返回类型）
fn f() { // #error(P001): the return type
    return;
}

fn g() void {}
