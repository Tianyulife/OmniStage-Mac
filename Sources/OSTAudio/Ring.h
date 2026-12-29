#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <AudioToolbox/AudioToolbox.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
_Static_assert(ATOMIC_LLONG_LOCK_FREE==2 && ATOMIC_INT_LOCK_FREE==2,"Lock-free atomics required");
// Single timeline producer, single HAL consumer. Per frame the low two bits
// select silence or one of two sample banks. The high bits identify the turn.
// Only the producer writes floats. A reader takes ownership by advancing the
// tag; the next turn cannot be written until cursor advances past this callback.
typedef struct {
    int size,n;
    _Atomic(uint64_t) *tags;
    float *banks;
    _Atomic(int64_t) cursor;
    _Atomic(uint32_t) frames,peak[32];
    uint32_t requestedFrames;
    // One atomic snapshot per interval: upper 32 bits mismatches, lower 32 calls.
    _Atomic(uint64_t) callbackStats;
    int64_t end;
} OSTTimeline;
static inline void ostFree(OSTTimeline *r){
    if(r){free(r->banks);free(r->tags);free(r);}
}
static inline OSTTimeline *ostNew(int size,int n){
    if(size<1||n<1||n>32)return NULL;
    OSTTimeline *r=calloc(1,sizeof(*r));if(!r)return NULL;
    r->size=size;r->n=n;
    r->tags=calloc(size,sizeof(*r->tags));
    r->banks=calloc((size_t)size*n*2,sizeof(float));
    if(!r->tags||!r->banks){ostFree(r);return NULL;}
    for(int i=0;i<size;i++)atomic_init(r->tags+i,0);
    atomic_init(&r->callbackStats,0);
    atomic_init(&r->cursor,0);atomic_init(&r->frames,0);
    for(int i=0;i<n;i++)atomic_init(r->peak+i,0);
    return r;
}
static inline int64_t ostPos(OSTTimeline *r){return atomic_load(&r->cursor);}
static inline uint32_t ostFrames(OSTTimeline *r){return atomic_load(&r->frames);}
static inline uint64_t ostTakeCallbacks(OSTTimeline*r){
    return atomic_exchange_explicit(&r->callbackStats,0,memory_order_acquire);
}
static inline void ostSeekTest(OSTTimeline*r,int64_t t){atomic_store(&r->cursor,t);}
static inline float *ostBank(OSTTimeline*r,int i,int bank){
    return r->banks+((size_t)i*2+bank-1)*r->n;
}
static inline bool ostPut(OSTTimeline*r,int64_t t,const float *input,float scale){
    int i=t%r->size;
    uint64_t prior=atomic_load_explicit(r->tags+i,memory_order_acquire);
    if((prior>>2)>(uint64_t)t)return false;
    int active=prior&3,bank=active==1?2:1;
    if(!input&&!active)return true;
    float *dst=ostBank(r,i,bank);
    if(active){
        const float *src=ostBank(r,i,active);
        if(input)for(int c=0;c<r->n;c++)dst[c]=src[c]+input[c];
        else if(scale)for(int c=0;c<r->n;c++)dst[c]=src[c]*scale;
        else bank=0;
    }else memcpy(dst,input,r->n*sizeof(float));
    return atomic_compare_exchange_strong_explicit(r->tags+i,&prior,((uint64_t)t<<2)|bank,memory_order_release,memory_order_relaxed);
}
static inline bool ostWrite(OSTTimeline*r,int64_t start,const float *p,int count){
    int64_t pos=ostPos(r);
    if(start<pos||count<0||start-pos>r->size-count)return false;
    for(int i=0;i<count;i++)if(!ostPut(r,start+i,p+i*r->n,1))return false;
    if(start+count>r->end)r->end=start+count;
    return true;
}
static inline void ostBridge(OSTTimeline*r,int keep){
    int64_t pos=ostPos(r);
    int fade=keep<240?keep:240;
    for(int64_t t=pos+keep-fade;t<r->end;t++)
        ostPut(r,t,NULL,t>=pos+keep?0:(float)(pos+keep-t)/fade);
    if(r->end>pos+keep)r->end=pos+keep;
}
static inline float ostInspect(OSTTimeline*r,int i,int ch){
    unsigned b=atomic_load(r->tags+i)&3;
    return b?ostBank(r,i,b)[ch]:0;
}
static inline float ostPeak(OSTTimeline*r,int ch,bool clear){
    uint32_t bits=clear?atomic_exchange(&r->peak[ch],0):atomic_load(&r->peak[ch]);
    float f;memcpy(&f,&bits,4);return f;
}
static inline void ostConsume(OSTTimeline*r,AudioBufferList *list,uint32_t frames){
    float peak[32]={0};
    int64_t base=ostPos(r);
    atomic_store(&r->frames,frames);
    uint64_t mismatch=r->requestedFrames && frames!=r->requestedFrames;
    atomic_fetch_add_explicit(&r->callbackStats,1+(mismatch<<32),memory_order_release);
    for(uint32_t k=0;k<frames;k++){
        int64_t t=base+k;
        int i=t%r->size;
        unsigned b=atomic_exchange_explicit(r->tags+i,((uint64_t)(t+r->size)<<2),memory_order_acq_rel)&3;
        const float *samples=b?ostBank(r,i,b):NULL;
        unsigned c=0;
        for(unsigned j=0;j<list->mNumberBuffers;j++){
            AudioBuffer *out=list->mBuffers+j;
            float *dst=out->mData;
            for(unsigned lane=0;lane<out->mNumberChannels;lane++,c++){
                float x=samples&&c<r->n?samples[c]:0;
                if(dst)dst[k*out->mNumberChannels+lane]=x;
                if(c<r->n&&fabsf(x)>peak[c])peak[c]=fabsf(x);
            }
        }
    }
    atomic_store_explicit(&r->cursor,base+frames,memory_order_release);
    for(int c=0;c<r->n;c++){
        uint32_t bits;memcpy(&bits,peak+c,4);
        if(bits>atomic_load(&r->peak[c]))atomic_store(&r->peak[c],bits);
    }
}
