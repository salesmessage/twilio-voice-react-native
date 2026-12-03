//
//  TwilioVoiceReactNative+CallInvite.m
//  TwilioVoiceReactNative
//
//  Copyright © 2023 Twilio, Inc. All rights reserved.
//

@import TwilioVoice;
@import CallKit;

#import "TwilioVoiceReactNative.h"
#import "TwilioVoiceReactNativeConstants.h"

@interface TwilioVoiceReactNative (CallInvite) <TVONotificationDelegate>

@end

@implementation TwilioVoiceReactNative (CallInvite)

- (void)callInviteReceived:(TVOCallInvite *)callInvite {
    self.callInviteMap[callInvite.uuid.UUIDString] = callInvite;
    
    [self reportNewIncomingCall:callInvite];

    [self sendEventWithName:kTwilioVoiceReactNativeScopeVoice
                       body:@{
                         kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeVoiceEventTypeValueIncomingCallInvite,
                         kTwilioVoiceReactNativeEventKeyCallInvite: [self callInviteInfo:callInvite]}];
}

- (void)cancelledCallInviteReceived:(TVOCancelledCallInvite *)cancelledCallInvite error:(NSError *)error {
    if (cancelledCallInvite == nil) {
        NSLog(@"[TwilioVoiceReactNative] cancelledCallInviteReceived: nil cancelledCallInvite");
        // Valid VoIP push was already consumed by Twilio SDK; still must report to CallKit.
        [self reportAndEndUnrecognizedIncomingCall];
        return;
    }

    NSString *cancelledCallSid = cancelledCallInvite.callSid;
    if (cancelledCallSid == nil || cancelledCallSid.length == 0) {
        NSLog(@"[TwilioVoiceReactNative] cancelledCallInviteReceived: missing callSid");
        [self reportAndEndUnrecognizedIncomingCall];
        return;
    }

    // SMR-7706: every invite of the cancelled call, not only the first one found. Each invite
    // has its own CallKit call, and one left in the map keeps ringing after the cancel.
    NSMutableArray<NSString *> *uuids = [NSMutableArray array];
    for (NSString *uuidKey in [self.callInviteMap allKeys]) {
        TVOCallInvite *callInvite = self.callInviteMap[uuidKey];
        if (callInvite == nil || callInvite.callSid == nil) {
            continue;
        }
        if ([callInvite.callSid isEqualToString:cancelledCallSid]) {
            [uuids addObject:uuidKey];
        }
    }

    if (uuids.count == 0) {
        // Cancel push with no locally tracked invite (race / cold start / already
        // cleaned up). handleNotification: returned YES so PushKit still requires
        // a CallKit report for this push.
        NSLog(@"[TwilioVoiceReactNative] cancelledCallInviteReceived: no matching call invite for callSid %@", cancelledCallSid);
        [self reportAndEndUnrecognizedIncomingCall];
        return;
    }

    for (NSString *uuid in uuids) {
        self.cancelledCallInviteMap[uuid] = cancelledCallInvite;
    }

    // Sent once: JS delivers it to every CallInvite object with this callSid.
    NSMutableDictionary *eventBody = [@{
        kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallInviteEventTypeValueCancelled,
        kTwilioVoiceReactNativeCallInviteEventKeyCallSid: cancelledCallSid,
        kTwilioVoiceReactNativeEventKeyCancelledCallInvite: [self cancelledCallInviteInfo:cancelledCallInvite],
    } mutableCopy];

    if (error != nil) {
        eventBody[kTwilioVoiceReactNativeVoiceErrorKeyError] = @{
            kTwilioVoiceReactNativeVoiceErrorKeyCode: @(error.code),
            kTwilioVoiceReactNativeVoiceErrorKeyMessage: [error localizedDescription] ?: @"",
        };
    }

    [self sendEventWithName:kTwilioVoiceReactNativeScopeCallInvite body:eventBody];

    for (NSString *uuid in uuids) {
        // Ring-group / call-distribution calls ring every member simultaneously.
        // When one member answers, Twilio cancels the invite on all the others.
        // Report those cancellations to CallKit as "answered elsewhere" so iOS does
        // NOT log them as red "Missed" calls (or bump the missed-call badge) on the
        // non-answering members' devices. The backend flags such calls with the
        // `isGroupCall` custom parameter on the invite.
        TVOCallInvite *matchedInvite = self.callInviteMap[uuid];
        BOOL isGroupCall = [matchedInvite.customParameters[@"isGroupCall"] boolValue];

        // TEMP (SMR-6844): both sources logged so we can see the exact key/value the
        // backend sends and whether the cancelled invite carries the params too.
        NSLog(@"[TwilioVoiceReactNative] cancelled invite %@ isGroupCall=%d invite=%@ cancelled=%@",
              cancelledCallSid,
              isGroupCall,
              matchedInvite.customParameters,
              cancelledCallInvite.customParameters);

        [self.callInviteMap removeObjectForKey:uuid];

        // TEMP (SMR-6844): the "answered elsewhere" branch is disabled and the
        // default behavior restored while the ticket is investigated further.
        // Reporting every group-call cancel as "answered elsewhere" also hides the
        // calls nobody in the group answered, which should still be logged as missed
        // — and nothing here can tell the two apart: Twilio cancels the invite
        // identically in both cases (verified on device: 31008 / "Call Cancelled" /
        // "SIP/2.0 410 Gone" either way), and neither the RN SDK nor the native iOS
        // SDK exposes a cancellation reason or a call state. Only the backend knows,
        // via GET core/voice/call/{callSid}, so the call has to be held here until
        // the app reports that status back. Restore this branch together with that
        // hold, not on its own.
        // if (isGroupCall) {
        //     [self.callKitProvider reportCallWithUUID:[[NSUUID alloc] initWithUUIDString:uuid]
        //                                  endedAtDate:[NSDate date]
        //                                       reason:CXCallEndedReasonAnsweredElsewhere];
        // } else {
        // 1:1 direct call — keep the default behavior so a genuinely missed call
        // is still logged as a red "Missed" entry in native Recents.
        // SMR-7706: reported as ended instead of requesting a CXEndCallAction. CallKit keeps
        // the call ringing until this provider's delegate performs that action, and the
        // delegate runs on the main queue: with the main thread busy the call rang on (1 s
        // measured, see releaseCallInviteOffMainThread:), and an Accept tapped meanwhile
        // answered an invite that was already removed (31500, the call dropped at once).
        // A report takes effect without the delegate. Unanswered, because the call must
        // still be logged as missed.
        if (self.callMap[uuid]) {
            // The user answered just before the cancel arrived, so the invite already has a
            // call (still connecting). That call is ended by the action, as before:
            // performEndCallAction disconnects it and JS gets the call's end. A report alone
            // left it connecting until it failed, with the app's call screen open.
            [self endCallWithUuid:[[NSUUID alloc] initWithUUIDString:uuid]];
        } else {
            [self.callKitProvider reportCallWithUUID:[[NSUUID alloc] initWithUUIDString:uuid]
                                         endedAtDate:[NSDate date]
                                              reason:CXCallEndedReasonUnanswered];
        }
        // }

        [self releaseCallInviteOffMainThread:matchedInvite];
    }
}

// Dropping the last reference to a cancelled TVOCallInvite blocks the thread that drops it:
// the SDK's destructor waits for its signaling thread (SMR-7706: a 1.01 s main-thread hang
// after every cancelled invite, in the hang reports under cancelledCallInviteReceived:error:).
// Seen on TwilioVoice 6.13.5, recheck on an SDK upgrade. The symbolicated stack:
// -[TVOCallInvite dealloc] > CallInviteImpl::~CallInviteImpl > CallImpl::willDestroy >
// rtc::Thread::BlockingCall onto the signaling thread, which runs SipClient::~SipClient >
// resip::ThreadIf::join. The teardown runs on the signaling thread whichever thread
// releases the invite; only the wait moves.
// The block keeps the invite until the main-thread references are gone (they end with the
// current main-queue block), so the last release, and the wait, happen off the main thread.
// The 5 s hold of a rejected invite in performEndCallAction stays on the main queue: the
// reject path was not measured or changed in SMR-7706.
- (void)releaseCallInviteOffMainThread:(TVOCallInvite *)callInvite {
    if (callInvite == nil) {
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSLog(@"[TwilioVoiceReactNative] Releasing cancelled TVOCallInvite for callSid %@", callInvite.callSid);
    });
}

@end
