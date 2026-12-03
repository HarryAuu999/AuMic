// Minimal CoreAudio compatibility probe. AudioQueue callbacks run on the main
// CFRunLoop, touch preallocated memory only, and never do file/network I/O.
#include <AudioToolbox/AudioToolbox.h>
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <csignal>
static volatile std::sig_atomic_t quitRequested = 0;
#include <fstream>
#include <iostream>
#include <libproc.h>
#include <map>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

static void check(OSStatus status, const char* operation) {
    if (status) throw std::runtime_error(std::string(operation)+": OSStatus "+std::to_string(status));
}
static AudioObjectPropertyAddress address(AudioObjectPropertySelector selector, AudioObjectPropertyScope scope=kAudioObjectPropertyScopeGlobal) {
    return {selector,scope,kAudioObjectPropertyElementMain};
}
template<class T> static T property(AudioObjectID id, AudioObjectPropertySelector selector) {
    T value{}; UInt32 size=sizeof(value); auto a=address(selector);
    check(AudioObjectGetPropertyData(id,&a,0,nullptr,&size,&value),"read audio property"); return value;
}
static std::string textProperty(AudioObjectID id, AudioObjectPropertySelector selector) {
    auto value=property<CFStringRef>(id,selector); char buffer[2048]{};
    if (!value) return "";
    CFStringGetCString(value,buffer,sizeof(buffer),kCFStringEncodingUTF8); CFRelease(value); return buffer;
}
static std::string quote(const std::string& text) {
    std::string result="\"";
    for (unsigned char ch:text) { if(ch=='"'||ch=='\\') result+='\\'; if(ch>=32)result+=ch; }
    return result+'"';
}
struct InputSnapshot {
    std::vector<std::string> clients;
    size_t reading = 0;
    size_t unavailable = 0;
    const char* activity() const {
        if (reading) return "reading";
        if (clients.empty() || unavailable) return "unknown";
        return "idle";
    }
    std::string json() const {
        std::string rows = "[";
        for (const auto& row : clients) {
            if (rows.size() > 1) rows += ',';
            rows += row;
        }
        return "{\"activity\":\"" + std::string(activity()) + "\",\"processes\":" + rows + "]}";
    }
};

// An audio helper may report a generic bundle ID. Verify the ID of its enclosing app.
static bool ownedByTarget(pid_t pid, const std::string& target, std::map<std::string, bool>& knownApps) {
    char buffer[PROC_PIDPATHINFO_MAXSIZE]{};
    if (proc_pidpath(pid, buffer, sizeof(buffer)) <= 0) return false;
    const std::string path(buffer);
    const auto end = path.find(".app/Contents/");
    if (end == std::string::npos) return false;
    const auto appPath = path.substr(0, end + 4);
    const auto [app, inserted] = knownApps.try_emplace(appPath, false);
    if (!inserted) return app->second;
    const auto url = CFURLCreateFromFileSystemRepresentation(nullptr,
        reinterpret_cast<const UInt8*>(appPath.data()), appPath.size(), true);
    if (!url) return false;
    const auto enclosingBundle = CFBundleCreate(nullptr, url);
    CFRelease(url);
    if (!enclosingBundle) return false;
    const auto bundle = CFBundleGetIdentifier(enclosingBundle);
    const auto expected = CFStringCreateWithCString(nullptr, target.c_str(), kCFStringEncodingUTF8);
    app->second = bundle && expected && CFEqual(bundle, expected);
    if (expected) CFRelease(expected);
    CFRelease(enclosingBundle);
    return app->second;
}

// Observes metadata only. In particular, the probe never opens an input stream.
static InputSnapshot processInputs(const std::string& targetBundle, std::map<std::string, bool>& knownApps) {
    auto list = address(kAudioHardwarePropertyProcessObjectList);
    UInt32 size = 0;
    check(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &list, 0, nullptr, &size), "audio process list size");
    std::vector<AudioObjectID> processes(size / sizeof(AudioObjectID));
    if (size) {
        check(AudioObjectGetPropertyData(kAudioObjectSystemObject, &list, 0, nullptr, &size, processes.data()), "audio process list");
        processes.resize(size / sizeof(AudioObjectID));
    }
    InputSnapshot snapshot;
    const std::string helperPrefix = targetBundle + ".";
    for (auto id : processes) {
        try {
            const auto pid = property<pid_t>(id, kAudioProcessPropertyPID);
            std::string bundle;
            try { bundle = textProperty(id, kAudioProcessPropertyBundleID); }
            catch (const std::runtime_error&) {}
            if (bundle != targetBundle && bundle.compare(0, helperPrefix.size(), helperPrefix) != 0 &&
                !ownedByTarget(pid, targetBundle, knownApps)) continue;
            auto runningProperty = address(kAudioProcessPropertyIsRunningInput);
            UInt32 running = 0;
            UInt32 runningSize = sizeof(running);
            const auto status = AudioObjectGetPropertyData(id, &runningProperty, 0, nullptr, &runningSize, &running);
            const bool unavailable = status || runningSize != sizeof(running);
            if (unavailable) snapshot.unavailable++;
            else if (running) snapshot.reading++;
            snapshot.clients.push_back("{\"pid\":" + std::to_string(pid) + ",\"bundle\":" + quote(bundle) +
                                       ",\"runningInput\":" + (unavailable ? "null" : running ? "true" : "false") + "}");
        } catch (const std::runtime_error&) {
            // A process can disconnect between listing audio clients and reading their properties.
            continue;
        }
    }
    std::sort(snapshot.clients.begin(), snapshot.clients.end());
    return snapshot;
}

static void observeInputs(const std::string& bundle, double seconds) {
    if (bundle.empty() || !std::isfinite(seconds) || seconds <= 0 || seconds > 120) {
        throw std::runtime_error("Usage: observe-input --bundle-id <bundle> --seconds <1-120>");
    }
    using clock = std::chrono::steady_clock;
    const auto started = clock::now();
    std::string previous;
    std::map<std::string, bool> knownApps;
    while (!quitRequested && clock::now() - started < std::chrono::duration<double>(seconds)) {
        std::string snapshot;
        try { snapshot = processInputs(bundle, knownApps).json(); }
        catch (const std::runtime_error&) { snapshot = InputSnapshot{}.json(); }
        if (snapshot != previous) {
            const auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(clock::now() - started).count();
            std::cout << "{\"elapsedMs\":" << elapsedMs
                      << ",\"uptimeNs\":" << clock_gettime_nsec_np(CLOCK_UPTIME_RAW) << "," << snapshot.substr(1) << std::endl;
            previous = snapshot;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
}
static UInt32 channels(AudioObjectID id, AudioObjectPropertyScope scope) {
    auto a=address(kAudioDevicePropertyStreamConfiguration,scope); UInt32 size=0;
    if(AudioObjectGetPropertyDataSize(id,&a,0,nullptr,&size)||!size)return 0;
    auto memory=std::vector<char>(size); auto list=reinterpret_cast<AudioBufferList*>(memory.data());
    check(AudioObjectGetPropertyData(id,&a,0,nullptr,&size,list),"stream configuration");
    UInt32 count=0;for(UInt32 i=0;i<list->mNumberBuffers;++i)count+=list->mBuffers[i].mNumberChannels;return count;
}
static std::vector<AudioObjectID> devices() {
    auto a=address(kAudioHardwarePropertyDevices);UInt32 size=0;
    check(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject,&a,0,nullptr,&size),"device count");
    std::vector<AudioObjectID> ids(size/sizeof(AudioObjectID));
    check(AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,0,nullptr,&size,ids.data()),"device list");return ids;
}
static AudioObjectID findDevice(const std::string& uid) {
    for(auto id:devices())if(textProperty(id,kAudioDevicePropertyDeviceUID)==uid)return id;
    throw std::runtime_error("Requested audio device unavailable; no default-device fallback");
}
static AudioObjectID defaultDevice(AudioObjectPropertySelector selector) {return property<AudioObjectID>(kAudioObjectSystemObject,selector);}
static void inventory() {
    auto input=defaultDevice(kAudioHardwarePropertyDefaultInputDevice),output=defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),system=defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice);
    std::cout<<"{\"defaultInputID\":"<<input<<",\"defaultOutputID\":"<<output<<",\"defaultSystemOutputID\":"<<system<<",\"devices\":[";
    bool first=true;for(auto id:devices()) {
        if(!first)std::cout<<',';first=false;
        std::cout<<"{\"id\":"<<id<<",\"uid\":"<<quote(textProperty(id,kAudioDevicePropertyDeviceUID))<<",\"name\":"<<quote(textProperty(id,kAudioObjectPropertyName))<<",\"inputChannels\":"<<channels(id,kAudioObjectPropertyScopeInput)<<",\"outputChannels\":"<<channels(id,kAudioObjectPropertyScopeOutput)<<",\"sampleRate\":"<<property<Float64>(id,kAudioDevicePropertyNominalSampleRate)<<'}';
    }std::cout<<"]}\n";
}
static uint32_t u32(const char* p){uint32_t v;memcpy(&v,p,4);return v;}
static uint16_t u16(const char* p){uint16_t v;memcpy(&v,p,2);return v;}
static std::vector<int16_t> readWAV(const std::string& file) {
    std::ifstream in(file,std::ios::binary);if(!in)throw std::runtime_error("Cannot open reference WAV");
    std::vector<char> data((std::istreambuf_iterator<char>(in)),{});
    if(data.size()<44||memcmp(data.data(),"RIFF",4)||memcmp(data.data()+8,"WAVE",4))throw std::runtime_error("Expected WAV");
    bool format=false;size_t payload=0,count=0;
    for(size_t offset=12;offset+8<=data.size();) {
        uint32_t n=u32(data.data()+offset+4);size_t begin=offset+8;if(n>data.size()-begin)throw std::runtime_error("Truncated WAV");
        if(!memcmp(data.data()+offset,"fmt ",4)&&n>=16)format=u16(data.data()+begin)==1&&u16(data.data()+begin+2)==2&&u32(data.data()+begin+4)==48000&&u16(data.data()+begin+14)==16;
        if(!memcmp(data.data()+offset,"data",4)){payload=begin;count=n;}
        offset=begin+n+(n&1);
    }
    if(!format||!payload||!count||count%4)throw std::runtime_error("Reference must be PCM16LE/48000/stereo");
    std::vector<int16_t> samples(count/2);memcpy(samples.data(),data.data()+payload,count);return samples;
}
static void writeWAV(const std::string& file,const std::vector<int16_t>& samples,size_t count,uint16_t channels=2) {
    std::ofstream out(file,std::ios::binary);auto word=[&](uint16_t n){out.write((char*)&n,2);};auto longword=[&](uint32_t n){out.write((char*)&n,4);};
    out.write("RIFF",4);longword(uint32_t(count*2+36));out.write("WAVEfmt ",8);longword(16);word(1);word(channels);longword(48000);longword(96000*channels);word(2*channels);word(16);out.write("data",4);longword(uint32_t(count*2));out.write((const char*)samples.data(),count*2);
    if(!out)throw std::runtime_error("Cannot write capture WAV");
}
static void pump(double seconds) {
    auto end=std::chrono::steady_clock::now()+std::chrono::duration<double>(seconds);
    while(!quitRequested && std::chrono::steady_clock::now()<end)CFRunLoopRunInMode(kCFRunLoopDefaultMode,0.02,false);
}
struct Capture {
    struct Anchor { size_t frame; uint64_t hostNanos; };
    std::vector<int16_t> samples;
    std::vector<Anchor> anchors;
    UInt32 channels=2;
    size_t count=0;
    bool overflow=false;
    bool reenqueue=true;
    bool timed=false;
    bool missingTime=false;
    OSStatus callbackError=0;
};
static void inputCallback(void* context,AudioQueueRef queue,AudioQueueBufferRef buffer,const AudioTimeStamp* start,UInt32,const AudioStreamPacketDescription*) {
    auto& capture=*static_cast<Capture*>(context);size_t n=buffer->mAudioDataByteSize/2;
    if(n>capture.samples.size()-capture.count){capture.overflow=true;return;}
    if(capture.timed && n>0) {
        if(!start || !(start->mFlags & kAudioTimeStampHostTimeValid) ||
           n%capture.channels || capture.anchors.size()==capture.anchors.capacity()) {
            capture.missingTime=true;
        } else {
            capture.anchors.push_back({capture.count/capture.channels, AudioConvertHostTimeToNanos(start->mHostTime)});
        }
    }
    memcpy(capture.samples.data()+capture.count,buffer->mAudioData,n*2);capture.count+=n;
    if(capture.reenqueue) { auto status=AudioQueueEnqueueBuffer(queue,buffer,0,nullptr); if(!capture.callbackError)capture.callbackError=status; }
}
static void outputCallback(void*,AudioQueueRef,AudioQueueBufferRef) {}
static void setQueueDevice(AudioQueueRef queue,const std::string& uid) {
    auto value=CFStringCreateWithCString(nullptr,uid.c_str(),kCFStringEncodingUTF8);
    auto result=AudioQueueSetProperty(queue,kAudioQueueProperty_CurrentDevice,&value,sizeof(value));CFRelease(value);check(result,"set queue device");
}
static void startTimedInput(AudioQueueRef& queue, Capture& capture, const AudioStreamBasicDescription& format,
                            const std::string& uid, double seconds) {
    capture.timed=true;
    capture.channels=format.mChannelsPerFrame;
    capture.samples.resize(size_t(std::ceil(seconds+2)*48000*capture.channels));
    capture.anchors.reserve(size_t(std::ceil(seconds+2)*20));
    check(AudioQueueNewInput(&format,inputCallback,&capture,CFRunLoopGetCurrent(),kCFRunLoopCommonModes,0,&queue),"create timestamped input");
    setQueueDevice(queue,uid);
    for(int i=0;i<3;++i) {
        AudioQueueBufferRef buffer;
        check(AudioQueueAllocateBuffer(queue,4800*format.mBytesPerFrame,&buffer),"allocate timestamped input");
        check(AudioQueueEnqueueBuffer(queue,buffer,0,nullptr),"enqueue timestamped input");
    }
    check(AudioQueueStart(queue,nullptr),"start timestamped input");
}
static void finishTimedInput(AudioQueueRef queue, Capture& capture, const std::string& prefix) {
    capture.reenqueue=false;
    check(AudioQueueStop(queue,true),"stop timestamped input");
    check(capture.callbackError,"timestamped input callback");
    if(capture.overflow || capture.missingTime || capture.anchors.size()<2) {
        throw std::runtime_error("Input did not supply complete Core Audio host timestamps");
    }
    writeWAV(prefix+".wav", capture.samples, capture.count, uint16_t(capture.channels));
    std::ofstream anchors(prefix+".timestamps");
    for(const auto& anchor: capture.anchors) anchors<<anchor.frame<<' '<<anchor.hostNanos<<'\n';
    if(!anchors) throw std::runtime_error("Cannot write input timestamp map");
}
static void acoustic(const std::string& referenceUID, const std::string& speakerUID,
                     const std::string& source, const std::string& folder) {
    if(folder.empty()) throw std::runtime_error("Acoustic capture requires a scratch directory");
    // Both inputs are explicit. The reference mic hears the same emitted pulses as the Watch.
    auto mic=findDevice(referenceUID), speaker=findDevice(speakerUID), loopback=findDevice("BlackHole2ch_UID");
    if(property<UInt32>(mic,kAudioDevicePropertyTransportType)!=kAudioDeviceTransportTypeBuiltIn ||
       property<UInt32>(speaker,kAudioDevicePropertyTransportType)!=kAudioDeviceTransportTypeBuiltIn ||
       channels(mic,kAudioObjectPropertyScopeInput)==0 ||
       channels(speaker,kAudioObjectPropertyScopeOutput)<2 ||
       channels(loopback,kAudioObjectPropertyScopeInput)!=2) {
        throw std::runtime_error("Acoustic capture requires the built-in mic, built-in speakers, and BlackHole 2ch");
    }
    auto originalInput=defaultDevice(kAudioHardwarePropertyDefaultInputDevice);
    auto originalOutput=defaultDevice(kAudioHardwarePropertyDefaultOutputDevice);
    auto originalSystem=defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice);
    auto samples=readWAV(source);
    const double duration=double(samples.size())/96000;
    if(duration<1 || duration>110) throw std::runtime_error("Invalid acoustic test signal duration");
    AudioStreamBasicDescription format{48000,kAudioFormatLinearPCM,kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,4,1,4,2,16,0};
    AudioStreamBasicDescription mono{48000,kAudioFormatLinearPCM,kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,2,1,2,1,16,0};
    AudioQueueRef output=nullptr, referenceQueue=nullptr, loopbackQueue=nullptr;
    Capture reference, returned;
    auto dispose = [&] {
        if(referenceQueue) AudioQueueDispose(referenceQueue,true);
        if(loopbackQueue) AudioQueueDispose(loopbackQueue,true);
        if(output) AudioQueueDispose(output,true);
    };
    try {
        check(AudioQueueNewOutput(&format,outputCallback,nullptr,CFRunLoopGetCurrent(),kCFRunLoopCommonModes,0,&output),"create acoustic output");
        setQueueDevice(output,speakerUID);
        AudioQueueBufferRef buffer;
        check(AudioQueueAllocateBuffer(output,UInt32(samples.size()*2),&buffer),"allocate test signal");
        memcpy(buffer->mAudioData,samples.data(),samples.size()*2);
        buffer->mAudioDataByteSize=UInt32(samples.size()*2);
        check(AudioQueueEnqueueBuffer(output,buffer,0,nullptr),"enqueue test signal");
        startTimedInput(referenceQueue, reference, mono, referenceUID, duration+3);
        startTimedInput(loopbackQueue, returned, format, "BlackHole2ch_UID", duration+3);
        pump(.5);
        check(AudioQueueStart(output,nullptr),"start test signal");
        pump(duration+2);
        check(AudioQueueStop(output,true),"stop test signal");
        if(quitRequested) throw std::runtime_error("Acoustic capture interrupted");
        finishTimedInput(referenceQueue, reference, folder+"/reference");
        finishTimedInput(loopbackQueue, returned, folder+"/returned");
        if(originalInput!=defaultDevice(kAudioHardwarePropertyDefaultInputDevice) ||
           originalOutput!=defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) ||
           originalSystem!=defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice)) {
            throw std::runtime_error("A system default audio device changed during the test");
        }
    } catch(...) { dispose(); throw; }
    dispose();
}
static void playback(const std::string& uid,const std::string& file,const std::string& captureFile,double minimumSeconds,double delay) {
    auto id=findDevice(uid);
    if(textProperty(id,kAudioObjectPropertyName).find("BlackHole")==std::string::npos)throw std::runtime_error("Probe only plays to explicit BlackHole device");
    if(channels(id,kAudioObjectPropertyScopeOutput)<2||(!captureFile.empty()&&channels(id,kAudioObjectPropertyScopeInput)<2))throw std::runtime_error("Expected duplex stereo device");
    auto inputBefore=defaultDevice(kAudioHardwarePropertyDefaultInputDevice),outputBefore=defaultDevice(kAudioHardwarePropertyDefaultOutputDevice),systemBefore=defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice);
    auto original=readWAV(file),samples=original;
    while(double(samples.size())/96000<minimumSeconds){samples.insert(samples.end(),48000,0);samples.insert(samples.end(),original.begin(),original.end());}
    double duration=double(samples.size())/96000;if(duration>120)throw std::runtime_error("Probe maximum 120 seconds");
    AudioStreamBasicDescription format{48000,kAudioFormatLinearPCM,kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,4,1,4,2,16,0};
    AudioQueueRef output=nullptr,input=nullptr;Capture capture;capture.samples.resize(size_t((duration+3)*96000));
    try {
        check(AudioQueueNewOutput(&format,outputCallback,nullptr,CFRunLoopGetCurrent(),kCFRunLoopCommonModes,0,&output),"create output queue");setQueueDevice(output,uid);
        AudioQueueBufferRef buffer;check(AudioQueueAllocateBuffer(output,UInt32(samples.size()*2),&buffer),"allocate output");memcpy(buffer->mAudioData,samples.data(),samples.size()*2);buffer->mAudioDataByteSize=UInt32(samples.size()*2);check(AudioQueueEnqueueBuffer(output,buffer,0,nullptr),"enqueue output");
        if(!captureFile.empty()) {
            check(AudioQueueNewInput(&format,inputCallback,&capture,CFRunLoopGetCurrent(),kCFRunLoopCommonModes,0,&input),"create input queue");setQueueDevice(input,uid);
            for(int i=0;i<3;++i){AudioQueueBufferRef b;check(AudioQueueAllocateBuffer(input,19200,&b),"allocate input");check(AudioQueueEnqueueBuffer(input,b,0,nullptr),"enqueue input");}
            check(AudioQueueStart(input,nullptr),"start input");pump(.5);
        }
        pump(delay);check(AudioQueueStart(output,nullptr),"start output");std::cerr<<"Playing known signal to "<<uid<<" for "<<duration<<" seconds\n";
        pump(duration+.7);check(AudioQueueStop(output,true),"stop output");
        if(input){capture.reenqueue=false;check(AudioQueueStop(input,true),"stop input");check(capture.callbackError,"capture callback");if(capture.overflow)throw std::runtime_error("Capture buffer overflow");writeWAV(captureFile,capture.samples,capture.count);}
        bool unchanged=inputBefore==defaultDevice(kAudioHardwarePropertyDefaultInputDevice)&&outputBefore==defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)&&systemBefore==defaultDevice(kAudioHardwarePropertyDefaultSystemOutputDevice);
        std::cout<<"{\"deviceUID\":"<<quote(uid)<<",\"sourceFrames\":"<<samples.size()/2<<",\"capturedFrames\":"<<capture.count/2<<",\"defaultDevicesUnchanged\":"<<(unchanged?"true":"false")<<"}\n";
    }catch(...){if(input)AudioQueueDispose(input,true);if(output)AudioQueueDispose(output,true);throw;}
    if(input)AudioQueueDispose(input,true);if(output)AudioQueueDispose(output,true);
}
static void captureOnly(const std::string& uid,const std::string& file,double duration) {
    auto id=findDevice(uid);
    if(uid!="BlackHole2ch_UID"||channels(id,kAudioObjectPropertyScopeInput)!=2)throw std::runtime_error("Capture only accepts explicit BlackHole stereo input");
    if(duration<1||duration>120||file.empty())throw std::runtime_error("Capture duration/path invalid");
    AudioStreamBasicDescription format{48000,kAudioFormatLinearPCM,kLinearPCMFormatFlagIsSignedInteger|kLinearPCMFormatFlagIsPacked,4,1,4,2,16,0};
    AudioQueueRef input=nullptr;Capture capture;capture.samples.resize(size_t((duration+2)*96000));
    try {
        check(AudioQueueNewInput(&format,inputCallback,&capture,CFRunLoopGetCurrent(),kCFRunLoopCommonModes,0,&input),"create input");setQueueDevice(input,uid);
        for(int i=0;i<3;++i){AudioQueueBufferRef b;check(AudioQueueAllocateBuffer(input,19200,&b),"allocate input");check(AudioQueueEnqueueBuffer(input,b,0,nullptr),"enqueue input");}
        check(AudioQueueStart(input,nullptr),"start input");pump(duration);capture.reenqueue=false;check(AudioQueueStop(input,true),"stop input");
        check(capture.callbackError,"capture callback");if(capture.overflow||!capture.count)throw std::runtime_error("Input overflow or no frames");writeWAV(file,capture.samples,capture.count);
        std::cout<<"{\"deviceUID\":"<<quote(uid)<<",\"capturedFrames\":"<<capture.count/2<<"}\n";
    }catch(...){if(input)AudioQueueDispose(input,true);throw;}if(input)AudioQueueDispose(input,true);
}
int main(int argc,char** argv) {
    std::signal(SIGINT, [](int){quitRequested=1;}); std::signal(SIGTERM, [](int){quitRequested=1;});
    try {
        if(argc<2||std::string(argv[1])=="devices"){inventory();return 0;}
        std::string command=argv[1],uid,file,capture,bundle,referenceUID,speakerUID;double seconds=0,delay=0;
        for(int i=2;i+1<argc;i+=2){std::string key=argv[i],value=argv[i+1];if(key=="--uid")uid=value;else if(key=="--wav")file=value;else if(key=="--capture")capture=value;else if(key=="--seconds")seconds=std::stod(value);else if(key=="--delay")delay=std::stod(value);else if(key=="--bundle-id")bundle=value;else if(key=="--reference-uid")referenceUID=value;else if(key=="--speaker-uid")speakerUID=value;else throw std::runtime_error("Unknown option");}
        if(command=="observe-input") { observeInputs(bundle,seconds); return 0; }
        if(command=="set-input") {
            auto id=findDevice(uid);if(!channels(id,kAudioObjectPropertyScopeInput))throw std::runtime_error("Not an input device");
            auto a=address(kAudioHardwarePropertyDefaultInputDevice);check(AudioObjectSetPropertyData(kAudioObjectSystemObject,&a,0,nullptr,sizeof(id),&id),"set default input");inventory();return 0;
        }
        if(command=="capture") { captureOnly(uid,capture,seconds); return 0; }
        if(command=="acoustic") { acoustic(referenceUID,speakerUID,file,capture); return 0; }
        if(command!="play"&&command!="loopback")throw std::runtime_error("Expected devices, set-input, play, loopback or acoustic");
        if(command=="loopback"&&capture.empty())throw std::runtime_error("Capture path required");
        if(delay<0||delay>15||seconds<0||seconds>120)throw std::runtime_error("Invalid probe duration");
        playback(uid,file,capture,seconds,delay);return 0;
    }catch(const std::exception& error){std::cerr<<error.what()<<'\n';return 1;}
}
