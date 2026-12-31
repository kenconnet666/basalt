#pragma once
typedef struct vm_state vm_state;
typedef int (*vm_function)(vm_state *s);
int vm_type(vm_state *s, int at);
void vm_push(vm_state *s, vm_function f);
