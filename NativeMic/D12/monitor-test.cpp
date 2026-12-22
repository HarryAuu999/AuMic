#define main probeMain
#include "../probe.cpp"
#undef main
#include <cassert>
int main() {
    monitor::Levels levels;
    float stereo[]={0,0,0.003f,0.003f,-0.01f,-0.01f,0,0};
    AudioBufferList input{1,{{2,sizeof stereo,stereo}}};
    for (int i=0;i<2;i++)
        assert(!monitor::Levels::process(0,nullptr,&input,nullptr,nullptr,nullptr,&levels));
    assert(levels.frames==8 && levels.voiced==4 && levels.last==7 && !levels.error);
    input.mBuffers[0].mData=nullptr;
    monitor::Levels::process(0,nullptr,&input,nullptr,nullptr,nullptr,&levels);
    assert(levels.error);
    std::vector<Frame> frames;
    for (int f:{800,1200,1600}) {
        frames.resize(frames.size()+hz/2);
        auto wave=tone(f);
        frames.insert(frames.end(),wave.begin(),wave.end());
    }
    frames.resize(frames.size()+hz);
    assert(monitor::analyze(frames));
    frames.back()={1,1};
    assert(!monitor::analyze(frames));
    frames.back()={};
    frames.erase(frames.begin()+hz/2,frames.begin()+hz/2+512);
    assert(!monitor::analyze(frames));
    auto wrong=tone(900);
    std::copy(wrong.begin(),wrong.end(),frames.begin()+hz/2);
    assert(!monitor::analyze(frames));
}
