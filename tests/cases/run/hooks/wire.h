// 给 basalt 调的：接线（wire.cpp）和纯 C 的那边（use.c）
#ifndef WIRE_H
#define WIRE_H
#ifdef __cplusplus
extern "C" {
#endif

long long wire_library(int n);
long long wire_stl(void);
int c_side(void);
int c_more(void);

#ifdef __cplusplus
}
#endif
#endif
