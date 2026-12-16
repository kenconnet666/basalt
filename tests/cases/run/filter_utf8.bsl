// #test
// #args: 筛选Δ
// #output: ok   名称筛选Δ
// #output: 1 passed, 0 failed
// 名字片段必须保留完整的 UTF-8；零项通过也要使本用例失败。
test "名称筛选Δ" {}

test "不应运行" {
    return error.wrong_filter;
}
