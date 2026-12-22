CXX = xcrun clang++
FLAGS = -std=c++17 -Wall -Wextra -Werror -O2 -framework CoreFoundation
B = build/GoldMic.driver
D = $(B)/Contents/MacOS/GoldMic
.PHONY: test all
all: $(D) build/probe
$(D): Driver.cpp Info.plist
	mkdir -p $(@D)
	plutil -lint Info.plist
	cp Info.plist $(B)/Contents/
	$(CXX) $(FLAGS) -bundle -fvisibility=hidden -fno-exceptions -fno-rtti $< -o $@
	codesign --force --sign - $(B)
build/%: %.cpp
	mkdir -p build
	$(CXX) $(FLAGS) -framework CoreAudio $< -o $@
test: build/isolate $(D)
	codesign --verify --strict $(B)
	build/isolate $(B)
build/isolate build/probe: Signal.hpp
build/probe: D12/Monitor.hpp
