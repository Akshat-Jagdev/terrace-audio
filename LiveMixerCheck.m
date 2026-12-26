#import "Tone.m"
#include <assert.h>
int main(void) {
    float inputData[256]={0}, a[256]={0}, b[256]={0};
    AudioBufferList input={1,{{2,sizeof inputData,inputData}}};
    struct { UInt32 n; AudioBuffer b[2]; } out={2,{{2,sizeof a,a},{2,sizeof b,b}}};
    Renderer r={0};
    r.rate=44100;
    r.history=calloc(22051,sizeof(float));
    atomic_store(&streamRate,r.rate);
    double cuts[]={0,0,0,0,0,0};
    updateFilters(0,0,0,cuts,0);
    inputData[0]=inputData[1]=0.5;
    render(0,NULL,&input,NULL,(AudioBufferList*)&out,NULL,&r);
    assert(a[0]==0.5 && b[0]==0.5 && filterVersion()==1);
    cuts[1]=-4;
    updateFilters(0,0,0,cuts,-6);
    render(0,NULL,&input,NULL,(AudioBufferList*)&out,NULL,&r);
    assert(filterVersion()==2 && a[0]<0.5 && fabs(a[2])>0.00001 && fabs(b[0]-0.2505936)<0.0001);
    keepStream(-47);
    render(0,NULL,&input,NULL,(AudioBufferList*)&out,NULL,&r);
    assert(currentDelay()==-47 && r.delayedSide==1 && r.delay==2073);
    assert(signalFrames(0)>0 && signalFrames(1)>0);
    printf("Live EQ impulse, independent trim, -47ms delay, output counters passed\n");
    // +9 dB bass must lift bass, leave treble alone, and never clip.
    double flat[6]={0};
    keepStream(0);
    float level[3];
    double tests[3][2]={{110,0.2},{12000,0.2},{110,0.9}};
    updateFilters(9,0,0,flat,0);
    for(int t=0;t<3;t++) {
        level[t]=0;
        for(int k=0;k<44100;k+=128) {
            for(int i=0;i<128;i++) inputData[2*i]=inputData[2*i+1]=tests[t][1]*sin(2*M_PI*tests[t][0]*(k+i)/r.rate);
            render(0,NULL,&input,NULL,(AudioBufferList*)&out,NULL,&r);
            if(k>22050) for(int i=0;i<256;i++) level[t]=fmaxf(level[t],fabsf(a[i]));
        }
    }
    assert(level[0]>0.54 && level[0]<0.58 && level[1]>0.19 && level[1]<0.21);
    assert(level[2]>0.95 && level[2]<=1);
    printf("EQ boost: bass 0.2 to %.2f, treble 0.2 to %.2f, loud bass held at %.2f\n",level[0],level[1],level[2]);
    updateFilters(0,0,0,flat,0);
    for(int mode=0;mode<3;mode++) {
        setChannels(mode);
        for(int i=0;i<128;i++) {inputData[2*i]=0.4f; inputData[2*i+1]=0.2f;}
        for(int k=0;k<800;k++) render(0,NULL,&input,NULL,(AudioBufferList*)&out,NULL,&r);
        float wantA[]={0.3f,0.4f,0.2f}, wantB[]={0.3f,0.2f,0.4f};
        assert(fabs(a[0]-wantA[mode])<1e-4 && a[1]==a[0] && fabs(b[0]-wantB[mode])<1e-4 && b[1]==b[0]);
    }
    puts("Full mix, stereo and swapped stereo routing passed");
    free(r.history);
}
