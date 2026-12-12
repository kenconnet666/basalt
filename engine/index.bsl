// 用 basalt 重写的 C++ 引擎模块（L7）。移植一个就在这里导出一个；文件按引擎的目录放（text/ 是 C++ 的 src/text/buffer/……，
// core/ 是 src/core/ 下的 math、data 里的），
// 转出的名字是最后一段：别的包写 import engine.diff

pub import .text.diff;
pub import .text.sum_tree;
pub import .text.patch;
pub import .text.rope;
pub import .text.selection;
pub import .text.buffer;
pub import .core.math;
pub import .core.svg_path;
pub import .core.tri_mesh;
