#include "../AudioFocusPolicy.h"
#include <cassert>
#include <cstring>
#include <iostream>
int main() {
    FBAudioInputs i{};
    i.appActive = true;
    assert(FBChooseAudio(i).policy == FBAudioPolicy::Preserve);
    i.otherAudio = true;
    assert(FBChooseAudio(i).policy == FBAudioPolicy::Yield);
    i.guard = true;
    assert(FBChooseAudio(i).policy == FBAudioPolicy::Yield);
    // A bounded explicit intent overrides the guard for every media entry.
    for (auto field : {&FBAudioInputs::inbound, &FBAudioInputs::reels,
                       &FBAudioInputs::feed, &FBAudioInputs::story, &FBAudioInputs::resume}) {
        i.*field = true;
        assert(FBChooseAudio(i).policy == FBAudioPolicy::Exclusive);
        i.appActive = false;
        assert(FBChooseAudio(i).policy == FBAudioPolicy::Yield);
        i.pip = true;
        assert(FBChooseAudio(i).policy == FBAudioPolicy::Exclusive);
        i.pip = false;
        i.appActive = true;
        i.*field = false;
        assert(FBChooseAudio(i).policy == FBAudioPolicy::Yield);
    }
    // Exhaust the Boolean input space; no generic tap can cause exclusivity.
    for (unsigned bits = 0; bits < 512; ++bits) {
        FBAudioInputs x{};
        x.pip = bits & 1; x.appActive = bits & 2; x.guard = bits & 4;
        x.otherAudio = bits & 8; x.inbound = bits & 16; x.resume = bits & 32;
        x.reels = bits & 64; x.feed = bits & 128; x.story = bits & 256;
        auto d = FBChooseAudio(x);
        bool intent = x.inbound || x.resume || x.reels || x.feed || x.story;
        assert((d.policy == FBAudioPolicy::Exclusive) == (x.pip || (x.appActive && intent)));
        if (!x.pip && (!x.appActive || (!intent && (x.guard || x.otherAudio))))
            assert(d.policy == FBAudioPolicy::Yield);
        if (!x.pip && x.appActive && !intent && !x.guard && !x.otherAudio)
            assert(d.policy == FBAudioPolicy::Preserve);
        assert(std::strlen(d.reason) > 0);
    }
    std::cout << "PASS: focus policy (512 combinations + intent/guard/PiP transitions)\n";
}
