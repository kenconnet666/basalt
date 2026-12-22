// decls.h 带进来的、同一个文件夹里的头文件：声明算这个模块的（总头文件 hb.h、SDL.h 这种）
#pragma once
typedef struct dc_more { int n; } dc_more;
int dc_more_count(const dc_more *m);
#define DC_MORE_LIMIT 7
