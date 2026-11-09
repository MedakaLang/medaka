#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern const unsigned char __LLVM_StackMaps[];
uintptr_t boundary_sp;
typedef struct { uintptr_t pc; uint64_t stack; uint16_t count; const unsigned char *locations; } Site;
typedef struct { uint64_t *base, *derived, old_base, old_derived; } Root;
static Site sites[1024];
static size_t site_count;
static uint16_t u16(const unsigned char *p) { uint16_t v; memcpy(&v,p,2); return v; }
static uint32_t u32(const unsigned char *p) { uint32_t v; memcpy(&v,p,4); return v; }
static uint64_t u64(const unsigned char *p) { uint64_t v; memcpy(&v,p,8); return v; }
static void bad(const char *s) { fprintf(stderr,"stackmap pilot: %s\n",s); exit(96); }
static const unsigned char *align8(const unsigned char *p) { return (const unsigned char *)(((uintptr_t)p + 7) & ~(uintptr_t)7); }
static void initialize_maps(void) {
    const unsigned char *p = __LLVM_StackMaps;
    if (p[0] != 3 || p[1] || u16(p+2)) bad("unsupported stackmap header");
    uint32_t functions=u32(p+4), constants=u32(p+8), records=u32(p+12);
    if (records > 1024 || constants || functions > 64) bad("unsupported table size");
    const unsigned char *func=p+16;
    p=func+24*functions+8*constants;
    for (uint32_t f=0; f<functions; ++f) {
        uintptr_t address=u64(func+24*f);
        uint64_t stack=u64(func+24*f+8), count=u64(func+24*f+16);
        if (stack > 65536 || count > records) bad("unsupported frame");
        for (uint64_t r=0; r<count; ++r) {
            if (site_count == records) bad("record count mismatch");
            uint16_t n=u16(p+14);
            const unsigned char *loc=p+16;
            if (n<3 || (n-3)%2 || n>128) bad("unsupported location roster");
            for (int i=0; i<3; ++i)
                if (loc[12*i]!=4 || u16(loc+12*i+2)!=8 || (i && u32(loc+12*i+8))) bad("unsupported deopt metadata");
            sites[site_count++]=(Site){address+u32(p+8),stack,n,loc};
            p=align8(loc+12*n);
            if (u16(p+2)) bad("unexpected live-outs");
            p=align8(p+4);
        }
    }
    if (site_count!=records) bad("record count mismatch");
}
static Site *find_site(uintptr_t pc) {
    for (size_t i=0;i<site_count;++i) if (sites[i].pc==pc) return &sites[i];
    bad("missing managed caller map"); return NULL;
}
static uint64_t *slot(const unsigned char *loc, uintptr_t sp, uint64_t stack) {
    int32_t offset=(int32_t)u32(loc+8);
    if (loc[0]!=3 || u16(loc+2)!=8 || u16(loc+4)!=7 || offset<0 || (uint64_t)offset+8>stack)
        bad("expected an in-frame RSP spill slot");
    return (uint64_t *)(sp+offset);
}
uint64_t map_root_visits, map_frames;
void relocate_stack(uintptr_t sp, uintptr_t pc, uint64_t (*forward)(uint64_t)) {
    if (!site_count) initialize_maps();
    Root roots[1024]; size_t count=0, frames=0;
    while (sp != boundary_sp) {
        if (++frames>64 || sp>boundary_sp || boundary_sp-sp>1048576) bad("invalid managed stack boundary");
        Site *s=find_site(pc);
        for (int i=3;i<s->count;i+=2) {
            if (count==1024) bad("too many live roots");
            uint64_t *base=slot(s->locations+12*i,sp,s->stack);
            uint64_t *derived=slot(s->locations+12*(i+1),sp,s->stack);
            roots[count++]=(Root){base,derived,*base,*derived};
        }
        pc=*(uint64_t *)(sp+s->stack);
        sp+=s->stack+8;
    }
    map_root_visits+=count; map_frames+=frames;
    for (size_t i=0;i<count;++i) {
        Root *r=&roots[i];
        uint64_t moved=forward(r->old_base);
        *r->base=moved;
        *r->derived=moved+(r->old_derived-r->old_base);
    }
}
