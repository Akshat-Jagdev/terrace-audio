// Core Audio calls the render function on its I/O thread. Keep it allocation-free.
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <stdatomic.h>
#import <unistd.h>
#import <math.h>
#import <sched.h>

#include "Tone.h"
static _Atomic(float) levels[2]={1,1};
void setMixLevels(float first,float second) {
    atomic_store(&levels[0],fminf(1,fmaxf(0,first)));
    atomic_store(&levels[1],fminf(1,fmaxf(0,second)));
}
static atomic_int channelMode;
void setChannels(int mode) { atomic_store(&channelMode,mode); }
static atomic_ullong signals[2],frames;
static atomic_int delayReadout, versionReadout;
static _Atomic(float) testGain=0;
unsigned long long signalFrames(unsigned int side) {return atomic_load(&signals[side%2]);}
unsigned long long renderedFrames(void){return atomic_load(&frames);}
int currentDelay(void){return atomic_load(&delayReadout);}
int filterVersion(void){return atomic_load(&versionReadout);}
void beginTest(float level,int outdoor){ atomic_store(&testGain,(outdoor ? -1:1)*fminf(1,fmaxf(0,level))); }
static atomic_int trigger = 9999;
static atomic_int playbackTrim = 9999;
void keepStream(int trim) {
    if (trim>=-500 && trim<=500) atomic_store(&playbackTrim,trim);
}
int fireProbe(int trim) {
    int ready = 9999;
    return atomic_compare_exchange_strong(&trigger,&ready,trim);
}
typedef struct { double b0,b1,b2,a1,a2,z1[2],z2[2]; } Bell;
// Prepare filters on the control thread. The render callback only ever
// attempts a non-blocking copy, retaining its last settings if a writer is busy.
typedef struct { Bell bands[2][3]; double gain[2]; int version; } Filters;
static Filters pending;
static atomic_flag writing=ATOMIC_FLAG_INIT;
static atomic_int revision;
static _Atomic(double) streamRate;

void updateFilters(double bass,double mid,double high,const double *cuts,double difference) {
    double rate=atomic_load(&streamRate);
    if(rate<16000 || !isfinite(difference) || fabs(difference)>18) return;
    double controls[]={bass,mid,high}, freq[]={110,1100,7500}, Q[]={0.75,0.8,0.75};
    Filters f={0};
    for(int side=0;side<2;side++) {
        f.gain[side]=pow(10,-fmax(0,side ? -difference : difference)/20);
        for(int i=0;i<3;i++){
            double gain=controls[i]+cuts[side*3+i];
            if(!isfinite(gain)||fabs(gain)>24)return;
            double w=2*M_PI*freq[i]/rate,a=pow(10,gain/40),alpha=sin(w)/(2*Q[i]),den=1+alpha/a;
            f.bands[side][i]=(Bell){(1+alpha*a)/den,-2*cos(w)/den,(1-alpha*a)/den,-2*cos(w)/den,(1-alpha/a)/den};
        }
    }
    while(atomic_flag_test_and_set(&writing)) sched_yield();
    f.version=atomic_load(&revision)+1;
    pending=f;
    atomic_store(&revision,f.version);
    atomic_flag_clear(&writing);
}
typedef struct {
    Bell bands[2][3];
    int count;
    double gain[2],volume[2],duck[2];
    bool started;
    atomic_int status;
    float *history;
    int delay, delayedSide, cursor;
    const float *probe;
    int length, order, version,filled;
    const float *click,*outside;
    int clickLength,outsideLength;
    double probeGain;
    double position,rate;
} Renderer;

static OSStatus render(AudioDeviceID device, const AudioTimeStamp *now,
                       const AudioBufferList *input, const AudioTimeStamp *inTime,
                       AudioBufferList *output, const AudioTimeStamp *outTime, void *context) {
    Renderer *r = context;
    if (!output || output->mNumberBuffers!=2) {atomic_store(&r->status,-1);return noErr;}
    const AudioBuffer *src = input && input->mNumberBuffers ? &input->mBuffers[input->mNumberBuffers-1] : NULL;
    const float *samples = src ? src->mData : NULL;
    if(r->version!=atomic_load(&revision) && !atomic_flag_test_and_set(&writing)){
        memcpy(r->bands,pending.bands,sizeof(r->bands));
        memcpy(r->gain,pending.gain,sizeof(r->gain));
        r->version=pending.version;
        r->count=3;
        atomic_store(&versionReadout,r->version);
        atomic_flag_clear(&writing);
    }
    float requested=atomic_exchange(&testGain,0);
    if(requested!=0 && r->click){
        r->probe=requested<0 ? r->outside : r->click;
        r->length=requested<0 ? r->outsideLength : r->clickLength;
        r->probeGain=fabsf(requested);
        r->position=r->length+96000;
        r->filled=0;
        atomic_store(&trigger,9999);
    }
    {
        int t=atomic_exchange(&playbackTrim,9999);
        if (abs(t)<=500) {
            r->probe=NULL;
            atomic_store(&delayReadout,t);
            r->filled=0;
            r->delayedSide=t<0;
            r->delay=(int)round(abs(t)*r->rate/1000);
            r->cursor=0;
            atomic_store(&r->status,0);
        }
    }
    if (!r->probe && (!samples || src->mNumberChannels!=2)) {
        atomic_store(&r->status,-1); return noErr;
    }
    if (r->probe) {
        int trim=atomic_exchange(&trigger,9999);
        if (trim>=-1600 && trim<=1600) {
            r->order=trim<0;
            trim += trim<0 ? 1100 : -1100;
            if (abs(trim)>500) {atomic_store(&r->status,-1);return noErr;}
            r->delay = (int)round(abs(trim)*r->rate/1000);
            r->delayedSide = trim<0;
            r->position = 0;
            r->filled = 0;
            r->cursor = 0;
        }
    }
    int mode=atomic_load(&channelMode);
    UInt32 bytes=output->mBuffers[0].mDataByteSize;
    if (!r->probe && bytes!=src->mDataByteSize) {atomic_store(&r->status,-1);return noErr;}
    for(int side=0;side<2;side++) {
        AudioBuffer *dst=&output->mBuffers[side];
        if (!dst->mData || dst->mNumberChannels!=2 || dst->mDataByteSize!=bytes) {
            atomic_store(&r->status,-1);
            return noErr;
        }
        float *result=dst->mData;
        unsigned audible=0;
        double target=r->probe ? 1 : atomic_load(&levels[side]);
        if(!r->started) r->volume[side]=target;
        double step=1.0/fmax(1,r->rate*0.01), release=1.0/fmax(1,r->rate*0.2);
        for(size_t i=0;i+1<bytes/sizeof(float);i+=2) {
            double y;
            if (r->probe) {
                double at=r->position+((double)(i/2)-(side==r->order ? round(1.1*r->rate):0))*48000/r->rate;
                y=(at>=0 && at<r->length) ? r->probe[(int)at]*(r->click ? r->probeGain:1) : 0;
            } else {
                y=mode ? samples[i+(side==(mode==1))] : 0.5*(samples[i]+samples[i+1]);
            }
            if (side==r->delayedSide && r->delay) {
                    float old=r->history[r->cursor];
                    r->history[r->cursor]=y;
                    r->cursor=(r->cursor+1)%r->delay;
                    if(r->filled<r->delay){r->filled++;y=0;}else y=old;
            }
            y*=r->gain[side];
            for(int j=0;j<r->count;j++) {
                Bell *b=&r->bands[side][j];
                double x=y;
                y=b->b0*x+b->z1[0];
                b->z1[0]=b->b1*x-b->a1*y+b->z2[0];
                b->z2[0]=b->b2*x-b->a2*y;
            }
            double change=target-r->volume[side];
            r->volume[side]+=fmax(-step,fmin(step,change));
            y*=r->volume[side];
            // Peak limiter, so EQ boosts add level without clipping or turning the rest down.
            r->duck[side]-=r->duck[side]*release;
            if(fabs(y)*(1-r->duck[side])>1) r->duck[side]=1-1/fabs(y);
            y*=1-r->duck[side];
            result[i]=result[i+1]=fmax(-1,fmin(1,y));
            audible+=fabs(y)>0.00001;
        }
        if(!r->probe && audible) atomic_fetch_add(&signals[side],audible);
    }
    atomic_fetch_add(&frames,bytes/8);
    r->started=true;
    if (r->probe) {
        r->position += (bytes/8)*48000/r->rate;
        atomic_store(&r->status,2);
    }
    if (!atomic_load(&r->status)) {
        for (size_t i=0;i<src->mDataByteSize/sizeof(float);i++)
            if (fabsf(samples[i]) > 0.0001f) { atomic_store(&r->status,1); break; }
    }
    return noErr;
}

static OSStatus get(AudioObjectID id, UInt32 selector, UInt32 scope, void *value, UInt32 size) {
    AudioObjectPropertyAddress key = {selector,scope,kAudioObjectPropertyElementMain};
    return AudioObjectGetPropertyData(id,&key,0,NULL,&size,value);
}
#define GLOBAL kAudioObjectPropertyScopeGlobal

static AudioDeviceID currentOutput(void) {
    AudioDeviceID device = 0;
    get(kAudioObjectSystemObject,kAudioHardwarePropertyDefaultOutputDevice,GLOBAL,&device,sizeof(device));
    return device;
}

static BOOL stereoFloat(AudioStreamBasicDescription f) {
    return f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat)
        && f.mChannelsPerFrame == 2 && f.mBytesPerFrame == 8 && f.mBitsPerChannel == 32;
}

static BOOL streamFormat(AudioDeviceID device, UInt32 scope, BOOL last, AudioStreamBasicDescription *f) {
    AudioObjectPropertyAddress key = {kAudioDevicePropertyStreams,scope,0};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device,&key,0,NULL,&size) || !size) return NO;
    NSMutableData *ids = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(device,&key,0,NULL,&size,ids.mutableBytes) || size < sizeof(AudioStreamID)) return NO;
    AudioStreamID stream = ((AudioStreamID *)ids.bytes)[last ? size/sizeof(AudioStreamID)-1 : 0];
    return !get(stream,kAudioStreamPropertyVirtualFormat,GLOBAL,f,sizeof(*f)) && stereoFloat(*f);
}

// Tap the real default device for native volume and mute. Only our private
// output uses two independent stereo streams. Exclude this process to avoid feedback.
int terraceTone(unsigned int expected,unsigned int follower,int (*poll)(int),const float *click,int length,const float *outside,int outsideLength){
    @autoreleasepool {
        if (@available(macOS 14.2, *)) {
            AudioDeviceID physical = currentOutput(), aggregate = 0;
            AudioObjectID tap = 0, process = 0;
            AudioDeviceIOProcID io = NULL;
            CFStringRef uid = NULL;
            if (expected != physical || !physical || get(physical,kAudioDevicePropertyDeviceUID,GLOBAL,&uid,sizeof(uid))) return -1;
            NSString *outputUID = CFBridgingRelease(uid);
            pid_t pid = getpid();
            UInt32 size = sizeof(process);
            AudioObjectPropertyAddress lookup = {kAudioHardwarePropertyTranslatePIDToProcessObject,GLOBAL,0};
            if ((AudioObjectGetPropertyData(kAudioObjectSystemObject,&lookup,sizeof(pid),&pid,&size,&process) || !process)) return -2;
            CATapDescription *desc = [[CATapDescription alloc] initExcludingProcesses:@[@(process)] andDeviceUID:outputUID withStream:0];
            desc.name = @"Terrace Tone";
            desc.privateTap = YES;
            desc.muteBehavior = CATapMutedWhenTapped;
            OSStatus err = AudioHardwareCreateProcessTap(desc,&tap);
            if (err) return err;
            CFStringRef other=NULL;
            if (expected==follower || get(follower,kAudioDevicePropertyDeviceUID,GLOBAL,&other,sizeof(other)) || !other) {
                AudioHardwareDestroyProcessTap(tap);
                return -8;
            }
            NSString *firstUID=CFBridgingRelease(other);
            NSArray *outputs=@[
                @{@kAudioSubDeviceUIDKey:firstUID,@kAudioSubDeviceInputChannelsKey:@0,@kAudioSubDeviceDriftCompensationKey:@0},
                @{@kAudioSubDeviceUIDKey:outputUID,@kAudioSubDeviceInputChannelsKey:@0,@kAudioSubDeviceDriftCompensationKey:@1}
            ];
            NSDictionary *config = @{
                @kAudioAggregateDeviceNameKey: @"Terrace Tone",
                @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
                @kAudioAggregateDeviceIsPrivateKey: @YES,
                @kAudioAggregateDeviceIsStackedKey: @NO,
                @kAudioAggregateDeviceMainSubDeviceKey: firstUID,
                @kAudioAggregateDeviceSubDeviceListKey: outputs,
                @kAudioAggregateDeviceTapListKey: @[@{@kAudioSubTapUIDKey:desc.UUID.UUIDString,@kAudioSubTapDriftCompensationKey:@YES}]
            };
            Renderer r = {0};
            AudioStreamBasicDescription src = {0}, dst = {0};
            err = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)config,&aggregate);
            if(!err) {
                for(int i=0;i<60;i++) {
                    if(streamFormat(aggregate,kAudioDevicePropertyScopeOutput,NO,&dst) &&
                       streamFormat(aggregate,kAudioDevicePropertyScopeInput,YES,&src) &&
                       src.mSampleRate>=16000 && src.mSampleRate==dst.mSampleRate) break;
                    usleep(25000);
                }
                if(src.mSampleRate<16000 || src.mSampleRate!=dst.mSampleRate) err=-3;
            }
            r.rate=src.mSampleRate;
            r.click=click;
            r.clickLength=length; r.outside=outside; r.outsideLength=outsideLength;
            r.gain[0]=r.gain[1]=0;
            r.version=atomic_load(&revision);
            atomic_store(&trigger,9999);
            atomic_store(&versionReadout,0);
            atomic_store(&playbackTrim,9999);
            atomic_store(&testGain,0);
            atomic_store(&frames,0);
            atomic_store(&signals[0],0);
            atomic_store(&signals[1],0);
            atomic_store(&streamRate,r.rate);
            if (!err) {
                r.history=calloc((size_t)ceil(r.rate*0.5)+1,sizeof(float));
                if (!r.history) err=-4;
            }
            if (!err) err = AudioDeviceCreateIOProcID(aggregate,render,&r,&io);
            if (!err) err = AudioDeviceStart(aggregate,io);
            if (!err) {

                unsigned iterations=0;
                while (!poll(atomic_load(&r.status))) {
                    if(++iterations>100 && renderedFrames()==0){err=-9;break;}
                    double rate=0;
                    if (physical != currentOutput() || get(physical,kAudioDevicePropertyNominalSampleRate,GLOBAL,&rate,sizeof(rate)) || rate != src.mSampleRate) { err=-5; break; }
                    if (atomic_load(&r.status)<0) { err=-6; break; }
                    usleep(40000);
                }
                AudioDeviceStop(aggregate,io);
            }
            if (io) AudioDeviceDestroyIOProcID(aggregate,io);
            atomic_store(&streamRate,0);
            free(r.history);
            if (aggregate) AudioHardwareDestroyAggregateDevice(aggregate);
            if(tap) AudioHardwareDestroyProcessTap(tap);
            return err;
        }
        return -7;
    }
}
