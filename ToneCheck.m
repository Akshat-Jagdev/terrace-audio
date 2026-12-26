#import "Tone.m"
#include <assert.h>
int main(void) {
    float x[4]={1,0,0,1}, y[4]={0}, z[4]={0};
    AudioBufferList input={1,{{2,sizeof x,x}}};
    struct { UInt32 n; AudioBuffer b[2]; } output={2,{{2,sizeof y,y},{2,sizeof z,z}}};
    Renderer r={0};
    r.gain[0]=0.5; r.gain[1]=1;
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    for(int i=0;i<4;i++) assert(y[i]==0.25 && z[i]==0.5);
    r.count=1;
    r.bands[0][0]=(Bell){0.5,0.25,0,0,0};
    r.bands[1][0]=(Bell){1,0,0,0,0};
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(y[0]==0.125 && y[2]==0.1875 && z[2]==0.5);
    float memory[1]={0};
    r.count=0; r.delay=1; r.history=memory;
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(y[0]==0 && y[2]==0.25 && z[0]==0.5);
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(y[0]==0.25);
    r.probe=x; r.length=4; r.rate=48000;
    assert(fireProbe(-1100));
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(y[0]==0.5 && z[0]==0 && r.delay==0 && r.order==1);
    keepStream(0);
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(!r.probe && y[0]==0.25 && z[0]==0.5);
    setMixLevels(0.3f,1);
    for(int i=0;i<15000;i++) render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(fabs(y[0]-0.075)<1e-6 && z[0]==0.5);
    setMixLevels(0,0.5f);
    for(int i=0;i<300;i++) render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(y[0]==0 && z[0]==0.25);
    puts("Independent 30% level held past 0.6 seconds, mute and half gain passed");
    output.n=1;
    render(0,NULL,&input,NULL,(AudioBufferList*)&output,NULL,&r);
    assert(r.status==-1);
    puts("Full mix, independent gains and filters passed");
}
