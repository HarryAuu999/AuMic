#pragma once
#include <cmath>
#include <cstdio>
#include <vector>
namespace signalTest {
constexpr int hz=48000, length=hz/2;
struct Frame { float l,r; };
static_assert(sizeof(Frame)==8);
inline std::vector<Frame> tone(int frequency) {
    std::vector<Frame> v(length);
    for (int i=0;i<length;i++) {
        float x=0.25*std::cos(2*M_PI*frequency*i/hz);
        v[i]={x,x};
    }
    return v;
}
// Cosine starts and ends close to full amplitude, exposing even a one-frame trim.
inline bool verify(const std::vector<Frame>& v,int frequency) {
    int first=-1,last=-1,crossings=0;
    for (int i=0;i<int(v.size());++i) {
        auto [l,r]=v[i];
        if (!std::isfinite(l) || !std::isfinite(r) || std::abs(l-r)>1e-5) return false;
        if (std::abs(l)>1e-6 || std::abs(r)>1e-6) {
            if (first<0) first=i;
            last=i;
        }
    }
    if (first<hz/10 || last-first+1!=length || int(v.size())-last-1<hz/2) return false;
    double peakError=0;
    for (int i=first;i<=last;i++) {
        if (i>first && v[i-1].l>0 && v[i].l<=0) ++crossings;
        double expected=0.25*std::cos((i-first)*frequency*(2*M_PI/hz));
        peakError=std::max(peakError,std::abs(expected-v[i].l));
    }
    printf("%d Hz, %d frames, edges %.6f/%.6f, silent frames %d/%zu, max error %.2g\n",
        crossings*2,last-first+1,v[first].l,v[last].l,first,v.size()-last-1,peakError);
    return crossings*2==frequency && peakError<1e-5;
}
}
