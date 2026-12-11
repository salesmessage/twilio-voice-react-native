//
//  TwilioVoiceReactNative+CallInvite.m
//  TwilioVoiceReactNative
//
//  Copyright © 2023 Twilio, Inc. All rights reserved.
//

@import TwilioVoice;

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
    // SMR-6412: the SDK declares both arguments nonnull. They are checked anyway: a nil value
    // in the dictionary literals below throws.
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

    NSString *uuid;
    for (NSString *uuidKey in [self.callInviteMap allKeys]) {
        TVOCallInvite *callInvite = self.callInviteMap[uuidKey];
        if (callInvite == nil || callInvite.callSid == nil) {
            continue;
        }
        if ([callInvite.callSid isEqualToString:cancelledCallSid]) {
            uuid = uuidKey;
            break;
        }
    }

    // SMR-6203: a cancel can come for an invite that is no longer tracked (already answered,
    // rejected or cancelled). NSAssert is compiled out of release builds, and a nil key in the
    // map below then throws.
    if (!uuid) {
        // Cancel push with no locally tracked invite (race / cold start / already
        // cleaned up). handleNotification: returned YES so PushKit still requires
        // a CallKit report for this push.
        // SMR-6748, kept as on 1.7.0-salesmsg. TwilioVoice.h of 6.13.6 says a cancellation
        // comes over the SDK's own connection, not as a push, so this report may not be
        // needed; remove it only after a check on a device.
        NSLog(@"[TwilioVoiceReactNative] cancelledCallInviteReceived: no matching call invite for callSid %@", cancelledCallSid);
        [self reportAndEndUnrecognizedIncomingCall];
        return;
    }

    self.cancelledCallInviteMap[uuid] = cancelledCallInvite;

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

    [self.callInviteMap removeObjectForKey:uuid];

    [self endCallWithUuid:[[NSUUID alloc] initWithUUIDString:uuid]];
}

@end
