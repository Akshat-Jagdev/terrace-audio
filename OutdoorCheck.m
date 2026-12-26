#import "Tone.m"
#include <assert.h>
int main(void) {
    enum { N=128 };
    float x[2*N]={0}, a[2*N], b[2*N];
    AudioBufferList input={1,{{2,sizeof x,x}}};
    struct { UInt32 n; AudioBuffer b[2]; } output={2,{{2,sizeof a,a},{2,sizeof b,b}}};
    float indoor[]={0.1,0.1}, outside[]={0.8,0.8,0.8};
    for(int rate=44100; rate<=48000; rate+=3900)
    for(int direction=-1; direction<=1; direction+=2)
    for(int trim=-500; trim<=500; trim+=50) {
        Renderer r={0};
        r.rate=rate; r.click=indoor; r.clickLength=2;
        r.outside=outside; r.outsideLength=3;
        r.gain[0]=r.gain[1]=1;
        r.history=calloc(24001,sizeof(float));
        beginTest(0.5,1);
        render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
        assert(r.probe==outside && r.length==3 && r.status==2);
        assert(fireProbe(1100*direction+trim));
        int first=-1,second=-1;
        for(int k=0;k<2*rate;k+=N){
            render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
            for(int j=0;j<N;j++){
                if(a[j*2] && first<0){first=k+j; assert(a[j*2]==0.4f);}
                if(b[j*2] && second<0){second=k+j; assert(b[j*2]==0.4f);}
            }
        }
        assert(first>=0 && second>=0);
        assert(fabs((first-second)*1000.0/rate-1100*direction-trim)<0.1);
        keepStream(trim);
        render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
        assert(!r.probe && currentDelay()==trim);
        beginTest(0.25,0);
        render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
        assert(r.probe==indoor && r.length==2);
        free(r.history);
    }
    puts("84 outdoor render checks passed at 44.1/48 kHz, both orders, trim, gain, restore");
}
