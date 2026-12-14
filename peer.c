#include "peer.h"
#include <Security/Security.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <mach/message.h>

static CFDictionaryRef signingInfo(SecCodeRef code) {
    SecStaticCodeRef disk=NULL;
    CFDictionaryRef info=NULL;
    if (SecCodeCopyStaticCode(code,kSecCSDefaultFlags,&disk)) return NULL;
    OSStatus status=SecCodeCopySigningInformation(disk,kSecCSSigningInformation,&info);
    CFRelease(disk);
    return status==errSecSuccess ? info : NULL;
}

int trustedPeer(int fd,const char *expectedID) {
    // Resolve the connected process directly; never trust a PID from a message.
    audit_token_t token;
    socklen_t size=sizeof token;
    if (getsockopt(fd,SOL_LOCAL,LOCAL_PEERTOKEN,&token,&size) || size!=sizeof token) return 0;
    int valid=0, flags=0;
    SecCodeRef own=NULL, peer=NULL;
    SecRequirementRef requirement=NULL;
    CFDictionaryRef local=NULL, remote=NULL, attributes=NULL;
    CFStringRef expected=CFStringCreateWithCString(NULL,expectedID,kCFStringEncodingUTF8);
    CFDataRef data=CFDataCreate(NULL,(const UInt8 *)&token,sizeof token);
    if (!expected || !data) goto done;
    const void *keys[]={kSecGuestAttributeAudit}, *values[]={data};
    attributes=CFDictionaryCreate(NULL,keys,values,1,&kCFTypeDictionaryKeyCallBacks,&kCFTypeDictionaryValueCallBacks);
    if (!attributes || SecCodeCopySelf(0,&own) || SecCodeCopyGuestWithAttributes(NULL,attributes,0,&peer) ||
        SecRequirementCreateWithString(CFSTR("anchor apple generic"),0,&requirement) ||
        SecCodeCheckValidity(peer,0,requirement)) goto done;
    local=signingInfo(own); remote=signingInfo(peer);
    if (!local || !remote) goto done;
    CFStringRef team=CFDictionaryGetValue(local,kSecCodeInfoTeamIdentifier);
    CFStringRef peerTeam=CFDictionaryGetValue(remote,kSecCodeInfoTeamIdentifier);
    CFStringRef identifier=CFDictionaryGetValue(remote,kSecCodeInfoIdentifier);
    CFNumberRef bits=CFDictionaryGetValue(remote,kSecCodeInfoFlags);
    valid=team && peerTeam && identifier && bits && CFStringGetLength(team)>0 &&
          CFEqual(team,peerTeam) && CFEqual(identifier,expected) &&
          CFNumberGetValue(bits,kCFNumberIntType,&flags) && (flags & kSecCodeSignatureRuntime);
done:
    if (remote) CFRelease(remote);
    if (local) CFRelease(local);
    if (requirement) CFRelease(requirement);
    if (peer) CFRelease(peer);
    if (own) CFRelease(own);
    if (attributes) CFRelease(attributes);
    if (data) CFRelease(data);
    if (expected) CFRelease(expected);
    return valid;
}
