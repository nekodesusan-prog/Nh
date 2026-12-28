#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""env.MADEIRA_TOP_HOLD (virtual_ios.c ios_top_hold_arena): the top 48 GB held for one
reservation, the FEX arena in the V8 cage's place; no Wine runs.

Compiles the hold, its undo and the jumbo holdback against a fake Mach map and checks:
  - unset: nothing is held or moved;
  - 1: [0x7400000000,0x8000000000) held, arena = the cage's range, a smaller request
    never gets the hold, 48 GB gets it once and it is unmapped first;
  - arena-mb caps the arena and the rest of the cage's range is free again;
  - a mapping in the way, a Social Club layout or a smaller map: nothing changes;
  - the undo releases the hold;
and textually that the arena loop uses it before arena-mb's skip, and that the fault
handler's zero-fill recovery follows the arena.
"""
from pathlib import Path
import os, re, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
sig = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()


def between(start, last):
    a = src.index(start)
    b = src.index(last, a)
    return src[a:src.index('\n}\n', b) + 3]


jumbo = between('static uintptr_t ios_jumbo_hold_base;', 'static uintptr_t ios_jumbo_holdback_take( size_t size )\n{')
top = between('#define IOS_TOP_HOLD_BASE', 'static void ios_top_hold_drop(void)\n{')

harness = r'''
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <stdarg.h>
#include <errno.h>
#include <pthread.h>
#include <sys/mman.h>
typedef int kern_return_t;
typedef unsigned int mach_msg_type_number_t, natural_t;
typedef int mach_port_t, vm_prot_t, vm_inherit_t;
typedef uint64_t mach_vm_address_t, mach_vm_size_t;
typedef int *vm_region_info_t, *vm_region_recurse_info_t, *task_info_t;
typedef struct { int protection; } vm_region_basic_info_data_64_t;
typedef struct { int protection; } vm_region_submap_info_data_64_t;
typedef struct { unsigned long long max_address; } task_vm_info_data_t;
#define KERN_SUCCESS 0
#define KERN_NO_SPACE 3
#define MACH_PORT_NULL 0
#define MEMORY_OBJECT_NULL 0
#define VM_FLAGS_FIXED 0
#define VM_PROT_NONE 0
#define VM_PROT_ALL 7
#define VM_INHERIT_COPY 1
#define VM_REGION_BASIC_INFO_64 9
#define VM_REGION_BASIC_INFO_COUNT_64 1
#define VM_REGION_SUBMAP_INFO_COUNT_64 1
#define TASK_VM_INFO 22
#define TASK_VM_INFO_COUNT 1
static int mach_task_self(void) { return 1; }

/* the fake map: sorted, non-overlapping regions */
struct reg { uint64_t lo, hi; int prot; };
static struct reg map[64];
static int map_n;
static void map_add(uint64_t lo, uint64_t hi, int prot)
{
    int i = map_n++;
    while (i > 0 && map[i - 1].lo > lo) { map[i] = map[i - 1]; i--; }
    map[i].lo = lo; map[i].hi = hi; map[i].prot = prot;
}
static int map_overlaps(uint64_t lo, uint64_t hi)
{
    int i;
    for (i = 0; i < map_n; i++) if (map[i].lo < hi && lo < map[i].hi) return 1;
    return 0;
}
static void map_remove(uint64_t lo, uint64_t hi)
{
    struct reg keep[64];
    int i, n = 0;
    for (i = 0; i < map_n; i++)
    {
        if (map[i].hi <= lo || map[i].lo >= hi) { keep[n++] = map[i]; continue; }
        if (map[i].lo < lo) { keep[n] = map[i]; keep[n].hi = lo; n++; }
        if (map[i].hi > hi) { keep[n] = map[i]; keep[n].lo = hi; n++; }
    }
    memcpy(map, keep, sizeof(keep[0]) * n);
    map_n = n;
}
static kern_return_t mach_vm_map(int t, mach_vm_address_t *a, mach_vm_size_t s, mach_vm_size_t mask, int flags,
                                 int obj, uint64_t off, int copy, vm_prot_t cur, vm_prot_t max, vm_inherit_t inh)
{
    (void)t; (void)mask; (void)flags; (void)obj; (void)off; (void)copy; (void)max; (void)inh;
    if (map_overlaps(*a, *a + s)) return KERN_NO_SPACE;
    map_add(*a, *a + s, cur);
    return KERN_SUCCESS;
}
static kern_return_t mach_vm_deallocate(int t, mach_vm_address_t a, mach_vm_size_t s)
{ (void)t; map_remove(a, a + s); return KERN_SUCCESS; }
static int fake_munmap(void *a, size_t s) { map_remove((uint64_t)(uintptr_t)a, (uint64_t)(uintptr_t)a + s); return 0; }
#define munmap fake_munmap
static kern_return_t mach_vm_region(int t, mach_vm_address_t *a, mach_vm_size_t *s, int f, vm_region_info_t i,
                                    mach_msg_type_number_t *c, mach_port_t *o)
{
    int k;
    (void)t; (void)f; (void)c; (void)o;
    for (k = 0; k < map_n; k++)
        if (map[k].hi > *a)
        {
            *a = map[k].lo; *s = map[k].hi - map[k].lo;
            ((vm_region_basic_info_data_64_t *)i)->protection = map[k].prot;
            return KERN_SUCCESS;
        }
    return 1;
}
static kern_return_t mach_vm_region_recurse(int t, mach_vm_address_t *a, mach_vm_size_t *s, natural_t *d,
                                            vm_region_recurse_info_t i, mach_msg_type_number_t *c)
{ (void)t; (void)a; (void)s; (void)d; (void)i; (void)c; return 1; }
static kern_return_t task_info(int t, int f, task_info_t out, mach_msg_type_number_t *c)
{ (void)t; (void)f; (void)c; ((task_vm_info_data_t *)out)->max_address = 0x8000000000ull; return KERN_SUCCESS; }
static void *anon_mmap_tryfixed(void *start, size_t size, int prot, int flags)
{ (void)size; (void)prot; (void)flags; return start; }
static int cfg_jumbo_mb;
static int madeira_cfg_int(const char *key, int def) { return !strcmp(key, "jumbo-mb") ? cfg_jumbo_mb : def; }
static int sc_layout; static int ios_sc_layout(void) { return sc_layout; }
static char out[1 << 16]; static size_t outn;
static int fake_dprintf(int fd, const char *fmt, ...)
{
    va_list ap;
    int w;
    (void)fd;
    va_start(ap, fmt);
    w = vsnprintf(out + outn, sizeof out - outn, fmt, ap);
    va_end(ap);
    if (w > 0) outn += w;
    return w;
}
#define dprintf fake_dprintf
typedef uintptr_t ULONG_PTR; typedef size_t SIZE_T;
static ULONG_PTR ios_cage_base = 0x7200000000ULL;
#define IOS_CAGE_BASE ios_cage_base
#define IOS_CAGE_REAL_SIZE 0x1ffff0000ULL
static int ios_cage_holdback_live = 1;
''' + jumbo + top + r'''
static int covered(uint64_t lo, uint64_t hi)
{
    int i;
    for (i = 0; i < map_n && lo < hi; i++) if (map[i].lo <= lo && map[i].hi > lo) lo = map[i].hi;
    return lo >= hi;
}
#undef dprintf
#define CHECK(c) do { if (!(c)) { printf("%sFAIL line %d: %s\\n", out, __LINE__, #c); return 1; } } while (0)
#define TOP 0x7400000000ull
#define END 0x8000000000ull
#define G48 0xc00000000ull
int main(int argc, char **argv)
{
    const char *s = argv[1];
    mach_vm_address_t a = 0; SIZE_T z = 0;
    unsigned long long cap = !strcmp(s, "cap") ? 4096ull << 20 : 0, max = !strcmp(s, "small") ? 0xfc0000000ull : END;
    int r, on = !strcmp(s, "on") || !strcmp(s, "cap") || !strcmp(s, "drop");

    map_add(0x7200000000ull, 0x73ffff0000ull, 0);
    if (!strcmp(s, "blocked")) map_add(0x7815000000ull, 0x7815004000ull, 3);
    if (!strcmp(s, "layout")) sc_layout = 2;
    r = ios_top_hold_arena(&a, &z, cap, max);
    CHECK(r == on);
    if (!on)
    {
        CHECK(!a && !z && !ios_top_hold_active && ios_cage_holdback_live && !ios_jumbo_hold_size);
        CHECK(covered(0x7200000000ull, 0x73ffff0000ull) && !map_overlaps(TOP, TOP + 0x10000));
        CHECK(!strcmp(s, "off") ? !outn : outn > 0);
        return 0;
    }
    CHECK(a == 0x7200000000ull && z == (cap ? cap : 0x1ffff0000ull) && ios_top_hold_active && !ios_cage_holdback_live);
    CHECK(covered(a, a + z) && covered(TOP, END));
    if (cap) CHECK(!map_overlaps(a + z, TOP));
    if (!strcmp(s, "drop"))
    {
        ios_top_hold_drop();
        CHECK(!map_overlaps(TOP, END) && !ios_jumbo_hold_size && !ios_top_hold_active);
        return 0;
    }
    CHECK(!ios_jumbo_holdback_take(0x400000000ull) && !ios_jumbo_holdback_take(0x800000000ull));
    CHECK(!ios_jumbo_holdback_take(G48 + 1));
    CHECK(ios_jumbo_holdback_take(G48) == TOP && !map_overlaps(TOP, END));
    CHECK(!ios_jumbo_holdback_take(G48));
    CHECK(!ios_top_hold_arena(&a, &z, cap, max));
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='madeira-top-hold-') as d:
    c, exe = Path(d) / 'h.c', Path(d) / 'h'
    c.write_text(harness)
    b = subprocess.run([os.environ.get('CC', 'cc'), '-std=gnu11', '-Wall', '-Werror', '-Wno-unused', '-fsanitize=address,undefined',
                        '-o', str(exe), str(c)], capture_output=True, text=True)
    assert b.returncode == 0, b.stdout + b.stderr
    for s in ('off', 'on', 'cap', 'drop', 'blocked', 'layout', 'small'):
        env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_')}
        if s != 'off':
            env['MADEIRA_TOP_HOLD'] = '1'
        r = subprocess.run([str(exe), s], capture_output=True, text=True, env=env)
        assert r.returncode == 0, (s, r.stdout + r.stderr)
        print('PASS:', s)

loop = src[src.index('void ios_reserve_fex_arena(void)\n{'):]
loop = loop[:loop.index('\n}\n')]
assert loop.index('ios_top_hold_arena( &top_addr') < loop.index('if (!top_size && arena_size_cap') \
    < loop.index('if (top_size) { addr = top_addr; size = top_size; goto sc_arena_placed; }') < loop.index('ios_sc_pa_hold_arena(')
assert 'if (top_size) { ios_top_hold_drop(); top_size = 0; i--; }' in loop
assert sig.count('ios_in_fex_arena( fa )') == 2   # follows ios_fex_arena_base_unix/end_unix, wherever the arena is
print('PASS: the arena loop and the fault handler')

proc = (root / 'build/ntdll-unix/process_ios.c').read_text()
fn = proc[proc.index('static int top_hold_is_vc_redist('):]
fn = fn[:fn.index('\n}\n') + 3]
with tempfile.TemporaryDirectory(prefix='madeira-top-hold-') as d:
    c, exe = Path(d) / 'n.c', Path(d) / 'n'
    c.write_text('#include <uchar.h>\ntypedef char16_t WCHAR;\n' + fn + r'''
static int t(const WCHAR *s) { int n = 0; while (s[n]) n++; return top_hold_is_vc_redist(s, n); }
int main(void)
{
    return !(t(u"C:\\G\\Redist\\en-us\\vc_redist.arm64.exe") && t(u"VC_redist.x64.exe") && t(u"C:/x/vcredist_x86.exe")
             && !t(u"C:\\vc_redist\\Game.exe") && !t(u"C:\\Game-Win64-Shipping.exe") && !t(u"vc_red") && !t(u"")
             && !top_hold_is_vc_redist(0, 0));
}
''')
    subprocess.run([os.environ.get('CC', 'cc'), '-Wall', '-Werror', '-fsanitize=address,undefined', '-o', str(exe), str(c)], check=True)
    subprocess.run([str(exe)], check=True)
assert 'if (ios_top_hold_active &&\n            top_hold_is_vc_redist(' in proc
print('PASS: the Visual C++ installer is recognised, and replaced only while the hold is active')
