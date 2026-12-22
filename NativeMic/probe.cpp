#include "Signal.hpp"
#include <CoreAudio/CoreAudio.h>
#include <atomic>
#include <algorithm>
#include <cstring>
#include <cstdlib>
#include <unistd.h>
using namespace signalTest;
using ID=AudioObjectID;
constexpr ID systemID=kAudioObjectSystemObject;
constexpr UInt32 global=kAudioObjectPropertyScopeGlobal;
void check(OSStatus status,const char* action) {
    if (status) {
        fprintf(stderr,"%s failed (%d)\n",action,status);
        exit(2);
    }
}
template<class T> T get(ID id,UInt32 selector,UInt32 scope=global) {
    AudioObjectPropertyAddress a{selector,scope,0};
    T value{};
    UInt32 n=sizeof(value);
    check(AudioObjectGetPropertyData(id,&a,0,nullptr,&n,&value),"property");
    if (n!=sizeof value) exit(2);
    return value;
}
ID findDevice(bool checkBusy) {
    AudioObjectPropertyAddress a{kAudioHardwarePropertyDevices,global,0};
    UInt32 n;
    check(AudioObjectGetPropertyDataSize(systemID,&a,0,nullptr,&n),"list size");
    std::vector<ID> ids(n/sizeof(ID));
    check(AudioObjectGetPropertyData(systemID,&a,0,nullptr,&n,ids.data()),"list");
    ID found=0;
    for (ID id:ids) {
        if (checkBusy && get<UInt32>(id,kAudioDevicePropertyDeviceIsRunningSomewhere)) {
            fprintf(stderr,"Audio device busy, defer system changes.\n");
            exit(6);
        }
        auto uid=get<CFStringRef>(id,kAudioDevicePropertyDeviceUID);
        if (CFEqual(uid,CFSTR("com.aumic.lab.duplex.v1"))) {
            if (found) exit(2);
            found=id;
        }
        CFRelease(uid);
    }
    return found;
}
struct Endpoint {
    std::vector<Frame> data;
    bool send;
    std::atomic<unsigned> pos{0};
    std::atomic<bool> error{false};
    AudioDeviceIOProcID proc{};
    static OSStatus process(ID,const AudioTimeStamp*,const AudioBufferList* in,const AudioTimeStamp*,
                            AudioBufferList* out,const AudioTimeStamp*,void* context) {
        auto& e=*static_cast<Endpoint*>(context);
        auto list=e.send?out:in;
        if (!list || list->mNumberBuffers!=1 || !list->mBuffers[0].mData ||
            list->mBuffers[0].mNumberChannels!=2 || list->mBuffers[0].mDataByteSize%8) {
            e.error=true;
            return 0;
        }
        auto& b=list->mBuffers[0];
        auto offset=e.pos.load();
        auto count=std::min(e.data.size()-offset,b.mDataByteSize/sizeof(Frame));
        if (e.send) {
            memset(b.mData,0,b.mDataByteSize);
            if (count) memcpy(b.mData,e.data.data()+offset,count*sizeof(Frame));
        } else if (count) memcpy(e.data.data()+offset,b.mData,count*sizeof(Frame));
        e.pos.store(offset+count);
        return 0;
    }
    void start(ID id) {
        printf("creating %s\n", send?"writer":"reader");
        check(AudioDeviceCreateIOProcID(id,process,this,&proc),"create IOProc");
        puts("starting");
        check(AudioDeviceStart(id,proc),"start");
    }
    void wait(unsigned n) {
        for (int i=0;i<500 && pos<n && !error;++i) usleep(10000);
        if (error || pos<n) {
            fprintf(stderr,"callback failed or timed out (%u/%u frames)\n",pos.load(),n);
            exit(3);
        }
    }
    void stop(ID id) {
        check(AudioDeviceStop(id,proc),"stop");
        check(AudioDeviceDestroyIOProcID(id,proc),"destroy");
    }
};
#include "D12/Monitor.hpp"
int main(int argc,char** argv) {
    setbuf(stdout,nullptr);
    alarm(25);
    auto defaults=[]{
        return std::make_pair(get<ID>(systemID,kAudioHardwarePropertyDefaultInputDevice),
                              get<ID>(systemID,kAudioHardwarePropertyDefaultOutputDevice));
    };
    auto before=defaults();
    if (argc==2 && !strcmp(argv[1],"defaults")) {
        for (auto device:{before.first,before.second,get<ID>(systemID,kAudioHardwarePropertyDefaultSystemOutputDevice)}) {
            if (!device) return 2;
            auto uid=get<CFStringRef>(device,kAudioDevicePropertyDeviceUID);
            char buf[4096];
            if (!CFStringGetCString(uid,buf,sizeof buf,kCFStringEncodingUTF8)) return 2;
            puts(buf);
            CFRelease(uid);
        }
        return 0;
    }
    auto id=findDevice(argc==2 && !strcmp(argv[1],"idle"));
    if (!id) { puts("HAL: GoldMic absent"); return 4; }
    auto name=get<CFStringRef>(id,kAudioObjectPropertyName);
    if (!CFEqual(name,CFSTR("GoldMic")) || before.first==id || before.second==id ||
        get<UInt32>(id,kAudioDevicePropertyTransportType)!=kAudioDeviceTransportTypeVirtual) return 5;
    CFRelease(name);
    for (auto scope:{kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput}) {
        auto stream=get<ID>(id,kAudioDevicePropertyStreams,scope);
        auto f=get<AudioStreamBasicDescription>(stream,kAudioStreamPropertyVirtualFormat);
        if (f.mSampleRate!=hz || f.mChannelsPerFrame!=2 || f.mBytesPerFrame!=8 ||
            f.mFormatID!=kAudioFormatLinearPCM || f.mFormatFlags!=kAudioFormatFlagsNativeFloatPacked)
            return 5;
    }
    puts("HAL: GoldMic com.aumic.lab.duplex.v1 duplex float32 48k stereo OK");
    if (argc==2 && !strcmp(argv[1],"tones")) return monitor::run(id,false);
    if (argc==2 && !strcmp(argv[1],"watch")) return monitor::run(id,true);
    if (argc!=2 || strcmp(argv[1],"test")) return 0;
    for (int f:{1000,1500}) {
        if (get<UInt32>(id,kAudioDevicePropertyDeviceIsRunningSomewhere)) return 6;
        Endpoint reader{std::vector<Frame>(hz*3),false}, writer{tone(f),true};
        reader.start(id);
        reader.wait(hz/4);
        writer.start(id);
        writer.wait(length);
        usleep(150000);
        writer.stop(id);
        reader.wait(reader.data.size());
        reader.stop(id);
        if (!verify(reader.data,f) || before!=defaults()) {
            size_t nonzero=0;
            for (auto x:reader.data) if (std::abs(x.l)>1e-6) ++nonzero;
            fprintf(stderr,"verification failed, nonzero frames: %zu\n",nonzero);
            return 7;
        }
        usleep(500000);
    }
    puts("HAL restart OK, defaults unchanged");
    return 0;
}
