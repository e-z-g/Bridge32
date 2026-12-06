#include "sdkstubs.h"

#include "Bridge.h"
#include "core/Log.h"
#include "core/Runtime.h"

#include <cstring>
#include <mutex>
#include <set>
#include <string>

namespace b32::objc {

namespace {

// Each class is either stubbed whole (`selectors` null: its API is class
// methods and singletons) or only in the listed methods (ad views the game
// may add to its layout, which must still be real views). A whole stub keeps
// its singleton real, an object whose methods all do nothing, since apps put
// it in collections (Fabric's [Fabric with:@[CrashlyticsKit]]): its
// +shared.../+default... getters run as written and its init methods return
// self untouched.
struct Rule {
    const char *sdk;
    const char *cls;
    const char *const *selectors;
};

constexpr const char *kGADView[] = {"loadRequest:", nullptr};
constexpr const char *kGADFullscreen[] = {"loadRequest:", "loadRequest:withAdUnitID:", "presentFromRootViewController:",
                                          "isReady", "hasBeenUsed", nullptr};

constexpr Rule kRules[] = {
    {"Flurry", "Flurry", nullptr},
    {"Flurry", "FlurryAnalytics", nullptr},
    {"Flurry", "FlurryAds", nullptr},
    {"Facebook", "Facebook", nullptr},
    {"Facebook", "FBSession", nullptr},
    {"Facebook", "FBSettings", nullptr},
    {"Facebook", "FBAppEvents", nullptr},
    {"Facebook", "FBAppCall", nullptr},
    {"Facebook", "FBSDKApplicationDelegate", nullptr},
    {"Facebook", "FBSDKAppEvents", nullptr},
    {"Facebook", "FBSDKSettings", nullptr},
    {"Facebook", "FBSDKAccessToken", nullptr},
    {"Facebook", "FBSDKLoginManager", nullptr},
    {"AdMob", "GADMobileAds", nullptr},
    {"AdMob", "GADBannerView", kGADView},
    {"AdMob", "DFPBannerView", kGADView},
    {"AdMob", "GADInterstitial", kGADFullscreen},
    {"AdMob", "DFPInterstitial", kGADFullscreen},
    {"AdMob", "GADRewardBasedVideoAd", kGADFullscreen},
    {"Chartboost", "Chartboost", nullptr},
    {"Chartboost", "CBAnalytics", nullptr},
    {"Vungle", "VungleSDK", nullptr},
    {"Vungle", "VGVunglePub", nullptr},
    {"AdColony", "AdColony", nullptr},
    {"Google Analytics", "GAI", nullptr},
    {"Google Analytics", "GANTracker", nullptr},
    // Builds a subclass of the app delegate at run time to watch it (AIDA64).
    {"Firebase Analytics", "FIRAAppDelegateProxy", nullptr},
    {"Crashlytics", "Crashlytics", nullptr},
    {"Crashlytics", "Fabric", nullptr},
    // Gameplay recording, which needs CVOpenGLESTextureCaches over the
    // game's GL context (Nimble Quest).
    {"Everyplay", "Everyplay", nullptr},
    {"Everyplay", "EveryplayCapture", nullptr},
    {"Everyplay", "EveryplayFeatures", nullptr},
    {"Everyplay", "EveryplayFaceCam", nullptr},
};

// The routines are the guest's own code: ARM for iOS programs, x86 and PowerPC for the Mac's (the Facebook SDK in
// G5's Mac games, Special Enquiry Detail, reached an ARM "bx lr" from i386 code).
GuestAddr routine(Runtime &rt, std::initializer_list<uint32_t> armWords, std::initializer_list<uint8_t> x86Bytes,
                  std::initializer_list<uint32_t> ppcWords) {
#if defined(B32_GUEST_I386)
    (void)armWords, (void)ppcWords;
    GuestAddr addr = rt.heap().alloc(uint32_t(x86Bytes.size()));
    uint32_t at = 0;
    for (uint8_t b : x86Bytes) rt.mem().write<uint8_t>(addr + at++, b);
#else
#if defined(B32_GUEST_PPC)
    const std::initializer_list<uint32_t> &words = ppcWords;
    (void)armWords;
#else
    const std::initializer_list<uint32_t> &words = armWords;
    (void)ppcWords;
#endif
    (void)x86Bytes;
    GuestAddr addr = rt.heap().alloc(uint32_t(words.size() * 4));
    uint32_t at = 0;
    for (uint32_t w : words) rt.mem().write<uint32_t>(addr + 4 * at++, w);
#endif
    return addr;
}

// nil, 0, NO and 64-bit 0 alike. ARM: mov r0, #0; mov r1, #0; bx lr (0.0 too, soft-float). x86: xor eax, eax;
// xor edx, edx; ret. PowerPC: li r3, 0; li r4, 0; blr.
GuestAddr zeroRoutine(Runtime &rt) {
    static GuestAddr routine_ = routine(rt, {0xe3a00000, 0xe3a01000, 0xe12fff1e}, {0x31, 0xc0, 0x31, 0xd2, 0xc3},
                                        {0x38600000, 0x38800000, 0x4e800020});
    return routine_;
}

// Returns self as it came. ARM: bx lr (self in r0). x86: mov eax, [esp+4]; ret. PowerPC: blr (self in r3).
GuestAddr selfRoutine(Runtime &rt) {
    static GuestAddr routine_ = routine(rt, {0xe12fff1e}, {0x8b, 0x44, 0x24, 0x04, 0xc3}, {0x4e800020});
    return routine_;
}

// An empty NSString, for stubbed getters whose callers go straight on to -UTF8String (Flurry's
// +getFlurryAgentVersion in Angry Birds Friends, fed to strlen). ARM: ldr r0, [pc]; bx lr; .word string.
// x86: mov eax, string; ret. PowerPC: lis r3, hi; ori r3, r3, lo; blr.
GuestAddr emptyStringRoutine(Bridge &bridge, Runtime &rt) {
    static GuestAddr routine_ = [&] {
        GuestAddr empty = bridge.toGuest(@"");
        return routine(rt, {0xe59f0000, 0xe12fff1e, empty},
                       {0xb8, uint8_t(empty), uint8_t(empty >> 8), uint8_t(empty >> 16), uint8_t(empty >> 24), 0xc3},
                       {0x3c600000 | (empty >> 16), 0x60630000 | (empty & 0xffff), 0x4e800020});
    }();
    return routine_;
}

// An object getter whose name says it hands back text.
bool returnsText(const GuestMethod &method, const char *name) {
    if (method.types.empty() || method.types[0] != '@' || std::strchr(name, ':')) return false;
    for (const char *word : {"Version", "version", "Name", "name", "Identifier", "identifier", "String", "Key", "ID"})
        if (std::strstr(name, word)) return true;
    return false;
}

bool startsWith(const char *s, const char *prefix) { return std::strncmp(s, prefix, std::strlen(prefix)) == 0; }

bool listed(const char *const *selectors, const char *name) {
    for (; *selectors; selectors++)
        if (std::strcmp(*selectors, name) == 0) return true;
    return false;
}

}  // namespace

void stubSdkClass(Bridge &bridge, Runtime &rt, ClassInfo *cls) {
    static const bool disabled = getenv("B32_NO_SDK_STUBS") != nullptr;
    if (disabled || cls->isMeta) return;
    const Rule *rule = nullptr;
    for (const Rule &r : kRules)
        if (cls->name == r.cls) rule = &r;
    if (!rule) return;

    GuestAddr zero = zeroRoutine(rt);
    size_t count = 0;
    for (ClassInfo *info : {cls, cls->meta}) {
        for (auto &[sel, method] : info->methods) {
            const char *name = bridge.selName(sel);
            // Teardown stays real: a dealloc that returns without freeing
            // leaves a dead object for the next release to trip over.
            bool teardown = std::strcmp(name, "dealloc") == 0 || std::strcmp(name, ".cxx_destruct") == 0;
            if (rule->selectors ? !listed(rule->selectors, name) : teardown) continue;
            GuestAddr imp = zero;
            if (!rule->selectors) {
                bool singleton = info->isMeta && (startsWith(name, "shared") || startsWith(name, "default"));
                if (singleton) continue;
                if (!info->isMeta && startsWith(name, "init")) imp = selfRoutine(rt);
                else if (returnsText(method, name)) imp = emptyStringRoutine(bridge, rt);
            }
            method.imp = imp;
            // The guest's own method_t too, where its runtime and reflection read the IMP.
            if (method.entry) rt.mem().write<uint32_t>(method.entry + 8, imp);
            count++;
        }
    }
    static std::mutex lock;
    static std::set<std::string> logged;
    std::lock_guard guard(lock);
    if (logged.insert(rule->sdk).second) log("stubbing the %s SDK compiled into the app", rule->sdk);
    log("  %s: %zu methods return nil/0 (or an empty string)", cls->name.c_str(), count);
}

}  // namespace b32::objc
