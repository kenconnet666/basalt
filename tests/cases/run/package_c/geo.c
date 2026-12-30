// geo.h 的实现（和 main.bsl 一起编）
#include "geo.h"
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>

struct geo_world { int n; };

int geo_counter = 10;

geo_vec geo_add(geo_vec a, geo_vec b) { return (geo_vec){a.x + b.x, a.y + b.y}; }
size_t geo_len(const char *s) { return strlen(s); }
int geo_apply(geo_cb f, int x) { return f(x); }
geo_world *geo_world_new(void) {
    geo_world *w = malloc(sizeof *w);
    if (w) w->n = 7;
    return w;
}
int geo_world_count(const geo_world *w) { return w->n; }
void geo_world_free(geo_world *w) { free(w); }
int geo_sum(int n, ...) {
    va_list ap;
    va_start(ap, n);
    int s = 0;
    for (int i = 0; i < n; i++) s += va_arg(ap, int);
    va_end(ap);
    return s;
}
int geo_tight_size(struct geo_tight t) { return (int)sizeof t + t.i; }
int geo_flags_sum(const geo_flags *f) { return (int)f->kind * 100 + (int)f->level * 10 + f->rest; }
geo_vec geo_map(geo_vmap f, geo_vec v) { return f(v); }
static geo_vec negate(geo_vec v) { return (geo_vec){-v.x, -v.y}; }
geo_vmap geo_negator(void) { return negate; }
double geo_box_call(geo_boxfn f, void *data) { return f((geo_box){1, 2, 3, 4}, data); }
geo_api geo_calls_of(void) { return (geo_api){geo_sum}; }
