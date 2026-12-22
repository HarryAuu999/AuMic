#include "Signal.hpp"
#include <unistd.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <cassert>
#include <cstdio>
#include <cstring>
int main(int, char** argv) {
    auto url = CFURLCreateFromFileSystemRepresentation(nullptr,(UInt8*)argv[1],strlen(argv[1]),true);
    auto plugin = CFPlugInCreate(nullptr,url);
    assert(plugin);
    auto factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID,plugin);
    assert(factories && CFArrayGetCount(factories)==1);
    auto factory = (CFUUIDRef)CFArrayGetValueAtIndex(factories,0);
    auto d = (AudioServerPlugInDriverRef)CFPlugInInstanceCreate(nullptr,factory,kAudioServerPlugInTypeUUID);
    assert(d);
    void* iface=nullptr;
    assert(!(*d)->QueryInterface(d,CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),&iface) && iface==d);
    AudioServerPlugInHostInterface host{};
    assert(!(*d)->Initialize(d,&host));
    auto get=[&](UInt32 id, UInt32 key, auto& value, UInt32 scope=kAudioObjectPropertyScopeGlobal){
        AudioObjectPropertyAddress a{key,scope,0};
        UInt32 n=0;
        assert((*d)->HasProperty(d,id,0,&a));
        assert(!(*d)->GetPropertyDataSize(d,id,0,&a,0,nullptr,&n) && n==sizeof(value));
        assert(!(*d)->GetPropertyData(d,id,0,&a,0,nullptr,n,&n,&value) && n==sizeof(value));
    };
    UInt32 dev,in,out;
    get(1,kAudioPlugInPropertyDeviceList,dev);
    get(dev,kAudioDevicePropertyStreams,in,kAudioObjectPropertyScopeInput);
    get(dev,kAudioDevicePropertyStreams,out,kAudioObjectPropertyScopeOutput);
    assert(in!=out);
    UInt32 allowed;
    get(dev,kAudioDevicePropertyDeviceCanBeDefaultDevice,allowed,kAudioObjectPropertyScopeInput);
    assert(allowed==1);
    get(dev,kAudioDevicePropertyDeviceCanBeDefaultDevice,allowed,kAudioObjectPropertyScopeOutput);
    assert(allowed==0);
    get(dev,kAudioDevicePropertyDeviceCanBeDefaultSystemDevice,allowed,kAudioObjectPropertyScopeOutput);
    assert(allowed==0);
    CFStringRef name;
    get(dev,kAudioObjectPropertyName,name);
    assert(CFEqual(name,CFSTR("GoldMic")));
    CFRelease(name);
    CFStringRef uid;
    get(dev,kAudioDevicePropertyDeviceUID,uid);
    assert(CFEqual(uid,CFSTR("com.aumic.lab.duplex.v1")));
    CFRelease(uid);
    puts("CFPlugIn factory, UID, input/output graph OK");
    using namespace signalTest;
    UInt32 period;
    get(dev,kAudioDevicePropertyZeroTimeStampPeriod,period);
    assert(period>=10923);
    AudioServerPlugInIOCycleInfo cycle{};
    auto transfer=[&](bool read,SInt64 t,Frame* p,int n,UInt32 client=0){
        cycle.mInputTime.mSampleTime=t;
        cycle.mOutputTime.mSampleTime=t;
        auto op=read?kAudioServerPlugInIOOperationReadInput:kAudioServerPlugInIOOperationWriteMix;
        assert(!(*d)->DoIOOperation(d,dev,read?in:out,client,op,n,&cycle,p,nullptr));
    };
    double sample=0;
    UInt64 hostTime=0,seed=0;
    for (int f:{1000,1500}) {
        assert(!(*d)->StartIO(d,dev,0));
        Frame stale{1,1};
        transfer(true,64000,&stale,1);
        assert(!stale.l && !stale.r);
        auto source=tone(f);
        std::vector<Frame> capture(120000,{1,1});
        for (int i=0;i<length;i+=375) transfer(false,64000+i,&source[i],375);
        for (int i=0;i<int(capture.size());i+=480) transfer(true,52000+i,&capture[i],480);
        assert(verify(capture,f));
        capture[12000]={};
        assert(!verify(capture,f));
        capture[12000]=source.front();
        capture[12000+length-1]={};
        assert(!verify(capture,f));
        capture[12000+length-1]=source.back();
        capture.back()={1,1};
        assert(!verify(capture,f));
        assert(!(*d)->GetZeroTimeStamp(d,dev,0,&sample,&hostTime,&seed));
        usleep(380000);
        double next;
        UInt64 time,s;
        assert(!(*d)->GetZeroTimeStamp(d,dev,0,&next,&time,&s));
        assert(s==seed && next>sample && time>hostTime && !fmod(next-sample,period));
        assert(!(*d)->StopIO(d,dev,0));
    }
    puts("wrap, missing data, restart, negative controls and clock OK");
    // Accelerated timeline, including a 32-bit frame rollover. A second
    // reader joining and leaving must not clear the first client's audio.
    constexpr SInt64 base=(SInt64(1)<<32)-512;
    constexpr int blocks[]={32,64,127,256,480,512,1024,2048};
    Frame sent[2048], received[2048];
    long long frames=0;
    for (int pass=0;pass<200;pass++) {
        assert(!(*d)->StartIO(d,dev,0));
        SInt64 t=base;
        transfer(true,t,received,32);
        for (int j=0;j<32;j++) assert(!received[j].l && !received[j].r);
        for (int b=0;b<256;b++) {
            int n=blocks[b%8];
            for (int j=0;j<n;j++) {
                float x=float((t+j+pass)%8191+1)/8192;
                sent[j]={x,-x};
            }
            transfer(false,t,sent,n);
            if (!b) assert(!(*d)->StartIO(d,dev,1));
            transfer(true,t,received,n,1);
            assert(!memcmp(sent,received,n*sizeof(Frame)));
            if (b==255) assert(!(*d)->StopIO(d,dev,1));
            transfer(true,t,received,n);
            assert(!memcmp(sent,received,n*sizeof(Frame)));
            t+=n;
            frames+=n;
        }
        // More than one ring has elapsed. Both stale and future reads must be silent.
        for (auto pos:{base,t}) {
            transfer(true,pos,received,32);
            for (int j=0;j<32;j++) assert(!received[j].l && !received[j].r);
        }
        assert(!(*d)->StopIO(d,dev,0));
    }
    printf("200 restarts, two clients, 32-bit rollover, %lld frames OK\n",frames);
    (*d)->Release(d);
    (*d)->Release(d);
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
}
