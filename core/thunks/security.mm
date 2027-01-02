// Security and CommonCrypto.
//
// The keychain isn't available to an ad hoc signed, sandboxed app, so it's an
// empty one that accepts writes: lookups find nothing, and adds, updates and
// deletes succeed. SDKs keep install identifiers there and make new ones.

#include "core/Log.h"
#include "core/Runtime.h"
#include "core/objc/Bridge.h"
#include "core/thunks/CTable.h"

#import <Foundation/Foundation.h>
#include <CommonCrypto/CommonCrypto.h>
#include <Security/Security.h>
#include <dlfcn.h>

#include <cstring>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using namespace b32;

// OSStatus SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result)
B32_THUNK(_SecItemCopyMatching) {
    c.args.ptr();
    if (GuestAddr result = c.args.ptr()) c.mem.write<uint32_t>(result, 0);
    c.ret(uint32_t(errSecItemNotFound));
}
B32_THUNK(_SecItemAdd) {
    c.args.ptr();
    if (GuestAddr result = c.args.ptr()) c.mem.write<uint32_t>(result, 0);
    c.ret(errSecSuccess);
}
B32_THUNK(_SecItemUpdate) { c.ret(errSecSuccess); }
B32_THUNK(_SecItemDelete) { c.ret(errSecSuccess); }

// void CCHmac(CCHmacAlgorithm, const void *key, size_t keyLength, const void *data,
//             size_t dataLength, void *macOut)
B32_THUNK(_CCHmac) {
    CCHmacAlgorithm algorithm = c.args.u32();
    GuestAddr key = c.args.ptr();
    size_t keyLength = c.args.u32();
    GuestAddr data = c.args.ptr();
    size_t dataLength = c.args.u32();
    GuestAddr out = c.args.ptr();
    CCHmac(algorithm, key ? c.mem.ptr<void>(key) : nullptr, keyLength, data ? c.mem.ptr<void>(data) : nullptr,
           dataLength, c.mem.ptr<void>(out));
}

// CCCryptorStatus CCCrypt(CCOperation, CCAlgorithm, CCOptions, const void *key, size_t keyLength,
//     const void *iv, const void *dataIn, size_t dataInLength, void *dataOut,
//     size_t dataOutAvailable, size_t *dataOutMoved)
B32_THUNK(_CCCrypt) {
    CCOperation op = c.args.u32();
    CCAlgorithm algorithm = c.args.u32();
    CCOptions options = c.args.u32();
    GuestAddr key = c.args.ptr();
    size_t keyLength = c.args.u32();
    GuestAddr iv = c.args.ptr(), in = c.args.ptr();
    size_t inLength = c.args.u32();
    GuestAddr out = c.args.ptr();
    size_t outAvailable = c.args.u32();
    GuestAddr moved = c.args.ptr();
    auto ptr = [&](GuestAddr p) { return p ? c.mem.ptr<void>(p) : nullptr; };
    size_t outMoved = 0;
    CCCryptorStatus status = CCCrypt(op, algorithm, options, ptr(key), keyLength, ptr(iv), ptr(in), inLength,
                                     ptr(out), outAvailable, &outMoved);
    if (moved) c.mem.write<uint32_t>(moved, uint32_t(outMoved));
    c.ret(uint32_t(status));
}

// CCCryptorRef: the guest holds a handle to the host's cryptor.
namespace {
CCCryptorRef cryptor(Call &c) { return static_cast<CCCryptorRef>(hostPointer(c.args.u32())); }
void *bytesAt(Call &c, GuestAddr p) { return p ? c.mem.ptr<void>(p) : nullptr; }
}  // namespace

// CCCryptorStatus CCCryptorCreate(CCOperation, CCAlgorithm, CCOptions, const void *key,
//     size_t keyLength, const void *iv, CCCryptorRef *cryptorRef)
B32_THUNK(_CCCryptorCreate) {
    CCOperation op = c.args.u32();
    CCAlgorithm algorithm = c.args.u32();
    CCOptions options = c.args.u32();
    GuestAddr key = c.args.ptr();
    size_t keyLength = c.args.u32();
    GuestAddr iv = c.args.ptr(), out = c.args.ptr();
    CCCryptorRef ref = nullptr;
    CCCryptorStatus status = CCCryptorCreate(op, algorithm, options, bytesAt(c, key), keyLength, bytesAt(c, iv), &ref);
    if (out) c.mem.write<uint32_t>(out, ref ? hostHandle(ref) : 0);
    c.ret(uint32_t(status));
}
// CCCryptorStatus CCCryptorCreateWithMode(CCOperation, CCMode, CCAlgorithm, CCPadding,
//     const void *iv, const void *key, size_t keyLength, const void *tweak, size_t tweakLength,
//     int numRounds, CCModeOptions, CCCryptorRef *cryptorRef)
B32_THUNK(_CCCryptorCreateWithMode) {
    CCOperation op = c.args.u32();
    CCMode mode = c.args.u32();
    CCAlgorithm algorithm = c.args.u32();
    CCPadding padding = c.args.u32();
    GuestAddr iv = c.args.ptr(), key = c.args.ptr();
    size_t keyLength = c.args.u32();
    GuestAddr tweak = c.args.ptr();
    size_t tweakLength = c.args.u32();
    int rounds = c.args.i32();
    CCModeOptions options = c.args.u32();
    GuestAddr out = c.args.ptr();
    CCCryptorRef ref = nullptr;
    CCCryptorStatus status = CCCryptorCreateWithMode(op, mode, algorithm, padding, bytesAt(c, iv), bytesAt(c, key),
                                                     keyLength, bytesAt(c, tweak), tweakLength, rounds, options, &ref);
    if (out) c.mem.write<uint32_t>(out, ref ? hostHandle(ref) : 0);
    c.ret(uint32_t(status));
}
// CCCryptorStatus CCCryptorUpdate(CCCryptorRef, const void *dataIn, size_t dataInLength,
//     void *dataOut, size_t dataOutAvailable, size_t *dataOutMoved)
B32_THUNK(_CCCryptorUpdate) {
    CCCryptorRef ref = cryptor(c);
    GuestAddr in = c.args.ptr();
    size_t inLength = c.args.u32();
    GuestAddr out = c.args.ptr();
    size_t outAvailable = c.args.u32();
    GuestAddr moved = c.args.ptr();
    size_t outMoved = 0;
    CCCryptorStatus status = CCCryptorUpdate(ref, bytesAt(c, in), inLength, bytesAt(c, out), outAvailable, &outMoved);
    if (moved) c.mem.write<uint32_t>(moved, uint32_t(outMoved));
    c.ret(uint32_t(status));
}
// CCCryptorStatus CCCryptorFinal(CCCryptorRef, void *dataOut, size_t dataOutAvailable, size_t *dataOutMoved)
B32_THUNK(_CCCryptorFinal) {
    CCCryptorRef ref = cryptor(c);
    GuestAddr out = c.args.ptr();
    size_t outAvailable = c.args.u32();
    GuestAddr moved = c.args.ptr();
    size_t outMoved = 0;
    CCCryptorStatus status = CCCryptorFinal(ref, bytesAt(c, out), outAvailable, &outMoved);
    if (moved) c.mem.write<uint32_t>(moved, uint32_t(outMoved));
    c.ret(uint32_t(status));
}
// size_t CCCryptorGetOutputLength(CCCryptorRef, size_t inputLength, bool final)
B32_THUNK(_CCCryptorGetOutputLength) {
    CCCryptorRef ref = cryptor(c);
    size_t inLength = c.args.u32();
    c.ret(uint32_t(CCCryptorGetOutputLength(ref, inLength, c.args.u32() & 0xff)));
}
// CCCryptorStatus CCCryptorReset(CCCryptorRef, const void *iv)
B32_THUNK(_CCCryptorReset) {
    CCCryptorRef ref = cryptor(c);
    c.ret(uint32_t(CCCryptorReset(ref, bytesAt(c, c.args.ptr()))));
}
// CCCryptorStatus CCCryptorRelease(CCCryptorRef)
B32_THUNK(_CCCryptorRelease) {
    CCCryptorRef ref = cryptor(c);
    if (!ref) {
        c.ret(0);
        return;
    }
    forgetHostHandle(ref);
    c.ret(uint32_t(CCCryptorRelease(ref)));
}

// int CCKeyDerivationPBKDF(CCPBKDFAlgorithm, const char *password, size_t passwordLen,
//     const uint8_t *salt, size_t saltLen, CCPseudoRandomAlgorithm prf, unsigned rounds,
//     uint8_t *derivedKey, size_t derivedKeyLen)
B32_THUNK(_CCKeyDerivationPBKDF) {
    CCPBKDFAlgorithm algorithm = c.args.u32();
    GuestAddr password = c.args.ptr();
    size_t passwordLength = c.args.u32();
    GuestAddr salt = c.args.ptr();
    size_t saltLength = c.args.u32();
    CCPseudoRandomAlgorithm prf = c.args.u32();
    unsigned rounds = c.args.u32();
    GuestAddr key = c.args.ptr();
    size_t keyLength = c.args.u32();
    c.ret(uint32_t(CCKeyDerivationPBKDF(algorithm, static_cast<const char *>(bytesAt(c, password)), passwordLength,
                                        static_cast<const uint8_t *>(bytesAt(c, salt)), saltLength, prf, rounds,
                                        static_cast<uint8_t *>(bytesAt(c, key)), keyLength)));
}

// int SecRandomCopyBytes(SecRandomRef, size_t count, uint8_t *bytes)
B32_THUNK(_SecRandomCopyBytes) {
    c.args.ptr();
    size_t count = c.args.u32();
    arc4random_buf(c.mem.ptr<void>(c.args.ptr()), count);
    c.ret(0);
}
B32_DATA(_kSecRandomDefault, 4) {}  // NULL, as on iOS

// unsigned char *CC_SHA512(const void *data, CC_LONG len, unsigned char *md)
B32_THUNK(_CC_SHA512) {
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr md = c.args.ptr();
    CC_SHA512(c.mem.ptr<void>(data), length, c.mem.ptr<unsigned char>(md));
    c.ret(md);
}

// --- certificates and trust (SSL pinning) ---------------------------------------------------------

namespace {
void *process() { return RTLD_DEFAULT; }
constexpr CFunction kTrust[] = {
    {"SecCertificateCreateWithData", "o:oo"}, {"SecCertificateCopyData", "o:o"},
    {"SecCertificateCopySubjectSummary", "o:o"}, {"SecPolicyCreateSSL", "o:uo"}, {"SecPolicyCreateBasicX509", "o:"},
    {"SecTrustSetAnchorCertificates", "i:oo"}, {"SecTrustSetAnchorCertificatesOnly", "i:ou"},
    {"SecTrustSetPolicies", "i:oo"}, {"SecTrustGetCertificateCount", "z:o"}, {"SecTrustGetCertificateAtIndex", "o:oz"},
    {"SecTrustCopyPublicKey", "o:o"}, {"SecTrustCopyExceptions", "o:o"}, {"SecTrustSetExceptions", "B:oo"},
    // SecTrustResultType is a 32-bit enum in both ABIs.
    {"SecTrustEvaluate", "i:op"},
    {"SecKeyGetBlockSize", "z:o"},
    // OSStatus SecKeyRawVerify(SecKeyRef, SecPadding, const uint8_t *signedData, size_t,
    //                          const uint8_t *sig, size_t)
    {"SecKeyRawVerify", "i:oupzpz"},
    // A Mac App Store receipt read and its Apple signature checked through CMS (The Island: Castaway 2, 10 December
    // 2026). CMSSignerStatus and OSStatus are 32-bit in both ABIs; CMSDecoderGetNumSigners has its own thunk below.
    {"CMSDecoderCreate", "i:O"}, {"CMSDecoderUpdateMessage", "i:opz"}, {"CMSDecoderFinalizeMessage", "i:o"},
    {"CMSDecoderCopyContent", "i:oO"},
    // OSStatus CMSDecoderCopySignerStatus(CMSDecoderRef, size_t signerIndex, CFTypeRef policyOrArray,
    //                                     Boolean evaluateSecTrust, CMSSignerStatus *, SecTrustRef *, OSStatus *)
    {"CMSDecoderCopySignerStatus", "i:ozoBpOp"},
};
}  // namespace

B32_C_FUNCTIONS(kTrust, process);

// OSStatus SecTrustCreateWithCertificates(CFTypeRef certificates, CFTypeRef policies, SecTrustRef *trust)
B32_THUNK(_SecTrustCreateWithCertificates) {
    CFTypeRef certificates = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    CFTypeRef policies = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    SecTrustRef trust = nullptr;
    OSStatus status = SecTrustCreateWithCertificates(certificates, policies, &trust);
    if (out) c.mem.write<uint32_t>(out, trust ? c.rt.bridge().toGuest((id)trust) : 0);
    c.ret(uint32_t(status));
}

// --- keychains and identities (the Mac's older API) ---------------------------------------------
// The guest sees no keychain of its own and no signing identities: a search finds nothing.

// OSStatus SecKeychainOpen(const char *path, SecKeychainRef *out): the host's keychain at that path (seven Mac App
// Store games open one as they start, the system's root certificates for checking a receipt; unanswered, they stopped
// or showed nothing), at +1.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
B32_THUNK(_SecKeychainOpen) {
    GuestAddr path = c.args.ptr(), out = c.args.ptr();
    SecKeychainRef keychain = nullptr;
    OSStatus status = path ? SecKeychainOpen(c.mem.cstr(path), &keychain) : errSecParam;
    if (out) c.mem.write<uint32_t>(out, keychain ? c.rt.bridge().toGuest((id)keychain) : 0);
    c.ret(uint32_t(status));
}
#pragma clang diagnostic pop
// OSStatus SecKeychainCopyDomainDefault(SecPreferencesDomain, SecKeychainRef *): none, so errSecNoDefaultKeychain. Adobe
// AIR's encrypted store calls it when the user has no default keychain.
B32_THUNK(_SecKeychainCopyDomainDefault) {
    c.args.u32();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(errSecNoDefaultKeychain));
}
// OSStatus SecKeychainSearchCreateFromAttributes(CFTypeRef keychains, SecItemClass, const SecKeychainAttributeList *,
// SecKeychainSearchRef *out) and SecKeychainSearchCopyNext(SecKeychainSearchRef, SecKeychainItemRef *): a search for
// certificates goes through this Mac's trusted roots (SecTrustCopyAnchorCertificates, the contents of the system roots
// keychain); any other search finds nothing. Mac App Store programs look up Apple's public root certificate this way to
// verify their receipt. With nothing found, the check failed even for a receipt Apple issued for this Mac.
@interface B32CertificateSearch : NSObject {
@public
    NSArray *certificates;
    NSUInteger next;
}
@end
@implementation B32CertificateSearch
- (void)dealloc {
    [certificates release];
    [super dealloc];
}
@end
namespace {
constexpr uint32_t kCertificateItems = 0x80001000;  // kSecCertificateItemClass (CSSM_DL_DB_RECORD_X509_CERTIFICATE)
constexpr uint32_t kLabelAttribute = 'labl';        // kSecLabelItemAttr, a certificate's common name
constexpr uint32_t kNotFound = uint32_t(int32_t(-25300));  // errSecItemNotFound (SecBase.h)
std::mutex contentLock;
std::unordered_set<GuestAddr> contentGiven;  // the blocks SecKeychainItemCopyContent gave out

NSString *certificateLabel(id certificate) {
    return [(NSString *)SecCertificateCopySubjectSummary((SecCertificateRef)certificate) autorelease] ?: @"";
}
GuestAddr giveContent(Call &c, const void *bytes, uint32_t n) {
    GuestAddr at = c.heap.alloc(std::max<uint32_t>(n, 1));
    c.mem.copyIn(at, bytes, n);
    std::lock_guard guard(contentLock);
    contentGiven.insert(at);
    return at;
}
void freeContent(Call &c, GuestAddr at) {
    if (!at) return;
    {
        std::lock_guard guard(contentLock);
        if (!contentGiven.erase(at)) return;
    }
    c.heap.free(at);
}
}  // namespace
B32_THUNK(_SecKeychainSearchCreateFromAttributes) {
    c.args.ptr();
    uint32_t itemClass = c.args.u32();
    GuestAddr attributes = c.args.ptr(), out = c.args.ptr();
    B32CertificateSearch *search = [[B32CertificateSearch alloc] init];
    if (itemClass == kCertificateItems) {
        CFArrayRef anchors = nullptr;
        SecTrustCopyAnchorCertificates(&anchors);
        NSMutableArray *found = [[NSMutableArray alloc] init];
        // SecKeychainAttributeList { UInt32 count; SecKeychainAttribute *attr }, each { tag, length, data }.
        uint32_t count = attributes ? c.mem.read<uint32_t>(attributes) : 0;
        GuestAddr list = count ? c.mem.read<uint32_t>(attributes + 4) : 0;
        for (id certificate in (NSArray *)anchors) {
            bool matches = true;
            for (uint32_t i = 0; i < count && matches; i++) {
                uint32_t length = c.mem.read<uint32_t>(list + i * 12 + 4);
                NSData *wanted = [NSData dataWithBytes:c.mem.ptr<char>(c.mem.read<uint32_t>(list + i * 12 + 8)) length:length];
                matches = c.mem.read<uint32_t>(list + i * 12) == kLabelAttribute &&
                          [[certificateLabel(certificate) dataUsingEncoding:NSUTF8StringEncoding] isEqualToData:wanted];
            }
            if (matches) [found addObject:certificate];
        }
        if (anchors) CFRelease(anchors);
        search->certificates = found;
    }
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest(search));
    c.ret(0);
}
B32_THUNK(_SecKeychainSearchCopyNext) {
    id search = c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    id found = nil;
    if ([search isKindOfClass:B32CertificateSearch.class]) {
        auto *s = (B32CertificateSearch *)search;
        if (s->next < s->certificates.count) found = s->certificates[s->next++];
    }
    if (out) c.mem.write<uint32_t>(out, found ? c.rt.bridge().toGuest([found retain]) : 0);
    c.ret(found ? 0 : kNotFound);
}

// OSStatus SecKeychainItemCopyContent(SecKeychainItemRef, SecItemClass *, SecKeychainAttributeList *, UInt32 *length,
// void **data): a certificate's label and its DER bytes; an attribute it lacks is empty.
B32_THUNK(_SecKeychainItemCopyContent) {
    id item = c.rt.bridge().toHost(c.args.ptr());
    GuestAddr itemClass = c.args.ptr(), attributes = c.args.ptr(), length = c.args.ptr(), data = c.args.ptr();
    if (length) c.mem.write<uint32_t>(length, 0);
    if (data) c.mem.write<uint32_t>(data, 0);
    if (!item || CFGetTypeID((CFTypeRef)item) != SecCertificateGetTypeID()) return c.ret(kNotFound);
    if (itemClass) c.mem.write<uint32_t>(itemClass, kCertificateItems);
    uint32_t count = attributes ? c.mem.read<uint32_t>(attributes) : 0;
    GuestAddr list = count ? c.mem.read<uint32_t>(attributes + 4) : 0;
    for (uint32_t i = 0; i < count; i++) {
        NSData *value = c.mem.read<uint32_t>(list + i * 12) == kLabelAttribute
                            ? [certificateLabel(item) dataUsingEncoding:NSUTF8StringEncoding] : nil;
        c.mem.write<uint32_t>(list + i * 12 + 4, uint32_t(value.length));
        c.mem.write<uint32_t>(list + i * 12 + 8, value.length ? giveContent(c, value.bytes, uint32_t(value.length)) : 0);
    }
    if (length || data) {
        NSData *der = [(NSData *)SecCertificateCopyData((SecCertificateRef)item) autorelease];
        if (length) c.mem.write<uint32_t>(length, uint32_t(der.length));
        if (data) c.mem.write<uint32_t>(data, giveContent(c, der.bytes, uint32_t(der.length)));
    }
    c.ret(0);
}
// OSStatus SecKeychainItemFreeContent(SecKeychainAttributeList *, void *data): frees what the call above gave out.
B32_THUNK(_SecKeychainItemFreeContent) {
    GuestAddr attributes = c.args.ptr(), data = c.args.ptr();
    uint32_t count = attributes ? c.mem.read<uint32_t>(attributes) : 0;
    GuestAddr list = count ? c.mem.read<uint32_t>(attributes + 4) : 0;
    for (uint32_t i = 0; i < count; i++) freeContent(c, c.mem.read<uint32_t>(list + i * 12 + 8));
    freeContent(c, data);
    c.ret(0);
}
// OSStatus SecCertificateCreateFromData(const CSSM_DATA *data, CSSM_CERT_TYPE, CSSM_CERT_ENCODING, SecCertificateRef *certificate): X.509 in DER, the
// one kind that macOS reads. CSSM_DATA is the length and the address.
B32_THUNK(_SecCertificateCreateFromData) {
    const GuestAddr data = c.args.ptr();
    c.args.u32(), c.args.u32();
    const GuestAddr out = c.args.ptr();
    const uint32_t size = data ? c.mem.read<uint32_t>(data) : 0;
    const GuestAddr bytes = data ? c.mem.read<uint32_t>(data + 4) : 0;
    if (!out || !size || !bytes) return c.ret(uint32_t(errSecParam));
    NSData *der = [NSData dataWithBytes:c.mem.ptr<uint8_t>(bytes) length:size];
    SecCertificateRef certificate = SecCertificateCreateWithData(nullptr, (__bridge CFDataRef)der);
    c.mem.write<uint32_t>(out, certificate ? c.rt.bridge().toGuest((id)certificate) : 0);
    c.ret(certificate ? 0u : uint32_t(errSecUnknownFormat));
}
// OSStatus SecCertificateCopyCommonName(SecCertificateRef, CFStringRef *name)
B32_THUNK(_SecCertificateCopyCommonName) {
    SecCertificateRef certificate = (SecCertificateRef)c.rt.bridge().toHost(c.args.ptr());
    const GuestAddr out = c.args.ptr();
    CFStringRef name = nullptr;
    const OSStatus status = certificate && out ? SecCertificateCopyCommonName(certificate, &name) : errSecParam;
    if (out) c.mem.write<uint32_t>(out, name ? c.rt.bridge().toGuest((id)name) : 0);
    c.ret(uint32_t(status));
}
// OSStatus SecCertificateGetData(SecCertificateRef, CSSM_DATA_PTR): the certificate's DER bytes, copied into the
// guest ({ uint32 Length; uint8 *Data } on i386), from the host's certificate behind the guest's reference.
B32_THUNK(_SecCertificateGetData) {
    id certificate = c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    if (!certificate || !out) return c.ret(uint32_t(int32_t(-50)));
    CFDataRef der = SecCertificateCopyData((SecCertificateRef)certificate);
    if (!der) return c.ret(uint32_t(int32_t(-50)));
    uint32_t n = uint32_t(CFDataGetLength(der));
    GuestAddr bytes = c.heap.alloc(std::max<uint32_t>(n, 1));
    c.mem.copyIn(bytes, CFDataGetBytePtr(der), n);
    CFRelease(der);
    c.mem.write<uint32_t>(out, n);
    c.mem.write<uint32_t>(out + 4, bytes);
    c.ret(0);
}
// OSStatus SecKeychainAddCallback(SecKeychainCallback, SecKeychainEventMask, void *context): no keychain
// events come, so the callback is never called.
// --- code signing ---------------------------------------------------------------------------------
// Answered by the host's Security framework, so a guest checking its own signature (StarCraft 1.18's
// libClientSdk) learns about the process it runs in: the wrapper, ad hoc signed. Code objects go to the guest
// at +1, as Copy and Create results.

// OSStatus SecCodeCopySelf(SecCSFlags flags, SecCodeRef *self)
B32_THUNK(_SecCodeCopySelf) {
    SecCSFlags flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    SecCodeRef code = nullptr;
    OSStatus status = SecCodeCopySelf(flags, &code);
    if (out) c.mem.write<uint32_t>(out, code ? c.rt.bridge().toGuest((id)code) : 0);
    c.ret(uint32_t(status));
}
// OSStatus SecCodeCheckValidity(SecCodeRef code, SecCSFlags flags, SecRequirementRef requirement)
B32_THUNK(_SecCodeCheckValidity) {
    SecCodeRef code = (SecCodeRef)c.rt.bridge().toHost(c.args.ptr());
    SecCSFlags flags = c.args.u32();
    SecRequirementRef requirement = (SecRequirementRef)c.rt.bridge().toHost(c.args.ptr());
    OSStatus status = code ? SecCodeCheckValidity(code, flags, requirement) : errSecCSInvalidObjectRef;
    b32::log("SecCodeCheckValidity = %d", int(status));
    c.ret(uint32_t(status));
}
// The app a wrapper was made from (B32OriginalApp, written by tools/make-app.sh) when a path names the wrapper
// itself: the wrapper is signed ad hoc, the original keeps the signature the app was shipped with. Only while the
// original is still there with the same bundle identifier. A relative path is inside the wrapper (an untouched copy
// of the original, B32_KEEP_ORIGINAL=1 to make-app.sh, for an app that is to run on its own).
static CFURLRef originalForWrapper(CFURLRef url) {
    NSBundle *main = NSBundle.mainBundle;
    NSString *original = [main objectForInfoDictionaryKey:@"B32OriginalApp"];
    if (!url || !original) return nullptr;
    if (!original.absolutePath) original = [main.bundlePath stringByAppendingPathComponent:original];
    NSString *path = [((__bridge NSURL *)url).path stringByStandardizingPath];
    NSString *bundle = [main.bundlePath stringByStandardizingPath];
    // A file inside the wrapper is answered with the same file in the original, where it is there: make-app.sh takes
    // the guest's signatures off the copy, and StarCraft 1.18 checks its libClientSdk.dylib's signature at start.
    NSString *inside = nil;
    if ([path hasPrefix:[bundle stringByAppendingString:@"/"]]) inside = [path substringFromIndex:bundle.length + 1];
    else if (![path isEqualToString:bundle]) return nullptr;
    NSBundle *source = [NSBundle bundleWithPath:original];
    if (!source || ![source.bundleIdentifier isEqualToString:main.bundleIdentifier]) return nullptr;
    if (inside) {
        // Standardizing resolves "MacOS/.." through the wrapper's links, into B32Guest, the guest's Contents.
        if ([inside hasPrefix:@"Contents/B32Guest/"])
            inside = [@"Contents/" stringByAppendingString:[inside substringFromIndex:@"Contents/B32Guest/".length]];
        NSString *file = [original stringByAppendingPathComponent:inside];
        if (![NSFileManager.defaultManager fileExistsAtPath:file]) return nullptr;
        return (__bridge CFURLRef)[NSURL fileURLWithPath:file];
    }
    return (__bridge CFURLRef)[NSURL fileURLWithPath:original];
}
// OSStatus SecStaticCodeCreateWithPath(CFURLRef path, SecCSFlags flags, SecStaticCodeRef *staticCode)
// A Mac App Store app checks its own bundle against "anchor apple generic" before reading its receipt (The Island:
// Castaway 2, 10 December 2026): the wrapper's path is answered with the original app's.
B32_THUNK(_SecStaticCodeCreateWithPath) {
    CFURLRef url = (CFURLRef)c.rt.bridge().toHost(c.args.ptr());
    SecCSFlags flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (CFURLRef original = originalForWrapper(url)) {
        b32::log("SecStaticCodeCreateWithPath: the wrapper answered with the original, %s",
                 [((__bridge NSURL *)original).path UTF8String]);
        url = original;
    }
    SecStaticCodeRef code = nullptr;
    OSStatus status = url ? SecStaticCodeCreateWithPath(url, flags, &code) : errSecCSInvalidObjectRef;
    b32::log("SecStaticCodeCreateWithPath(%s) = %d", url ? [((__bridge NSURL *)url).path UTF8String] : "null", int(status));
    if (out) c.mem.write<uint32_t>(out, code ? c.rt.bridge().toGuest((id)code) : 0);
    c.ret(uint32_t(status));
}
// OSStatus SecStaticCodeCheckValidity(SecStaticCodeRef code, SecCSFlags flags, SecRequirementRef requirement)
B32_THUNK(_SecStaticCodeCheckValidity) {
    SecStaticCodeRef code = (SecStaticCodeRef)c.rt.bridge().toHost(c.args.ptr());
    SecCSFlags flags = c.args.u32();
    SecRequirementRef requirement = (SecRequirementRef)c.rt.bridge().toHost(c.args.ptr());
    OSStatus status = code ? SecStaticCodeCheckValidity(code, flags, requirement) : errSecCSInvalidObjectRef;
    b32::log("SecStaticCodeCheckValidity = %d", int(status));
    c.ret(uint32_t(status));
}
// OSStatus SecCodeCopySigningInformation(SecStaticCodeRef code, SecCSFlags flags, CFDictionaryRef *information)
B32_THUNK(_SecCodeCopySigningInformation) {
    SecStaticCodeRef code = (SecStaticCodeRef)c.rt.bridge().toHost(c.args.ptr());
    const SecCSFlags flags = c.args.u32();
    const GuestAddr out = c.args.ptr();
    CFDictionaryRef information = nullptr;
    const OSStatus status = code ? SecCodeCopySigningInformation(code, flags, &information) : errSecCSInvalidObjectRef;
    b32::log("SecCodeCopySigningInformation = %d", int(status));
    if (out) c.mem.write<uint32_t>(out, information ? c.rt.bridge().toGuest((id)information) : 0);
    else if (information) CFRelease(information);
    c.ret(uint32_t(status));
}
// OSStatus SecStaticCodeCheckValidityWithErrors(SecStaticCodeRef, SecCSFlags, SecRequirementRef, CFErrorRef *), and
// SecCodeCheckValidityWithErrors
namespace {
template <typename Code, typename Check> void checkWithErrors(Call &c, const char *name, Check check) {
    Code code = (Code)c.rt.bridge().toHost(c.args.ptr());
    SecCSFlags flags = c.args.u32();
    SecRequirementRef requirement = (SecRequirementRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    CFErrorRef error = nullptr;
    OSStatus status = code ? check(code, flags, requirement, &error) : errSecCSInvalidObjectRef;
    b32::log("%s = %d", name, int(status));
    if (out) c.mem.write<uint32_t>(out, error ? c.rt.bridge().toGuest((id)error) : 0);
    else if (error) CFRelease(error);
    c.ret(uint32_t(status));
}
}  // namespace
B32_THUNK(_SecStaticCodeCheckValidityWithErrors) {
    checkWithErrors<SecStaticCodeRef>(c, "SecStaticCodeCheckValidityWithErrors", SecStaticCodeCheckValidityWithErrors);
}
B32_THUNK(_SecCodeCheckValidityWithErrors) {
    checkWithErrors<SecCodeRef>(c, "SecCodeCheckValidityWithErrors", SecCodeCheckValidityWithErrors);
}
// OSStatus SecRequirementCreateWithString(CFStringRef text, SecCSFlags flags, SecRequirementRef *requirement)
// (10.6): the host compiles the requirement; Adobe AIR 3.5 checks its own process against one at start-up.
B32_THUNK(_SecRequirementCreateWithString) {
    CFStringRef text = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    SecCSFlags flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    SecRequirementRef requirement = nullptr;
    OSStatus status = text ? SecRequirementCreateWithString(text, flags, &requirement) : errSecCSInvalidObjectRef;
    b32::log("SecRequirementCreateWithString(%s) = %d", text ? [(__bridge NSString *)text UTF8String] : "(null)",
             int(status));
    if (out) c.mem.write<uint32_t>(out, requirement ? c.rt.bridge().toGuest((id)requirement) : 0);
    c.ret(uint32_t(status));
}

// OSStatus SecRequirementCreateWithStringAndErrors(CFStringRef text, SecCSFlags, CFErrorRef *errors, SecRequirementRef *)
// (Soundboard)
B32_THUNK(_SecRequirementCreateWithStringAndErrors) {
    CFStringRef text = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    SecCSFlags flags = c.args.u32();
    GuestAddr errors = c.args.ptr(), out = c.args.ptr();
    SecRequirementRef requirement = nullptr;
    CFErrorRef error = nullptr;
    OSStatus status = text ? SecRequirementCreateWithStringAndErrors(text, flags, &error, &requirement) : errSecCSInvalidObjectRef;
    if (errors) c.mem.write<uint32_t>(errors, error ? c.rt.bridge().toGuest((id)error) : 0);
    if (out) c.mem.write<uint32_t>(out, requirement ? c.rt.bridge().toGuest((id)requirement) : 0);
    c.ret(uint32_t(status));
}

B32_THUNK(_SecKeychainAddCallback) { c.ret(errSecSuccess); }
B32_THUNK(_SecKeychainRemoveCallback) { c.ret(errSecSuccess); }

// OSStatus SecKeychainCopyDefault(SecKeychainRef *keychain)
B32_THUNK(_SecKeychainCopyDefault) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(errSecNoDefaultKeychain));
}
// Passwords in a keychain. The program has none here, as SecKeychainCopyDefault answers, and yours is left alone. A search
// finds nothing and a password cannot be added (Found).
// OSStatus SecKeychainFindGenericPassword(CFTypeRef, UInt32, const char *service, UInt32, const char *account,
// UInt32 *length, void **data, SecKeychainItemRef *) and SecKeychainFindInternetPassword(CFTypeRef, UInt32, const char
// *server, UInt32, const char *domain, UInt32, const char *account, UInt32, const char *path, UInt16 port,
// SecProtocolType, SecAuthenticationType, UInt32 *length, void **data, SecKeychainItemRef *)
namespace {
void noPassword(Call &c, int before) {
    while (before--) c.args.u32();
    for (int i = 0; i < 3; i++)
        if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(errSecItemNotFound));
}
}  // namespace
B32_THUNK(_SecKeychainFindGenericPassword) { noPassword(c, 5); }
B32_THUNK(_SecKeychainFindInternetPassword) { noPassword(c, 12); }
B32_THUNK(_SecKeychainAddGenericPassword) { c.ret(uint32_t(errSecNoDefaultKeychain)); }
B32_THUNK(_SecKeychainAddInternetPassword) { c.ret(uint32_t(errSecNoDefaultKeychain)); }
B32_THUNK(_SecKeychainItemCreateFromContent) { c.ret(uint32_t(errSecNoDefaultKeychain)); }
B32_THUNK(_SecKeychainItemDelete) { c.ret(uint32_t(errSecInvalidItemRef)); }
B32_THUNK(_SecKeychainItemModifyAttributesAndData) { c.ret(uint32_t(errSecInvalidItemRef)); }
B32_THUNK(_SecKeychainItemModifyContent) { c.ret(uint32_t(errSecInvalidItemRef)); }
B32_THUNK(_SecKeychainItemCopyAttributesAndData) { c.ret(uint32_t(errSecInvalidItemRef)); }
B32_THUNK(_SecKeychainItemFreeAttributesAndData) { c.ret(errSecSuccess); }
B32_THUNK(_SecKeychainUnlock) { c.ret(uint32_t(errSecNoSuchKeychain)); }
B32_THUNK(_SecKeychainLock) { c.ret(uint32_t(errSecNoSuchKeychain)); }
B32_THUNK(_SecKeychainLockAll) { c.ret(errSecSuccess); }
// OSStatus SecKeychainCopySearchList(CFArrayRef *): an empty list
B32_THUNK(_SecKeychainCopySearchList) {
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([[NSArray alloc] init]));
    c.ret(errSecSuccess);
}
// OSStatus SecIdentitySearchCreate(CFTypeRef keychainOrArray, CSSM_KEYUSE keyUsage, SecIdentitySearchRef *search):
// an empty search, an object the guest releases when it's done.
B32_THUNK(_SecIdentitySearchCreate) {
    c.args.ptr();
    c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, c.rt.bridge().toGuest([[NSObject alloc] init]));
    c.ret(errSecSuccess);
}
// OSStatus SecIdentitySearchCopyNext(SecIdentitySearchRef search, SecIdentityRef *identity)
B32_THUNK(_SecIdentitySearchCopyNext) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(errSecItemNotFound));
}
// OSStatus SecIdentityCopyCertificate(SecIdentityRef identity, SecCertificateRef *certificate)
B32_THUNK(_SecIdentityCopyCertificate) {
    c.args.ptr();
    if (GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(errSecItemNotFound));
}

// --- keys ---------------------------------------------------------------------------------------
// Keys are generated in memory; with no keychain behind this app, permanent
// ones aren't kept.

// OSStatus SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey)
B32_THUNK(_SecKeyGeneratePair) {
    CFDictionaryRef parameters = (CFDictionaryRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr publicOut = c.args.ptr(), privateOut = c.args.ptr();
    // Asking for permanent keys would go to the keychain, which refuses this app.
    NSMutableDictionary *params = [[(__bridge NSDictionary *)parameters mutableCopy] autorelease];
    [params removeObjectForKey:(id)kSecAttrIsPermanent];
    for (id key in @[ (id)kSecPublicKeyAttrs, (id)kSecPrivateKeyAttrs ]) {
        NSMutableDictionary *attrs = [[params[key] mutableCopy] autorelease];
        if (!attrs) continue;
        [attrs removeObjectForKey:(id)kSecAttrIsPermanent];
        params[key] = attrs;
    }
    SecKeyRef publicKey = nullptr, privateKey = nullptr;
    OSStatus status = SecKeyGeneratePair((CFDictionaryRef)params, &publicKey, &privateKey);
    if (publicOut) c.mem.write<uint32_t>(publicOut, publicKey ? c.rt.bridge().toGuest((id)publicKey) : 0);
    if (privateOut) c.mem.write<uint32_t>(privateOut, privateKey ? c.rt.bridge().toGuest((id)privateKey) : 0);
    c.ret(uint32_t(status));
}

// OSStatus SecKeyRawSign(SecKeyRef, SecPadding, const uint8_t *dataToSign, size_t,
//                        uint8_t *sig, size_t *sigLen): sigLen is a 32-bit size_t in the guest.
B32_THUNK(_SecKeyRawSign) {
    SecKeyRef key = (SecKeyRef)c.rt.bridge().toHost(c.args.ptr());
    SecPadding padding = c.args.u32();
    GuestAddr data = c.args.ptr();
    size_t length = c.args.u32();
    GuestAddr sig = c.args.ptr(), sigLen = c.args.ptr();
    size_t outLength = sigLen ? c.mem.read<uint32_t>(sigLen) : 0;
#if TARGET_OS_MACCATALYST
    OSStatus status = SecKeyRawSign(key, padding, c.mem.ptr<uint8_t>(data), length, c.mem.ptr<uint8_t>(sig), &outLength);
#else
    // The macOS SDK doesn't declare SecKeyRawSign; SecKeyCreateSignature with
    // the algorithm the padding names does the same for RSA keys.
    SecKeyAlgorithm algorithm;
    switch (padding) {
    case kSecPaddingNone: algorithm = kSecKeyAlgorithmRSASignatureRaw; break;
    case kSecPaddingPKCS1: algorithm = kSecKeyAlgorithmRSASignatureDigestPKCS1v15Raw; break;
    case kSecPaddingPKCS1SHA1: algorithm = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA1; break;
    case kSecPaddingPKCS1SHA224: algorithm = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA224; break;
    case kSecPaddingPKCS1SHA256: algorithm = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256; break;
    case kSecPaddingPKCS1SHA384: algorithm = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA384; break;
    case kSecPaddingPKCS1SHA512: algorithm = kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA512; break;
    default: c.ret(uint32_t(errSecParam)); return;
    }
    OSStatus status = errSecSuccess;
    CFDataRef input = CFDataCreate(nullptr, c.mem.ptr<uint8_t>(data), CFIndex(length));
    CFErrorRef error = nullptr;
    CFDataRef signature = SecKeyCreateSignature(key, algorithm, input, &error);
    CFRelease(input);
    if (!signature) {
        status = error ? OSStatus(CFErrorGetCode(error)) : errSecParam;
        if (error) CFRelease(error);
    } else if (size_t(CFDataGetLength(signature)) > outLength) {
        status = errSecBufferTooSmall;
        CFRelease(signature);
    } else {
        outLength = size_t(CFDataGetLength(signature));
        std::memcpy(c.mem.ptr<uint8_t>(sig), CFDataGetBytePtr(signature), outLength);
        CFRelease(signature);
    }
#endif
    if (sigLen) c.mem.write<uint32_t>(sigLen, uint32_t(outLength));
    c.ret(uint32_t(status));
}

// --- incremental digests and HMAC: the contexts are opaque to the guest, only these thunks touch
// them, and they are the same size in both ABIs, so the host works on them in place whatever the
// guest's byte order ---------

namespace {
template <typename T> T *opaque(Call &c, GuestAddr p) { return static_cast<T *>(c.mem.ptr<void>(p)); }
}  // namespace

// OpenSSL's SHA-1, by CommonCrypto's, whose context has the same 96 bytes. SHA1 with no place for the digest uses one of its own.
B32_THUNK(_SHA1_Init) { c.ret(uint32_t(CC_SHA1_Init(opaque<CC_SHA1_CTX>(c, c.args.ptr())))); }
B32_THUNK(_SHA1_Update) {
    auto *context = opaque<CC_SHA1_CTX>(c, c.args.ptr());
    const GuestAddr data = c.args.ptr();
    const uint32_t size = c.args.u32();
    c.ret(uint32_t(CC_SHA1_Update(context, data ? c.mem.ptr<void>(data) : nullptr, size)));
}
B32_THUNK(_SHA1_Final) {
    auto *digest = c.mem.ptr<uint8_t>(c.args.ptr());
    c.ret(uint32_t(CC_SHA1_Final(digest, opaque<CC_SHA1_CTX>(c, c.args.ptr()))));
}
B32_THUNK(_SHA1) {
    const GuestAddr data = c.args.ptr();
    const uint32_t size = c.args.u32();
    GuestAddr digest = c.args.ptr();
    static const GuestAddr own = c.heap.calloc(1, CC_SHA1_DIGEST_LENGTH);
    if (!digest) digest = own;
    CC_SHA1(data ? c.mem.ptr<void>(data) : nullptr, size, c.mem.ptr<uint8_t>(digest));
    c.ret(digest);
}
B32_THUNK(_CC_SHA1_Init) { c.ret(uint32_t(CC_SHA1_Init(opaque<CC_SHA1_CTX>(c, c.args.ptr())))); }
B32_THUNK(_CC_SHA1_Update) {
    auto *ctx = opaque<CC_SHA1_CTX>(c, c.args.ptr());
    GuestAddr data = c.args.ptr();
    c.ret(uint32_t(CC_SHA1_Update(ctx, c.mem.ptr<void>(data), c.args.u32())));
}
B32_THUNK(_CC_SHA1_Final) {
    GuestAddr md = c.args.ptr();
    c.ret(uint32_t(CC_SHA1_Final(c.mem.ptr<unsigned char>(md), opaque<CC_SHA1_CTX>(c, c.args.ptr()))));
}
B32_THUNK(_CC_SHA384) {
    GuestAddr data = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr md = c.args.ptr();
    CC_SHA384(c.mem.ptr<void>(data), length, c.mem.ptr<unsigned char>(md));
    c.ret(md);
}
B32_THUNK(_CCHmacInit) {
    auto *ctx = opaque<CCHmacContext>(c, c.args.ptr());
    CCHmacAlgorithm algorithm = c.args.u32();
    GuestAddr key = c.args.ptr();
    CCHmacInit(ctx, algorithm, key ? c.mem.ptr<void>(key) : nullptr, c.args.u32());
}
B32_THUNK(_CCHmacUpdate) {
    auto *ctx = opaque<CCHmacContext>(c, c.args.ptr());
    GuestAddr data = c.args.ptr();
    CCHmacUpdate(ctx, c.mem.ptr<void>(data), c.args.u32());
}
B32_THUNK(_CCHmacFinal) {
    auto *ctx = opaque<CCHmacContext>(c, c.args.ptr());
    CCHmacFinal(ctx, c.mem.ptr<void>(c.args.ptr()));
}

// OSStatus CMSDecoderGetNumSigners(CMSDecoderRef, size_t *numSignersOut): the count is a 32-bit size_t in the guest.
B32_THUNK(_CMSDecoderGetNumSigners) {
    CMSDecoderRef decoder = (CMSDecoderRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr out = c.args.ptr();
    size_t count = 0;
    OSStatus status = decoder ? CMSDecoderGetNumSigners(decoder, &count) : errSecParam;
    if (out) c.mem.write<uint32_t>(out, uint32_t(count));
    c.ret(uint32_t(status));
}

// --- SecAsn1 (10.7): DER decoding driven by the guest's own templates -------------------------------------------
//
// A Mac App Store receipt check decodes the receipt's attributes with SecAsn1Decode and templates of its own (The
// Island: Castaway 2, 10 December 2026: a SET OF SEQUENCE { INTEGER, INTEGER, OCTET STRING }, then the values with
// kSecAsn1IntegerTemplate, kSecAsn1UTF8StringTemplate and kSecAsn1IA5StringTemplate). The templates and the structures
// they fill are in the guest's 32-bit layout (SecAsn1Template: kind, offset, sub, size; SecAsn1Item: length, data), so
// they are read here in guest memory rather than handed to the host's decoder. What it knows: a SEQUENCE template
// with its fields, SET OF and SEQUENCE OF, and primitive items; any other kind fails the decode with a log line.
// Decoded bytes and arrays are guest allocations freed with the coder.
namespace {
constexpr uint32_t kAsn1TagMask = 0xff, kAsn1Optional = 0x100, kAsn1Group = 0x2000, kAsn1Sequence = 0x10,
                   kAsn1Set = 0x11, kAsn1Constructed = 0x20;
constexpr OSStatus kAsn1DecodeError = -26275;  // errSecDecode

struct Asn1Coder {
    std::vector<GuestAddr> blocks;
};
std::mutex gAsn1Lock;
std::unordered_map<uint32_t, Asn1Coder> gAsn1Coders;
uint32_t gAsn1NextCoder = 0x5ec0a000;

struct Asn1Template {
    uint32_t kind, offset;
    GuestAddr sub;
    uint32_t size;
};

struct Asn1Decoder {
    Call &c;
    Asn1Coder &coder;

    Asn1Template entry(GuestAddr at) {
        return {c.mem.read<uint32_t>(at), c.mem.read<uint32_t>(at + 4), c.mem.read<uint32_t>(at + 8),
                c.mem.read<uint32_t>(at + 12)};
    }
    GuestAddr alloc(uint32_t size) {
        GuestAddr block = c.rt.heap().alloc(size ? size : 1);
        std::memset(c.mem.ptr<uint8_t>(block), 0, size ? size : 1);
        coder.blocks.push_back(block);
        return block;
    }
    // One TLV at [pos, end): its tag byte and content range. False if it does not fit.
    bool element(const uint8_t *der, size_t &pos, size_t end, uint8_t &tag, size_t &start, size_t &length) {
        if (pos + 2 > end) return false;
        tag = der[pos++];
        size_t n = der[pos++];
        if (n & 0x80) {
            size_t bytes = n & 0x7f;
            if (bytes == 0 || bytes > 4 || pos + bytes > end) return false;
            n = 0;
            while (bytes--) n = (n << 8) | der[pos++];
        }
        if (n > end - pos) return false;
        start = pos;
        length = n;
        pos += n;
        return true;
    }
    static uint8_t expectedTag(uint32_t kind) {
        uint8_t tag = uint8_t(kind & kAsn1TagMask);
        uint8_t number = tag & 0x1f;
        if (number == kAsn1Sequence || number == kAsn1Set) tag |= kAsn1Constructed;
        return tag;
    }
    // A template's first entry describing what goes at dest.
    bool decodeTop(GuestAddr templates, const uint8_t *der, size_t &pos, size_t end, GuestAddr dest) {
        Asn1Template top = entry(templates);
        if (!(top.kind & kAsn1Group) && (top.kind & 0x1f) == kAsn1Sequence) {
            uint8_t tag;
            size_t start, length;
            if (!element(der, pos, end, tag, start, length) || tag != expectedTag(top.kind)) return false;
            size_t inner = start, innerEnd = start + length;
            for (GuestAddr at = templates + 16;; at += 16) {
                Asn1Template field = entry(at);
                if (field.kind == 0) break;
                if (!decodeOne(field, der, inner, innerEnd, dest + top.offset)) return false;
            }
            return true;
        }
        return decodeOne(top, der, pos, end, dest);
    }
    bool decodeOne(const Asn1Template &t, const uint8_t *der, size_t &pos, size_t end, GuestAddr base) {
        uint32_t flags = t.kind & ~kAsn1TagMask;
        if (flags & ~(kAsn1Optional | kAsn1Group)) {
            log("SecAsn1Decode: template kind 0x%x is not handled", t.kind);
            return false;
        }
        size_t save = pos;
        uint8_t tag;
        size_t start, length;
        if (!element(der, pos, end, tag, start, length) || tag != expectedTag(t.kind)) {
            pos = save;
            return (t.kind & kAsn1Optional) != 0;
        }
        if (t.kind & kAsn1Group) {
            if (!t.sub) return false;
            uint32_t size = entry(t.sub).size;
            std::vector<GuestAddr> items;
            size_t inner = start, innerEnd = start + length;
            while (inner < innerEnd) {
                GuestAddr item = alloc(size);
                if (!decodeTop(t.sub, der, inner, innerEnd, item)) return false;
                items.push_back(item);
            }
            GuestAddr array = alloc(uint32_t(items.size() + 1) * 4);
            for (size_t k = 0; k < items.size(); k++) c.mem.write<uint32_t>(array + uint32_t(k) * 4, items[k]);
            c.mem.write<uint32_t>(base + t.offset, array);
            return true;
        }
        GuestAddr data = alloc(uint32_t(length));
        std::memcpy(c.mem.ptr<uint8_t>(data), der + start, length);
        c.mem.write<uint32_t>(base + t.offset, uint32_t(length));
        c.mem.write<uint32_t>(base + t.offset + 4, data);
        return true;
    }
};

// Security's one-item templates, in the guest's layout: the item's tag, then a terminating entry.
void writeItemTemplate(Runtime &rt, GuestAddr addr, uint32_t tag) {
    rt.mem().write<uint32_t>(addr, tag);
    rt.mem().write<uint32_t>(addr + 4, 0);
    rt.mem().write<uint32_t>(addr + 8, 0);
    rt.mem().write<uint32_t>(addr + 12, 8);  // sizeof(SecAsn1Item)
    for (uint32_t k = 16; k < 32; k += 4) rt.mem().write<uint32_t>(addr + k, 0);
}
}  // namespace

B32_DATA(_kSecAsn1IntegerTemplate, 32) { writeItemTemplate(rt, addr, 0x02); }
B32_DATA(_kSecAsn1OctetStringTemplate, 32) { writeItemTemplate(rt, addr, 0x04); }
B32_DATA(_kSecAsn1UTF8StringTemplate, 32) { writeItemTemplate(rt, addr, 0x0c); }
B32_DATA(_kSecAsn1IA5StringTemplate, 32) { writeItemTemplate(rt, addr, 0x16); }

// OSStatus SecAsn1CoderCreate(SecAsn1CoderRef *coder)
B32_THUNK(_SecAsn1CoderCreate) {
    GuestAddr out = c.args.ptr();
    std::lock_guard<std::mutex> lock(gAsn1Lock);
    uint32_t coder = gAsn1NextCoder++;
    gAsn1Coders[coder];
    if (out) c.mem.write<uint32_t>(out, coder);
    c.ret(0);
}
// OSStatus SecAsn1CoderRelease(SecAsn1CoderRef coder)
B32_THUNK(_SecAsn1CoderRelease) {
    uint32_t coder = c.args.u32();
    std::lock_guard<std::mutex> lock(gAsn1Lock);
    auto found = gAsn1Coders.find(coder);
    if (found == gAsn1Coders.end()) return c.ret(uint32_t(errSecParam));
    for (GuestAddr block : found->second.blocks) c.rt.heap().free(block);
    gAsn1Coders.erase(found);
    c.ret(0);
}
// OSStatus SecAsn1Decode(SecAsn1CoderRef coder, const void *src, size_t len, const SecAsn1Template *templates,
//                        void *dest)
B32_THUNK(_SecAsn1Decode) {
    uint32_t coder = c.args.u32();
    GuestAddr src = c.args.ptr();
    uint32_t length = c.args.u32();
    GuestAddr templates = c.args.ptr();
    GuestAddr dest = c.args.ptr();
    std::lock_guard<std::mutex> lock(gAsn1Lock);
    auto found = gAsn1Coders.find(coder);
    if (found == gAsn1Coders.end() || !src || !templates || !dest) return c.ret(uint32_t(errSecParam));
    std::vector<uint8_t> der(length);
    std::memcpy(der.data(), c.mem.ptr<uint8_t>(src), length);
    Asn1Decoder decoder{c, found->second};
    size_t pos = 0;
    bool ok = decoder.decodeTop(templates, der.data(), pos, der.size(), dest);
    if (!ok) log("SecAsn1Decode: %u bytes did not match the template at 0x%08x", length, templates);
    c.ret(uint32_t(ok ? 0 : kAsn1DecodeError));
}

// The Security transforms of 10.7 (SecTransform.h, SecEncodeTransform.h, SecDecodeTransform.h,
// SecDigestTransform.h), the host's: Bass Cat, Treble Cat and My Donut Days decode base64 and take SHA-1 digests
// with them. Transforms, values and results are CF objects, passed through the bridge; a created or executed result
// belongs to the guest (+1), as the headers say. An error goes back the same way.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
namespace {
void writeTransformError(Call &c, GuestAddr out, CFErrorRef error) {
    if (out) c.mem.write<uint32_t>(out, error ? c.rt.bridge().toGuest((id)error) : 0);
    else if (error) CFRelease(error);
}
}  // namespace
// SecTransformRef SecDecodeTransformCreate(CFTypeRef type, CFErrorRef *), SecEncodeTransformCreate (the same)
B32_THUNK(_SecDecodeTransformCreate) {
    CFTypeRef type = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr errorOut = c.args.ptr();
    CFErrorRef error = nullptr;
    SecTransformRef t = SecDecodeTransformCreate(type, &error);
    writeTransformError(c, errorOut, error);
    c.ret(t ? c.rt.bridge().toGuest((id)t) : 0);
}
B32_THUNK(_SecEncodeTransformCreate) {
    CFTypeRef type = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr errorOut = c.args.ptr();
    CFErrorRef error = nullptr;
    SecTransformRef t = SecEncodeTransformCreate(type, &error);
    writeTransformError(c, errorOut, error);
    c.ret(t ? c.rt.bridge().toGuest((id)t) : 0);
}
// SecTransformRef SecDigestTransformCreate(CFTypeRef type, CFIndex length, CFErrorRef *)
B32_THUNK(_SecDigestTransformCreate) {
    CFTypeRef type = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    CFIndex length = c.args.i32();
    GuestAddr errorOut = c.args.ptr();
    CFErrorRef error = nullptr;
    SecTransformRef t = SecDigestTransformCreate(type, length, &error);
    writeTransformError(c, errorOut, error);
    c.ret(t ? c.rt.bridge().toGuest((id)t) : 0);
}
// Boolean SecTransformSetAttribute(SecTransformRef, CFStringRef key, CFTypeRef value, CFErrorRef *)
B32_THUNK(_SecTransformSetAttribute) {
    SecTransformRef t = (SecTransformRef)c.rt.bridge().toHost(c.args.ptr());
    CFStringRef key = (CFStringRef)c.rt.bridge().toHost(c.args.ptr());
    CFTypeRef value = (CFTypeRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr errorOut = c.args.ptr();
    CFErrorRef error = nullptr;
    Boolean ok = t && key ? SecTransformSetAttribute(t, key, value, &error) : false;
    writeTransformError(c, errorOut, error);
    c.ret(ok ? 1u : 0u);
}
// CFTypeRef SecTransformExecute(SecTransformRef, CFErrorRef *)
B32_THUNK(_SecTransformExecute) {
    SecTransformRef t = (SecTransformRef)c.rt.bridge().toHost(c.args.ptr());
    GuestAddr errorOut = c.args.ptr();
    CFErrorRef error = nullptr;
    CFTypeRef result = t ? SecTransformExecute(t, &error) : nullptr;
    writeTransformError(c, errorOut, error);
    c.ret(result ? c.rt.bridge().toGuest((id)result) : 0);
}
#pragma clang diagnostic pop

// --- Authorization Services: no privileges -------------------------------------------------------------------------
// A guest program is never given administrator rights. AuthorizationCreate gives a reference that holds nothing;
// AuthorizationCopyRights fails, with errAuthorizationInteractionNotAllowed (-60007) when the program allowed no
// interaction (a check whether rights are already held) and errAuthorizationDenied (-60005) when it did;
// AuthorizationExecuteWithPrivileges is denied. AuthorizationFree lets the reference go. StarCraft Launcher checks
// for system.privilege.admin without interaction at startup.
namespace {
std::mutex authorizationsLock;
std::unordered_set<GuestAddr> authorizations;
}  // namespace
// OSStatus AuthorizationCreate(const AuthorizationRights *, const AuthorizationEnvironment *, AuthorizationFlags,
// AuthorizationRef *): rights asked for here are not given (errAuthorizationDenied), and no reference is made then.
B32_THUNK(_AuthorizationCreate) {
    GuestAddr rights = c.args.ptr();
    c.args.ptr();
    uint32_t flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    if (rights && c.mem.read<uint32_t>(rights) > 0) {
        log("AuthorizationCreate: rights requested, denied");
        return c.ret(uint32_t(int32_t(flags & 1 ? -60005 : -60007)));
    }
    GuestAddr ref = c.heap.calloc(1, 16);
    {
        std::lock_guard guard(authorizationsLock);
        authorizations.insert(ref);
    }
    if (out) c.mem.write<uint32_t>(out, ref);
    c.ret(0);
}
// OSStatus AuthorizationCopyRights(AuthorizationRef, const AuthorizationRights *, const AuthorizationEnvironment *,
// AuthorizationFlags, AuthorizationRights **)
B32_THUNK(_AuthorizationCopyRights) {
    GuestAddr ref = c.args.ptr();
    c.args.ptr(), c.args.ptr();
    uint32_t flags = c.args.u32();
    GuestAddr out = c.args.ptr();
    if (out) c.mem.write<uint32_t>(out, 0);
    {
        std::lock_guard guard(authorizationsLock);
        if (!authorizations.count(ref)) return c.ret(uint32_t(int32_t(-60002)));  // errAuthorizationInvalidRef
    }
    log("AuthorizationCopyRights: denied");
    c.ret(uint32_t(int32_t(flags & 1 ? -60005 : -60007)));
}
// OSStatus AuthorizationExecuteWithPrivileges(AuthorizationRef, const char *tool, AuthorizationFlags, char *const *,
// FILE **)
B32_THUNK(_AuthorizationExecuteWithPrivileges) {
    c.args.ptr();
    const char *tool = c.mem.cstr(c.args.ptr());
    log("AuthorizationExecuteWithPrivileges(%s): denied", tool ? tool : "");
    c.ret(uint32_t(int32_t(-60005)));
}
// OSStatus AuthorizationMakeExternalForm(AuthorizationRef, AuthorizationExternalForm *) and AuthorizationCreateFromExternalForm(const AuthorizationExternalForm *,
// AuthorizationRef *): a reference passed to a helper tool with administrator rights. None is passed on (errAuthorizationExternalizeNotAllowed, -60009, and
// errAuthorizationInternalizeNotAllowed, -60010). Lingon does this as its system tabs open.
B32_THUNK(_AuthorizationMakeExternalForm) {
    log("AuthorizationMakeExternalForm: denied");
    c.ret(uint32_t(-60009));
}
B32_THUNK(_AuthorizationCreateFromExternalForm) {
    c.args.ptr();
    if (const GuestAddr out = c.args.ptr()) c.mem.write<uint32_t>(out, 0);
    c.ret(uint32_t(-60010));
}
// OSStatus AuthorizationFree(AuthorizationRef, AuthorizationFlags)
B32_THUNK(_AuthorizationFree) {
    GuestAddr ref = c.args.ptr();
    {
        std::lock_guard guard(authorizationsLock);
        if (!authorizations.erase(ref)) return c.ret(uint32_t(int32_t(-60002)));
    }
    c.heap.free(ref);
    c.ret(0);
}
