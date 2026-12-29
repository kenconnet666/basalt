#include "shapes.h"
#include <stdlib.h>

int sh_get(const sh_list *l, size_t i, int fallback) { return i < l->len ? l->items[i] : fallback; }
int sh_reduce(sh_list *l, sh_fold f, int start) { for (size_t i = 0; i < l->len; i++) start = f(start, l->items[i]); return start; }
void sh_push(sh_list *l, int x) {
    if (l->len == l->cap) { l->cap = l->cap ? l->cap * 2 : 4; l->items = realloc(l->items, l->cap * sizeof(int)); }
    l->items[l->len++] = x;
}
int sh_tag_id(const struct sh_tag *t) { return t->id; }
const char *sh_mode_name(enum sh_mode m) { return m == SH_FAST ? "fast" : "slow"; }
float sh_area(const sh_shape *s) {
    switch (s->kind) { case 0: return s->side * s->side; case 1: return 3 * s->radius * s->radius; default: return s->w * s->h + s->data.i[1]; }
}
int sh_handle(const sh_event *e) { return e->type == 1 ? e->key.code : (int)(e->move.x + e->move.y); }
