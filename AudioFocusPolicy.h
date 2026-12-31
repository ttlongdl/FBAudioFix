#pragma once
// Platform-neutral policy used by all four AVAudioSession category hooks.
// Intent windows are supplied by the UI/deep-link layer; a generic tap is
// deliberately not an input. Preserve means forward the caller's category.
enum class FBAudioPolicy { Preserve, Exclusive, Yield };
struct FBAudioInputs {
    bool pip = false;
    bool appActive = false;
    bool guard = false;
    bool otherAudio = false;
    bool inbound = false;
    bool resume = false;
    bool reels = false;
    bool feed = false;
    bool story = false;
};
struct FBAudioDecision { FBAudioPolicy policy; const char *reason; };
inline FBAudioDecision FBChooseAudio(const FBAudioInputs &i) {
    if (i.pip) return {FBAudioPolicy::Exclusive, "pip"};
    if (!i.appActive) return {FBAudioPolicy::Yield, "inactive"};
    if (i.inbound) return {FBAudioPolicy::Exclusive, "videoLink"};
    if (i.reels) return {FBAudioPolicy::Exclusive, "reels"};
    if (i.feed) return {FBAudioPolicy::Exclusive, "feedVideo"};
    if (i.story) return {FBAudioPolicy::Exclusive, "story"};
    if (i.resume) return {FBAudioPolicy::Exclusive, "resume"};
    if (i.guard) return {FBAudioPolicy::Yield, "postReleaseGuard"};
    if (i.otherAudio) return {FBAudioPolicy::Yield, "passiveOtherAudio"};
    return {FBAudioPolicy::Preserve, "nativeNoOtherAudio"};
}
inline const char *FBPolicyName(FBAudioPolicy policy) {
    switch (policy) {
        case FBAudioPolicy::Preserve: return "preserve";
        case FBAudioPolicy::Exclusive: return "exclusive";
        case FBAudioPolicy::Yield: return "yield";
    }
    return "unknown";
}
