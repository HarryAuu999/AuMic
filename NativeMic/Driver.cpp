#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <mach/mach_time.h>
#include <atomic>
#include <cstring>
#include <cmath>

namespace {
using Driver = AudioServerPlugInDriverRef;
using Address = const AudioObjectPropertyAddress*;
using Client = const AudioServerPlugInClientInfo*;
using Cycle = const AudioServerPlugInIOCycleInfo*;
constexpr UInt32 plugin=kAudioObjectPlugInObject, device=2, input=3, output=4;
constexpr UInt32 rate=48000, period=16384, capacity=65536;
constexpr AudioStreamBasicDescription format{rate,kAudioFormatLinearPCM,
    kAudioFormatFlagsNativeFloatPacked,8,1,8,2,32,0};
constexpr OSStatus bad=kAudioHardwareIllegalOperationError;
constexpr OSStatus unknown=kAudioHardwareUnknownPropertyError;
constexpr OSStatus small=kAudioHardwareBadPropertySizeError;
std::atomic<ULONG> refs{1};
std::atomic<UInt32> running{0};
static_assert(std::atomic<UInt64>::is_always_lock_free);
struct Slot {
    std::atomic<UInt64> stamp{0}, stereo{0};
};
Slot ring[capacity];
UInt64 origin;
double ticksPerFrame;

ULONG retain(void*) { return ++refs; }
ULONG release(void*) { return --refs; }
HRESULT query(void* self, REFIID id, void** result) {
    if (!result) return E_POINTER;
    auto uuid=CFUUIDCreateFromUUIDBytes(nullptr,id);
    bool ok=CFEqual(uuid,IUnknownUUID) || CFEqual(uuid,kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    *result=ok ? self : nullptr;
    if (ok) retain(self);
    return ok ? S_OK : E_NOINTERFACE;
}
OSStatus initialize(Driver, AudioServerPlugInHostRef) {
    mach_timebase_info_data_t t{};
    mach_timebase_info(&t);
    ticksPerFrame=1e9*t.denom/t.numer/rate;
    origin=mach_absolute_time();
    return 0;
}

// One descriptor path for discovery, sizing and reads. CF strings transfer a retain.
struct Reply {
    UInt32 limit;
    UInt32* size;
    void* dst;
    OSStatus bytes(const void* p, UInt32 n) const {
        if (dst && limit<n) return small;
        if (dst && n) memcpy(dst,p,n);
        if (size) *size=n;
        return 0;
    }
    template<class T> OSStatus send(T v) const { return bytes(&v,sizeof v); }
    OSStatus str(CFStringRef s) const {
        auto status=send(s);
        if (dst && !status) CFRetain(s);
        return status;
    }
};
OSStatus property(UInt32 id, Address a, Reply r, UInt32 qn=0, const void* q=nullptr) {
    if (!a || id<plugin || id>output) return kAudioHardwareBadObjectError;
    if (a->mElement!=0) return unknown;
    const auto key=a->mSelector, scope=a->mScope;
    const bool in=scope==kAudioObjectPropertyScopeInput;
    const bool out=scope==kAudioObjectPropertyScopeOutput;
    if (scope!=kAudioObjectPropertyScopeGlobal && !(id==device && (in||out))) return unknown;
    const UInt32 streams[]={input,output};
    const auto uid=CFSTR("com.aumic.lab.duplex.v1");
    switch (key) {
        case kAudioObjectPropertyBaseClass: return r.send(UInt32(kAudioObjectClassID));
        case kAudioObjectPropertyClass: return r.send(UInt32(id==plugin?kAudioPlugInClassID:
            id==device?kAudioDeviceClassID:kAudioStreamClassID));
        case kAudioObjectPropertyOwner: return r.send(UInt32(id==plugin?0:id==device?plugin:device));
        case kAudioObjectPropertyManufacturer: return r.str(CFSTR("AuMic"));
        case kAudioObjectPropertyName: return r.str(id==input?CFSTR("GoldMic Input"):
            id==output?CFSTR("GoldMic Feed"):CFSTR("GoldMic"));
        case kAudioObjectPropertyOwnedObjects:
            if (id==plugin) return r.send(device);
            if (id!=device) return r.bytes(nullptr,0);
            if (q && qn==4 && *(const UInt32*)q!=kAudioStreamClassID &&
                *(const UInt32*)q!=kAudioObjectClassID) return r.bytes(nullptr,0);
            return in||out?r.send(in?input:output):r.bytes(streams,sizeof streams);
    }
    if (id==plugin) switch (key) {
        case kAudioPlugInPropertyDeviceList: return r.send(device);
        case kAudioPlugInPropertyTranslateUIDToDevice:
            if (!r.dst) return r.send(0u);
            if (!q || qn!=sizeof(CFStringRef)) return small;
            return r.send(*(CFStringRef*)q && CFEqual(uid,*(CFStringRef*)q)?device:0u);
        case kAudioPlugInPropertyResourceBundle: return r.str(CFSTR(""));
        default: return unknown;
    }
    if (id==device) switch (key) {
        case kAudioDevicePropertyDeviceUID: return r.str(uid);
        case kAudioDevicePropertyModelUID: return r.str(CFSTR("com.aumic.lab.model"));
        case kAudioDevicePropertyTransportType: return r.send(UInt32(kAudioDeviceTransportTypeVirtual));
        case kAudioDevicePropertyRelatedDevices: return r.send(device);
        case kAudioDevicePropertyDeviceIsAlive: return r.send(1u);
        case kAudioDevicePropertyDeviceIsRunning: return r.send(running.load()?1u:0u);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: return r.send(in?1u:0u);
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyIsHidden: return r.send(0u);
        case kAudioDevicePropertyStreams:
            return in||out?r.send(in?input:output):r.bytes(streams,sizeof streams);
        case kAudioObjectPropertyControlList: return r.bytes(nullptr,0);
        case kAudioDevicePropertyNominalSampleRate: return r.send(double(rate));
        case kAudioDevicePropertyAvailableNominalSampleRates: return r.send(AudioValueRange{rate,rate});
        case kAudioDevicePropertyZeroTimeStampPeriod: return r.send(period);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            const UInt32 pair[]={1,2};
            return r.bytes(pair,sizeof pair);
        }
        default: return unknown;
    }
    switch (key) {
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyStartingChannel: return r.send(1u);
        case kAudioStreamPropertyDirection: return r.send(id==input?1u:0u);
        case kAudioStreamPropertyTerminalType: return r.send(UInt32(id==input?
            kAudioStreamTerminalTypeMicrophone:kAudioStreamTerminalTypeLine));
        case kAudioStreamPropertyLatency: return r.send(0u);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat: return r.send(format);
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return r.send(AudioStreamRangedDescription{format,{rate,rate}});
        default: return unknown;
    }
}

OSStatus timestamp(Driver,UInt32,UInt32,double* sample,UInt64* host,UInt64* seed) {
    auto frames=UInt64((mach_absolute_time()-origin)/ticksPerFrame/period)*period;
    *sample=frames;
    *host=origin+UInt64(frames*ticksPerFrame);
    *seed=1;
    return 0;
}
constexpr auto readOp=kAudioServerPlugInIOOperationReadInput;
constexpr auto writeOp=kAudioServerPlugInIOOperationWriteMix;
OSStatus io(Driver,UInt32 dev,UInt32 stream,UInt32,UInt32 op,UInt32 n,Cycle c,void* data,void*) {
    bool read=op==readOp;
    if (dev!=device || !c || !data || n>capacity ||
        !(read?stream==input:op==writeOp && stream==output)) return bad;
    double time=(read?c->mInputTime:c->mOutputTime).mSampleTime;
    if (!(time>=-double(capacity) && time<0x1p53)) return bad;
    auto first=SInt64(std::llround(time));
    auto buffer=static_cast<unsigned char*>(data);
    // HAL supplies one mixed writer. Publish the complete stereo pair between
    // invalidation and a unique absolute frame stamp. Misses never replay old PCM.
    for (UInt32 i=0;i<n;++i) {
        auto frame=first+i;
        auto& slot=ring[UInt64(frame)%capacity];
        UInt64 tag=UInt64(frame)+capacity+1;
        UInt64 pair=0;
        if (read) {
            if (slot.stamp.load()==tag) {
                pair=slot.stereo.load();
                if (slot.stamp.load()!=tag) pair=0;
            }
            memcpy(buffer+8*i,&pair,8);
        } else {
            memcpy(&pair,buffer+8*i,8);
            slot.stamp.store(0);
            slot.stereo.store(pair);
            slot.stamp.store(tag);
        }
    }
    return 0;
}
OSStatus boundary(Driver,UInt32,UInt32,UInt32,UInt32,Cycle) { return 0; }
OSStatus client(Driver,UInt32 id,Client) { return id==device?0:bad; }
OSStatus change(Driver,UInt32,UInt64,void*) { return bad; }
AudioServerPlugInDriverInterface table{
    nullptr,query,retain,release,initialize,
    [](Driver,CFDictionaryRef,Client,UInt32*)->OSStatus{return kAudioHardwareUnsupportedOperationError;},
    [](Driver,UInt32)->OSStatus{return kAudioHardwareUnsupportedOperationError;},
    client,client,change,change,
    [](Driver,UInt32 id,pid_t,Address a)->Boolean{return !property(id,a,{});},
    [](Driver,UInt32 id,pid_t,Address a,Boolean* v){*v=false; return property(id,a,{});},
    [](Driver,UInt32 id,pid_t,Address a,UInt32 n,const void* q,UInt32* s){
        return property(id,a,{0,s,nullptr},n,q);
    },
    [](Driver,UInt32 id,pid_t,Address a,UInt32 n,const void* q,UInt32 cap,UInt32* s,void* p){
        return property(id,a,{cap,s,p},n,q);
    },
    [](Driver,UInt32,pid_t,Address,UInt32,const void*,UInt32,const void*){return bad;},
    [](Driver,UInt32 id,UInt32)->OSStatus{
        if (id!=device) return bad;
        if (++running==1) for (auto& slot:ring) slot.stamp.store(0);
        return 0;
    },
    [](Driver,UInt32 id,UInt32)->OSStatus{
        if (id!=device || !running) return bad;
        --running;
        return 0;
    },
    timestamp,
    [](Driver,UInt32,UInt32,UInt32 op,Boolean* doIt,Boolean* inPlace)->OSStatus{
        *doIt=op==readOp || op==writeOp;
        *inPlace=true;
        return 0;
    },
    boundary,io,boundary
};
auto instance=&table;
}
extern "C" __attribute__((visibility("default"))) void* AuMicFactory(CFAllocatorRef,CFUUIDRef type) {
    if (!CFEqual(type,kAudioServerPlugInTypeUUID)) return nullptr;
    retain(&instance);
    return &instance;
}
