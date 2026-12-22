#pragma once
// Runs outside the IOProc. The independent reader never writes audio to disk.
namespace monitor {
using namespace signalTest;
bool analyze(const std::vector<Frame>& frames) {
    size_t pos=0;
    for (int frequency:{800,1200,1600}) {
        size_t quiet=pos;
        while (pos<frames.size() && std::abs(frames[pos].l)<0.015) ++pos;
        if (pos-quiet<hz/10 || pos==frames.size()) return false;
        size_t first=pos,last=pos;
        double re=0,im=0,energy=0;
        for (;pos<frames.size() && pos-last<480;++pos) {
            auto [l,r]=frames[pos];
            if (!std::isfinite(l) || !std::isfinite(r) || std::abs(l-r)>1e-4) return false;
            if (std::abs(l)>=0.015) last=pos;
            double phase=2*M_PI*frequency*(pos-first)/hz;
            re+=l*std::cos(phase);
            im+=l*std::sin(phase);
            energy+=l*l;
        }
        auto n=last-first+1;
        double fraction=2*(re*re+im*im)/(energy*n);
        printf("HAL %d Hz: %zu active frames, %.3f energy at target frequency\n",frequency,n,fraction);
        // Allow filter ringing at the 16 -> 48 kHz conversion boundary.
        if (n<length-48 || n>length+96 || !(fraction>0.96)) return false;
    }
    if (pos+hz/3>frames.size()) return false;
    for (;pos<frames.size();++pos) if (std::abs(frames[pos].l)>1e-5 || std::abs(frames[pos].r)>1e-5) return false;
    return true;
}
// Keep counters only during a live Watch test. No voice samples are retained.
struct Levels {
    std::atomic<unsigned> frames{0}, voiced{0}, last{0};
    std::atomic<bool> error{false};
    static OSStatus process(ID,const AudioTimeStamp*,const AudioBufferList* in,const AudioTimeStamp*,
                            AudioBufferList*,const AudioTimeStamp*,void* context) {
        auto& state=*static_cast<Levels*>(context);
        if (!in || in->mNumberBuffers!=1 || !in->mBuffers[0].mData ||
            in->mBuffers[0].mNumberChannels!=2 || in->mBuffers[0].mDataByteSize%sizeof(Frame)) {
            state.error=true;
            return 0;
        }
        auto& b=in->mBuffers[0];
        auto data=static_cast<const float*>(b.mData);
        auto cursor=state.frames.load(), count=state.voiced.load(), last=state.last.load();
        for (unsigned i=0;i<b.mDataByteSize/sizeof(Frame);++i,++cursor) {
            if (std::abs(data[2*i])>0.002f) { ++count; last=cursor+1; }
        }
        state.last=last;
        state.voiced=count;
        state.frames=cursor;
        return 0;
    }
};
static_assert(std::atomic<unsigned>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);
int live(ID id) {
    Levels levels;
    AudioDeviceIOProcID proc{};
    check(AudioDeviceCreateIOProcID(id,Levels::process,&levels,&proc),"create level reader");
    check(AudioDeviceStart(id,proc),"start level reader");
    for (int i=0;i<500 && levels.frames<hz/8 && !levels.error;++i) usleep(10000);
    if (!levels.error && levels.frames>=hz/8) {
        puts("reader ready");
        for (int i=0;i<31000 && !levels.error;++i) {
            if (levels.voiced>480 && levels.frames.load()>levels.last.load()+hz*3) break;
            usleep(10000);
        }
    }
    check(AudioDeviceStop(id,proc),"stop level reader");
    check(AudioDeviceDestroyIOProcID(id,proc),"destroy level reader");
    auto voiced=levels.voiced.load(), quiet=levels.frames.load()-levels.last.load();
    printf("HAL Watch: %u frames above threshold, %u trailing quiet frames\n",voiced,quiet);
    return !levels.error && voiced>480 && quiet>hz/2 ? 0:7;
}
int run(ID id,bool watch) {
    alarm(watch?330:20);
    if (get<UInt32>(id,kAudioDevicePropertyDeviceIsRunningSomewhere)) return 6;
    if (watch) return live(id);
    Endpoint reader{std::vector<Frame>(hz*8),false};
    reader.start(id);
    reader.wait(hz/8);
    puts("reader ready");
    while (reader.pos<reader.data.size() && !reader.error) usleep(10000);
    reader.stop(id);
    return !reader.error && analyze(reader.data)?0:7;
}
}
