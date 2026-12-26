#import "Tone.m"
#include <assert.h>
int main(void) {
    enum { Frames=128 };
    float x[Frames*2]={0}, a[Frames*2], b[Frames*2];
    AudioBufferList input={1,{{2,sizeof x,x}}};
    struct { UInt32 n; AudioBuffer b[2]; } output={2,{{2,sizeof a,a},{2,sizeof b,b}}};
    for(int ms=-500; ms<=500; ms+=10) {
        float marker[1]={1};
        Renderer r={0};
        r.rate=44100; r.probe=marker; r.length=1;
        r.gain[0]=1; r.gain[1]=1;
        r.history=calloc(22051,sizeof(float));
        keepStream(ms);
        int found[2]={-1,-1};
        for(int k=0;k<23040;k+=Frames) {
            x[0]=x[1]=(k==0);
            render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
            for(int i=0;i<Frames;i++) {
                if (a[i*2]) {assert(found[0]<0);found[0]=k+i;}
                if (b[i*2]) {assert(found[1]<0);found[1]=k+i;}
            }
        }
        assert(found[0]>=0 && found[1]>=0 && found[0]-found[1]==ms*441/10);
        free(r.history);
    }
    puts("101 stereo delay checks passed at 44100 Hz");
}
