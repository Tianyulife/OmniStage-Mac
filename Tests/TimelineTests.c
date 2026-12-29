#include "Ring.h"
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
enum { N=8, frames=256, loops=8000 };
static OSTTimeline *r;
static _Atomic int published;
static void *writer(void *arg){
    float a[frames*N];
    for(int k=0;k<loops;k++){
        while(k*frames-ostPos(r)>=frames*6)sched_yield();
        for(int i=0;i<frames*N;i++)a[i]=(float)(k+i);
        assert(ostWrite(r,k*frames,a,frames));
        assert(ostWrite(r,k*frames,a,frames));
        atomic_store(&published,k+1);
    }
    return NULL;
}
int main(){
    r=ostNew(2048,N);assert(r);
    r->requestedFrames=frames;
    pthread_t thread;
    assert(!pthread_create(&thread,NULL,writer,NULL));
    float samples[frames*N];
    AudioBufferList b={.mNumberBuffers=1,.mBuffers={{N,sizeof(samples),samples}}};
    for(int k=0;k<loops;k++){
        while(atomic_load(&published)<=k)sched_yield();
        ostConsume(r,&b,frames);
        for(int i=0;i<frames*N;i++)assert(samples[i]==2*(k+i));
        assert(!ostWrite(r,k*frames,samples,frames));
    }
    pthread_join(thread,NULL);
    ostConsume(r,&b,frames);
    for(int i=0;i<frames*N;i++)assert(samples[i]==0);
    assert(ostFrames(r)==frames && ostPeak(r,2,true)>0 && ostPeak(r,2,false)==0);
    assert(ostTakeCallbacks(r)==loops+1);
    ostConsume(r,&b,32);
    ostConsume(r,&b,frames);
    assert(ostTakeCallbacks(r)==((1ULL<<32)|2));
    assert(ostTakeCallbacks(r)==0);
    ostFree(r);
    puts("PASS 8000 concurrent blocks, eight channels, mixing, wrap, stale rejection and empty silence");
}
