//
//  TwilioVoiceReactNative+CallKit.m
//  TwilioVoiceReactNative
//
//  Copyright © 2022 Twilio, Inc. All rights reserved.
//

@import CallKit;
@import TwilioVoice;

#import "TwilioVoiceReactNative.h"
#import "TwilioVoiceReactNativeConstants.h"

NSString * const kDefaultCallKitConfigurationName = @"Twilio Voice React Native";

NSString * const kCustomParametersKeyCallerName = @"CallerName";

// SMR-8089: from the end of a call to the earliest request that resumes ours; see `callObserver:callChanged:`.
static const NSTimeInterval kResumeAfterOtherCallDelay = 1.0;

@interface TwilioVoiceReactNative (CallKit) <CXProviderDelegate, CXCallObserverDelegate, TVOCallDelegate, AVAudioPlayerDelegate>

@end

@implementation TwilioVoiceReactNative (CallKit)

#pragma mark - CallKit helper methods

- (void)initializeCallKit {
    [self initializeCallKitWithConfiguration:nil];
}

- (void)initializeCallKitWithConfiguration:(NSDictionary *)configuration {
    CXProviderConfiguration *callKitConfiguration = [CXProviderConfiguration new];

    if (configuration[kTwilioVoiceReactNativeCallKitMaximumCallGroups]) {
        callKitConfiguration.maximumCallGroups = [configuration[kTwilioVoiceReactNativeCallKitMaximumCallGroups] intValue];
    } else {
        callKitConfiguration.maximumCallGroups = 1;
    }

    if (configuration[kTwilioVoiceReactNativeCallKitMaximumCallsPerCallGroup]) {
        callKitConfiguration.maximumCallsPerCallGroup = [configuration[kTwilioVoiceReactNativeCallKitMaximumCallsPerCallGroup] intValue];
    } else {
        callKitConfiguration.maximumCallsPerCallGroup = 1;
    }

    float version = [[UIDevice currentDevice].systemVersion floatValue];
    if (version > 11.0 && configuration[kTwilioVoiceReactNativeCallKitIncludesCallsInRecents]) {
        callKitConfiguration.includesCallsInRecents = [configuration[kTwilioVoiceReactNativeCallKitIncludesCallsInRecents] boolValue];
    }

    if (configuration[kTwilioVoiceReactNativeCallKitSupportedHandleTypes]) {
        NSSet *supportedHandleTypes = [NSSet setWithArray:configuration[kTwilioVoiceReactNativeCallKitSupportedHandleTypes]];
        callKitConfiguration.supportedHandleTypes = supportedHandleTypes;
    } else {
        callKitConfiguration.supportedHandleTypes = [NSSet setWithArray:@[@(CXHandleTypeGeneric), @(CXHandleTypePhoneNumber)]];
    }

    if (configuration[kTwilioVoiceReactNativeCallKitIconTemplateImageData] && [configuration[kTwilioVoiceReactNativeCallKitIconTemplateImageData] isKindOfClass:[NSString class]]) {
        UIImage *icon = [UIImage imageNamed:configuration[kTwilioVoiceReactNativeCallKitIconTemplateImageData]];
        callKitConfiguration.iconTemplateImageData = UIImagePNGRepresentation(icon);
    }

    if (configuration[kTwilioVoiceReactNativeCallKitRingtoneSound] && [configuration[kTwilioVoiceReactNativeCallKitRingtoneSound] isKindOfClass:[NSString class]]) {
        callKitConfiguration.ringtoneSound = configuration[kTwilioVoiceReactNativeCallKitRingtoneSound];
    }

    self.callKitProvider = [[CXProvider alloc] initWithConfiguration:callKitConfiguration];
    [self.callKitProvider setDelegate:self queue:nil];
    self.callKitCallController = [CXCallController new];
    // SMR-8089: on the main queue, like the provider's delegate, since both read `callMap`.
    [self.callKitCallController.callObserver setDelegate:self queue:nil];
}

- (NSString *)getDisplayName:(NSString *)template
            customParameters:(NSDictionary<NSString *, NSString *> *)customParameters {
    NSString *processedTemplate = template;
    for (NSString *paramKey in customParameters) {
        NSString *paramValue = customParameters[paramKey];
        NSString *wrappedParamKey = [NSString stringWithFormat:@"${%@}", paramKey];
        processedTemplate = [processedTemplate stringByReplacingOccurrencesOfString:wrappedParamKey withString:paramValue];
    }
    return processedTemplate;
}

- (void)reportNewIncomingCall:(TVOCallInvite *)callInvite {
    NSString *handleName = callInvite.from;

    @try {
        NSDictionary *customParams = callInvite.customParameters;

        if (customParams[kCustomParametersKeyCallerName]) {
            handleName = customParams[kCustomParametersKeyCallerName];
        }
    } @catch (NSException *exception) {
        [self sendEventWithName:kTwilioVoiceReactNativeScopeVoice
                          body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeVoiceEventError,
                              kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @31500,
                              kTwilioVoiceReactNativeVoiceErrorKeyMessage: exception.description}}];
    }

    if (handleName == nil) {
        handleName = @"Unknown Caller";
    }

    NSUserDefaults *preferences = [NSUserDefaults standardUserDefaults];
    NSString *preferenceKey = @"incomingCallContactHandleTemplate";
    if ([preferences objectForKey:preferenceKey] != nil) {
        const NSString *preferenceVal = [preferences stringForKey:preferenceKey];
        if ([preferenceVal length] > 0) {
            handleName = [self getDisplayName:preferenceVal customParameters:[callInvite customParameters]];
        }
    }

    CXHandle *callHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:handleName];

    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = callHandle;
    callUpdate.localizedCallerName = handleName;
    callUpdate.supportsDTMF = YES;
    callUpdate.supportsHolding = YES;
    callUpdate.supportsGrouping = NO;
    callUpdate.supportsUngrouping = NO;
    callUpdate.hasVideo = NO;

    [self.callKitProvider reportNewIncomingCallWithUUID:callInvite.uuid update:callUpdate completion:^(NSError *error) {
        if (!error) {
            NSLog(@"Incoming call successfully reported.");
        } else {
            NSLog(@"Failed to report incoming call: %@.", error);

          [self sendEventWithName:kTwilioVoiceReactNativeScopeVoice
              body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeVoiceEventError,
                  kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @(error.code),
                  kTwilioVoiceReactNativeVoiceErrorKeyMessage: [NSString stringWithFormat:@"reportNewIncomingCallWithUUID ERROR: %@", [error localizedDescription]] }}];
        }
    }];
}

- (void)reportAndEndUnrecognizedIncomingCall {
    if (self.callKitProvider == nil) {
        NSLog(@"[TwilioVoiceReactNative] reportAndEndUnrecognizedIncomingCall: callKitProvider is nil, initializing");
        [self initializeCallKit];
    }

    if (self.callKitProvider == nil) {
        NSLog(@"[TwilioVoiceReactNative] reportAndEndUnrecognizedIncomingCall: callKitProvider still nil after initializeCallKit");
        return;
    }

    // We don't have a real call invite to report (that's the whole problem),
    // so report a placeholder call purely to satisfy PushKit's "every VoIP
    // push must result in a CallKit report" requirement, then end it right
    // away. This never rings or shows UI for longer than an instant, but it
    // prevents iOS from killing the app for an unreported VoIP push.
    NSUUID *placeholderUuid = [NSUUID UUID];
    CXHandle *callHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:@"Unknown"];
    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = callHandle;

    [self.callKitProvider reportNewIncomingCallWithUUID:placeholderUuid update:callUpdate completion:^(NSError *error) {
        if (error) {
            NSLog(@"[TwilioVoiceReactNative] reportAndEndUnrecognizedIncomingCall: reportNewIncomingCallWithUUID error: %@", error);
            return;
        }

        [self.callKitProvider reportCallWithUUID:placeholderUuid endedAtDate:[NSDate date] reason:CXCallEndedReasonFailed];
    }];
}

- (void)answerCallInvite:(NSUUID *)uuid
              completion:(void(^)(BOOL success, NSError *error))completionHandler {
    self.callKitCompletionCallback = completionHandler;
    CXAnswerCallAction *answerCallAction = [[CXAnswerCallAction alloc] initWithCallUUID:uuid];
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:answerCallAction];

    [self.callKitCallController requestTransaction:transaction completion:^(NSError *error) {
        if (error) {
            // NOTE: this failure path never invokes `self.callKitCompletionCallback`,
            // which has two consequences:
            //
            //   1. The completion block in `callInvite_accept` never runs, so the
            //      promise returned by `CallInvite.accept()` never settles.
            //   2. That same block is what removes this call's entries from
            //      `iceServersMap` and `iceTransportPolicyMap`, so those entries
            //      leak for the lifetime of the app session.
            //
            // Invoking the callback with a failure here would address both. Left
            // as-is to keep this change scoped; (1) predates the ICE options work.
            //
            // See VBLOCKS-7039
            NSLog(@"Failed to submit answer-call transaction request: %@", error);
        } else {
            NSLog(@"Answer-call transaction successfully done");
        }
    }];
}

- (void)endCallWithUuid:(NSUUID *)uuid {
    CXEndCallAction *endCallAction = [[CXEndCallAction alloc] initWithCallUUID:uuid];
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:endCallAction];

    [self.callKitCallController requestTransaction:transaction completion:^(NSError *error) {
        if (error) {
            NSLog(@"Failed to submit end-call transaction request: %@", error);
        } else {
            NSLog(@"End-call transaction successfully done");
        }
    }];
}

- (void)resumeCallKitHoldWithUuid:(NSUUID *)uuid
                        automatic:(BOOL)automatic
                       completion:(void(^)(NSError *error))completionHandler {
    // SMR-8089: too early after a call ended, see `callObserver:callChanged:`. The user's Resume
    // does nothing then: the automatic resume is due within that second, or the next tap goes
    // through.
    NSTimeInterval sinceLastCallEnd = [NSProcessInfo processInfo].systemUptime - self.lastCallKitCallEndUptime;
    if (!automatic && sinceLastCallEnd < kResumeAfterOtherCallDelay) {
        if (completionHandler) {
            completionHandler(nil);
        }
        return;
    }

    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"callkit_unhold_requested" info:@{@"auto": @(automatic)}];

    CXSetHeldCallAction *setHeldCallAction = [[CXSetHeldCallAction alloc] initWithCallUUID:uuid onHold:NO];
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:setHeldCallAction];

    [self.callKitCallController requestTransaction:transaction completion:^(NSError *error) {
        if (error) {
            NSLog(@"Failed to submit unhold-call transaction request: %@", error);
            [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"callkit_unhold_failed" info:nil];
        } else {
            NSLog(@"Unhold-call transaction successfully done");
        }
        if (completionHandler) {
            completionHandler(error);
        }
    }];
}

- (void)makeCallWithAccessToken:(NSString *)accessToken
                         params:(NSDictionary *)params
                  contactHandle:(NSString *)contactHandle
                     iceServers:(NSArray<NSDictionary *> * _Nullable)iceServers
             iceTransportPolicy:(NSString * _Nullable)iceTransportPolicy
                       resolver:(RCTPromiseResolveBlock)resolver {
    self.accessToken = accessToken;
    self.twimlParams = params;

    NSString *handle = @"Default Contact";
    if ([contactHandle length] > 0) {
        handle = contactHandle;
    }

    CXHandle *callHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:handle];
    NSUUID *uuid = [NSUUID UUID];

    if (iceServers) {
        self.iceServersMap[uuid.UUIDString] = iceServers;
    }
    if (iceTransportPolicy) {
        self.iceTransportPolicyMap[uuid.UUIDString] = iceTransportPolicy;
    }

    // Stored before the transaction starts. The completion block below can run
    // on any queue and is the settle path when the transaction fails, so it has
    // to be able to find the resolver as soon as it runs.
    [self storeCallPromiseResolver:resolver forUuid:uuid.UUIDString];

    CXStartCallAction *startCallAction = [[CXStartCallAction alloc] initWithCallUUID:uuid handle:callHandle];
    CXTransaction *transaction = [[CXTransaction alloc] initWithAction:startCallAction];

    [self.callKitCallController requestTransaction:transaction completion:^(NSError *error) {
        if (error) {
            NSLog(@"StartCallAction transaction request failed: %@", [error localizedDescription]);

            // The entries stored above are otherwise only removed in
            // `performVoiceCallWithUUID`, which never runs when the transaction
            // fails, so clear them here.
            //
            // NOTE: `iceServersMap` and `iceTransportPolicyMap` are
            // unsynchronized `NSMutableDictionary`s accessed from more than one
            // queue -- written from the React Native bridge queue (here, and in
            // `callInvite_accept`), read and removed on the main queue (the
            // `perform*` methods, where read-then-remove is also not atomic),
            // and removed here on whichever queue CallKit invokes this block on.
            // Concurrent mutation of an `NSMutableDictionary` is unsafe.
            //
            // In practice this is hard to hit: it needs a failed start-call
            // transaction to overlap with another call being placed or accepted.
            // Guarding every access behind a single lock -- ideally by funneling
            // the map access through store/take/clear helpers -- would resolve
            // it, along with the pre-existing bridge/main race that this block
            // is not the cause of.
            //
            // See VBLOCKS-7040
            [self.iceServersMap removeObjectForKey:uuid.UUIDString];
            [self.iceTransportPolicyMap removeObjectForKey:uuid.UUIDString];

            // Settle the promise `voice_connect_ios` handed over. Its resolver
            // is otherwise only invoked from `performVoiceCallWithUUID`, which
            // CallKit never calls when the transaction itself fails, so
            // `Voice.connect()` stayed pending for the lifetime of the app and
            // the caller saw a hang rather than an error. Taken rather than
            // read, so that `performVoiceCallWithUUID` cannot settle it too.
            RCTPromiseResolveBlock resolver = [self takeCallPromiseResolverForUuid:uuid.UUIDString];
            if (resolver) {
                [self rejectPromiseWithName:resolver
                                       name:kTwilioVoiceReactNativeErrorCodeInvalidStateError
                                    message:[NSString stringWithFormat:
                                             @"CallKit rejected the start-call transaction: %@",
                                             [error localizedDescription]]];
            }
        } else {
            NSLog(@"StartCallAction transaction request successful");

            CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];

            callUpdate.remoteHandle = callHandle;
            callUpdate.supportsDTMF = YES;
            callUpdate.supportsHolding = YES;
            callUpdate.supportsGrouping = NO;
            callUpdate.supportsUngrouping = NO;
            callUpdate.hasVideo = NO;

            [self.callKitProvider reportCallWithUUID:uuid updated:callUpdate];
        }
    }];
}

- (void)performVoiceCallWithUUID:(NSUUID *)uuid
                          client:(NSString *)client
                      completion:(void(^)(BOOL success, NSError *error))completionHandler {

    NSString *uuidString = uuid.UUIDString;
    TVOIceOptions *iceOptions = [self buildTVOIceOptionsWithServers:self.iceServersMap[uuidString]
                                                    transportPolicy:self.iceTransportPolicyMap[uuidString]];
    [self.iceServersMap removeObjectForKey:uuidString];
    [self.iceTransportPolicyMap removeObjectForKey:uuidString];

    // TVOConnectOptions throws NSInvalidArgumentException ("An access token is required to
    // connect a Call") for an empty token, which crashed the app.
    if (!self.accessToken || self.accessToken.length == 0) {
        NSLog(@"[TwilioVoiceReactNative] performVoiceCallWithUUID: accessToken is not set, aborting connect");
        NSString *message = @"Access token is not set. Cannot connect the call.";
        [self sendEventWithName:kTwilioVoiceReactNativeScopeVoice
                        body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeVoiceEventError,
                            kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @20101,
                            kTwilioVoiceReactNativeVoiceErrorKeyMessage: message}}];

        // Settles `Voice.connect()`, which otherwise stays pending: this method is the only
        // settle path once the start-call transaction succeeded.
        RCTPromiseResolveBlock resolver = [self takeCallPromiseResolverForUuid:uuidString];
        if (resolver) {
            [self rejectPromiseWithName:resolver
                                   name:kTwilioVoiceReactNativeErrorCodeInvalidStateError
                                message:message];
        }

        // The start-call action already reported the call as connecting; end it, or the
        // system call UI keeps a call that never connects.
        [self.callKitProvider reportCallWithUUID:uuid endedAtDate:[NSDate date] reason:CXCallEndedReasonFailed];

        completionHandler(NO, nil);
        return;
    }

    TVOConnectOptions *connectOptions =
    [TVOConnectOptions optionsWithAccessToken:self.accessToken
                                        block:^(TVOConnectOptionsBuilder *builder) {
        builder.params = self.twimlParams;
        builder.uuid = uuid;
        builder.callMessageDelegate = self;

        if (iceOptions) {
            builder.iceOptions = iceOptions;
        }
    }];

    TVOCall *call = [TwilioVoiceSDK connectWithOptions:connectOptions delegate:self];

    // Taken rather than read, so the transaction's completion block cannot
    // settle this promise as well. A nil `call` used to fall through without
    // settling it at all, which left `Voice.connect()` pending for the lifetime
    // of the application.
    RCTPromiseResolveBlock resolver = [self takeCallPromiseResolverForUuid:uuidString];
    if (call) {
        self.callMap[call.uuid.UUIDString] = call;
        if (resolver) {
            [self resolvePromise:resolver value:[self callInfo:call]];
        }
    } else if (resolver) {
        [self rejectPromiseWithName:resolver
                               name:kTwilioVoiceReactNativeErrorCodeInvalidStateError
                            message:@"The Twilio Voice SDK could not create the call."];
    }
    self.callKitCompletionCallback = completionHandler;
}

- (void)performAnswerVoiceCallWithUUID:(NSUUID *)uuid
                            completion:(void(^)(BOOL success))completionHandler {
    NSAssert(self.callInviteMap[uuid.UUIDString], @"No call invite");

    NSString *uuidString = uuid.UUIDString;
    TVOIceOptions *iceOptions = [self buildTVOIceOptionsWithServers:self.iceServersMap[uuidString]
                                                    transportPolicy:self.iceTransportPolicyMap[uuidString]];
    [self.iceServersMap removeObjectForKey:uuidString];
    [self.iceTransportPolicyMap removeObjectForKey:uuidString];

  @try {
    TVOCallInvite *callInvite = self.callInviteMap[uuid.UUIDString];
    TVOAcceptOptions *acceptOptions = [TVOAcceptOptions optionsWithCallInvite:callInvite block:^(TVOAcceptOptionsBuilder *builder) {
        builder.uuid = uuid;
        builder.callMessageDelegate = self;
        if (iceOptions) {
            builder.iceOptions = iceOptions;
        }
    }];

    TVOCall *call = [callInvite acceptWithOptions:acceptOptions delegate:self];

    if (!call) {
        completionHandler(NO);
    } else {
        self.callMap[call.uuid.UUIDString] = call;
    }

    [self sendEventWithName:kTwilioVoiceReactNativeScopeCallInvite
                       body:@{
                         kTwilioVoiceReactNativeCallInviteEventKeyType: kTwilioVoiceReactNativeCallInviteEventTypeValueAccepted,
                         kTwilioVoiceReactNativeCallInviteEventKeyCallSid: callInvite.callSid,
                         kTwilioVoiceReactNativeEventKeyCallInvite: [self callInviteInfo:callInvite]}];
  } @catch (NSException *exception) {
      [self sendEventWithName:kTwilioVoiceReactNativeScopeVoice
                      body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeVoiceEventError,
                          kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @31500,
                          kTwilioVoiceReactNativeVoiceErrorKeyMessage: exception.description}}];
  }
}

- (void)updateCall:(NSString *)uuid callerHandle:(NSString *)handle {
    CXHandle *callHandle = [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:handle];
    CXCallUpdate *callUpdate = [[CXCallUpdate alloc] init];
    callUpdate.remoteHandle = callHandle;
    callUpdate.localizedCallerName = handle;
    callUpdate.supportsDTMF = YES;
    callUpdate.supportsHolding = YES;
    callUpdate.supportsGrouping = NO;
    callUpdate.supportsUngrouping = NO;
    callUpdate.hasVideo = NO;

    dispatch_async(dispatch_get_main_queue(), ^{
        [self.callKitProvider reportCallWithUUID:[[NSUUID alloc] initWithUUIDString:uuid] updated:callUpdate];
    });
}

#pragma mark - CXCallObserverDelegate

// SMR-8089: our call when CallKit holds it and no other call is ringing or talking. `calls` blocks
// only until CallKit has given the observer its first state; this runs after it reported a change.
- (NSUUID *)callKitHeldCallUuidWithNoOtherCall {
    NSUUID *heldCallUuid = nil;
    for (CXCall *call in self.callKitCallController.callObserver.calls) {
        if (call.hasEnded) {
            continue;
        }
        if (!call.isOnHold) {
            return nil;
        }
        if (self.callMap[call.UUID.UUIDString]) {
            heldCallUuid = call.UUID;
        }
    }
    return heldCallUuid;
}

// SMR-8089: iOS holds our call when the user answers another one (cellular, another app) and does
// not resume it when that call ends: no `performSetHeldCallAction`, no audio session. So when a
// call ends and no other call is left ringing or talking, ask CallKit to resume ours. Any CallKit
// hold is taken off then, whatever caused it: the system call screen has no button to resume one,
// and an app with no resume control of its own leaves the user no way out of it.
//
// Not at once: 0.07 to 0.25 s after the other call ends (measured on a device), iOS deactivates our
// audio session one more time. An unhold performed before that enables the audio device
// (`performSetHeldCallAction`), and this deactivation then disables it again: the call is off hold
// and silent with nothing left to resume. `resumeCallKitHoldWithUuid:` keeps the user's Resume out
// of that time as well.
- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
    if (!call.hasEnded) {
        return;
    }
    self.lastCallKitCallEndUptime = [NSProcessInfo processInfo].systemUptime;

    if (![self callKitHeldCallUuidWithNoOtherCall]) {
        return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kResumeAfterOtherCallDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        // Checked again: within the delay the user can resume or end the call, or take another one.
        NSUUID *heldCallUuid = [self callKitHeldCallUuidWithNoOtherCall];
        if (heldCallUuid) {
            [self resumeCallKitHoldWithUuid:heldCallUuid automatic:YES completion:nil];
        }
    });
}

#pragma mark - CXProviderDelegate

- (void)providerDidReset:(CXProvider *)provider {
    // SMR-8073: before the audio graph stops, so the time is CallKit's.
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"provider_reset" info:nil];
    [TwilioVoiceReactNative twilioAudioDevice].enabled = NO;
}

- (void)providerDidBegin:(CXProvider *)provider {

}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)audioSession {
    // SMR-8073: `enabled = YES` only allows the SDK to start its audio graph once the call has audio
    // to play or record; `audio_device_enabled` marks the flag being set, not the graph running.
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"audio_session_activated" info:nil];
    [TwilioVoiceReactNative twilioAudioDevice].enabled = YES;
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"audio_device_enabled" info:nil];
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)audioSession {
    // SMR-8073: before the audio graph stops, so the time is CallKit's.
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"audio_session_deactivated" info:nil];
    [TwilioVoiceReactNative twilioAudioDevice].enabled = NO;
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action {
    if (self.callMap[action.callUUID.UUIDString]) {
        TVOCall *call = self.callMap[action.callUUID.UUIDString];

        // SMR-7651: every end on this device comes here (JS `call.disconnect()` too, through
        // endCallWithUuid), so the app can tell its own hang-up from the other side's. Sent before
        // the disconnect, so it reaches JS ahead of the Disconnected event.
        [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                           body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventDisconnectRequested,
                                  kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]}];

        [call disconnect];
    } else if (self.callInviteMap[action.callUUID.UUIDString]) {
        TVOCallInvite *callInvite = self.callInviteMap[action.callUUID.UUIDString];
        [callInvite reject];
        [self sendEventWithName:kTwilioVoiceReactNativeScopeCallInvite
                           body:@{
                             kTwilioVoiceReactNativeCallInviteEventKeyType: kTwilioVoiceReactNativeCallInviteEventTypeValueRejected,
                             kTwilioVoiceReactNativeCallInviteEventKeyCallSid: callInvite.callSid,
                             kTwilioVoiceReactNativeEventKeyCallInvite: [self callInviteInfo:callInvite]}];
        [self.callInviteMap removeObjectForKey:action.callUUID.UUIDString];

        // Keep TVOCallInvite alive for a few seconds after reject so the
        // underlying Twilio Voice iOS SDK can finish rejection signaling and
        // safely handle a late-arriving cancellation event without
        // dereferencing a freed object. The dispatch_after block strongly
        // retains `callInvite` until it runs, then releases it.
        // See TVOCallInvite lifecycle contract:
        // https://www.twilio.com/docs/voice/sdks/ios/changelog
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSLog(@"[TwilioVoiceReactNative] Releasing retained TVOCallInvite for callSid %@", callInvite.callSid);
        });
    }

    [action fulfill];
}

// SMR-8104: with the app in the background, the configuration block cannot change a session another player left
// active (a video or an audio record of the app) to playAndRecord / voiceChat: setCategory fails with
// cannotInterruptOthers, the block ignores the error, and the call has no microphone and no sound (a session left as
// playback) or runs in the default mode on the loudspeaker (one left as playAndRecord / default by the old audio
// player). Deactivate that session and configure again; CallKit activates the session for the call afterwards. Both
// the category and the mode are checked, so a session that already has both (another call of ours, a configuration
// that worked) is left alone. This relies on the SDK's default block of the pinned TwilioVoice (6.13.6) ending in
// playAndRecord / voiceChat, as seen on a device; the module's own setCategory calls set voiceChat too. If a later
// SDK's block sets another mode, every answer and dial would run the block twice and post `ok: false`.
- (void)configureCallAudioSession {
    [TwilioVoiceReactNative twilioAudioDevice].block();
    if ([self isCallAudioSessionConfigured]) {
        return;
    }

    NSError *deactivateError = nil;
    [[AVAudioSession sharedInstance] setActive:NO error:&deactivateError];
    [TwilioVoiceReactNative twilioAudioDevice].block();

    // `deactivate_error_code`: of the deactivation, 0 when it worked; `ok`: whether the retry configured the session.
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"audio_session_reconfigured"
                                                 info:@{@"ok": @([self isCallAudioSessionConfigured]),
                                                        @"deactivate_error_code": @(deactivateError ? deactivateError.code : 0)}];
}

- (BOOL)isCallAudioSessionConfigured {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    return [session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord]
        && [session.mode isEqualToString:AVAudioSessionModeVoiceChat];
}

- (void)provider:(CXProvider *)provider performStartCallAction:(CXStartCallAction *)action {
    // SMR-8073: before and after the session configuration, so its time and duration show. The
    // observer reads the session later on its own queue: the state it attaches to `*_configured`
    // tells whether the configuration took effect, while the one attached to `*_action` may already
    // be the configured one (only its time is exact).
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"start_call_action" info:nil];
    [TwilioVoiceReactNative twilioAudioDevice].enabled = NO;
    [self configureCallAudioSession];
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"start_call_configured" info:nil];

    [self.callKitProvider reportOutgoingCallWithUUID:action.callUUID startedConnectingAtDate:[NSDate date]];

    __weak typeof(self) weakSelf = self;
    [self performVoiceCallWithUUID:action.callUUID client:nil completion:^(BOOL success, NSError *error) {
        __strong typeof(self) strongSelf = weakSelf;
        if (success) {
            NSLog(@"performVoiceCallWithUUID successful");
            [strongSelf.callKitProvider reportOutgoingCallWithUUID:action.callUUID connectedAtDate:[NSDate date]];
        } else {
            NSLog(@"performVoiceCallWithUUID failed");
        }
    }];

    [action fulfill];
}

- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action {
    // SMR-8073: as in performStartCallAction.
    BOOL hasInvite = self.callInviteMap[action.callUUID.UUIDString] != nil;
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"answer_action" info:@{@"has_invite": @(hasInvite)}];

    // SMR-7706: the invite is gone (cancelled just before the user tapped Accept), so there
    // is nothing to accept. Fulfilling the action showed a connected call that dropped at
    // once; fail it and end the CallKit call instead. Before the audio session is set up for
    // a call: there is none.
    if (!hasInvite) {
        NSLog(@"[TwilioVoiceReactNative] performAnswerCallAction: no call invite for %@", action.callUUID.UUIDString);

        // The code and message of the exception TVOAcceptOptions threw for this answer
        // before, so the app keeps reporting it as the same error.
        NSString *noInviteMessage = @"A call invite is required.";
        [self sendEventWithName:kTwilioVoiceReactNativeScopeVoice
                           body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeVoiceEventError,
                                  kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @31500,
                                                                               kTwilioVoiceReactNativeVoiceErrorKeyMessage: noInviteMessage}}];

        // A JS callInvite.accept() of this invite waits for the callback answerCallInvite:
        // stored: without this it never settles, and the stale block fires on the next call
        // that connects. The slot is shared with a call that is still connecting (an outgoing
        // one, or another answered invite), so it is left alone while there is one.
        BOOL hasConnectingCall = NO;
        for (TVOCall *call in [self.callMap allValues]) {
            if (call.state == TVOCallStateConnecting || call.state == TVOCallStateRinging) {
                hasConnectingCall = YES;
                break;
            }
        }
        if (self.callKitCompletionCallback && !hasConnectingCall) {
            self.callKitCompletionCallback(NO, [NSError errorWithDomain:kTVOErrorDomain
                                                                  code:31500
                                                              userInfo:@{NSLocalizedDescriptionKey: noInviteMessage}]);
            self.callKitCompletionCallback = nil;
        }

        [action fail];
        [self.callKitProvider reportCallWithUUID:action.callUUID endedAtDate:[NSDate date] reason:CXCallEndedReasonFailed];
        return;
    }

    [TwilioVoiceReactNative twilioAudioDevice].enabled = NO;
    [self configureCallAudioSession];
    [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"answer_configured" info:nil];

    [self performAnswerVoiceCallWithUUID:action.callUUID completion:^(BOOL success) {
        if (success) {
            NSLog(@"performAnswerVoiceCallWithUUID successful");
        } else {
            NSLog(@"performAnswerVoiceCallWithUUID failed");
        }
    }];

    [action fulfill];
}

- (void)provider:(CXProvider *)provider performSetHeldCallAction:(CXSetHeldCallAction *)action {
    if (self.callMap[action.callUUID.UUIDString]) {
        TVOCall *call = self.callMap[action.callUUID.UUIDString];
        [call setOnHold:action.isOnHold];

        // SMR-8089: iOS does not call `didActivateAudioSession` for a call resumed after another
        // call has ended, so nothing else would enable the audio device and the call would be off
        // hold and silent. Twilio's quickstart enables it here for the same reason (Apple Developer
        // Forums thread 694836). A `didActivateAudioSession` that does come sets the same flag.
        if (!action.isOnHold) {
            [TwilioVoiceReactNative twilioAudioDevice].enabled = YES;
            [TwilioVoiceReactNative postAudioDiagnosticsEvent:@"audio_device_enabled" info:nil];
        }

        [action fulfill];

        // JS `call.hold()` sets the hold state directly, so this action always comes from the
        // system: its call UI, another call answered over this one, or the resume this module
        // requests (SMR-8089, `resumeCallKitHoldWithUuid:`). Report it so the app can sync its
        // state (and track it).
        [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                           body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventCallKitHoldChanged,
                                  kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]}];
    } else {
        [action fail];
    }
}

- (void)provider:(CXProvider *)provider performSetMutedCallAction:(CXSetMutedCallAction *)action {
    if (self.callMap[action.callUUID.UUIDString]) {
        TVOCall *call = self.callMap[action.callUUID.UUIDString];
        [call setMuted:action.isMuted];
        [action fulfill];

        // JS `call.mute()` sets the mute state directly, so this action always comes from the
        // system call UI. Report it so the app can sync its state (and track it).
        [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                           body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventCallKitMuteChanged,
                                  kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]}];
    } else {
        [action fail];
    }
}

- (void)provider:(CXProvider *)provider performPlayDTMFCallAction:(CXPlayDTMFCallAction *)action {
    if (self.callMap[action.callUUID.UUIDString]) {
        TVOCall *call = self.callMap[action.callUUID.UUIDString];
        [call sendDigits:action.digits];
        [action fulfill];
    } else {
        [action fail];
    }
}

#pragma mark - TVOCallDelegate

- (void)callDidStartRinging:(TVOCall *)call {
    [self playRingback];

    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                       body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventRinging,
                              kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]}];
}

- (void)callDidConnect:(TVOCall *)call {
    self.callConnectMap[call.uuid.UUIDString] = [self getSimplifiedISO8601FormattedTimestamp:[NSDate date]];

    [self stopRingback];

    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                       body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventConnected,
                              kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]}];

    if (self.callKitCompletionCallback) {
        self.callKitCompletionCallback(YES, nil);
        self.callKitCompletionCallback = nil;
    }
}

- (void)call:(TVOCall *)call didDisconnectWithError:(NSError *)error {
    NSDictionary *messageBody = [NSDictionary dictionary];
    if (error) {
        messageBody = @{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventDisconnected,
                        kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call],
                        kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @(error.code),
                                                                     kTwilioVoiceReactNativeVoiceErrorKeyMessage: [error localizedDescription]}};
    } else {
        messageBody = @{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventDisconnected,
                        kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]};
    }

    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall body:messageBody];

    if (!self.userInitiatedDisconnect) {
        CXCallEndedReason reason = CXCallEndedReasonRemoteEnded;
        if (error) {
            reason = CXCallEndedReasonFailed;
        }

        [self.callKitProvider reportCallWithUUID:call.uuid endedAtDate:[NSDate date] reason:reason];
    }

    [self callDisconnected:call];
}

- (void)call:(TVOCall *)call didFailToConnectWithError:(NSError *)error {
    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                       body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventConnectFailure,
                              kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call],
                              kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @(error.code),
                                                                           kTwilioVoiceReactNativeVoiceErrorKeyMessage: [error localizedDescription]}}];

    if (self.callKitCompletionCallback) {
        self.callKitCompletionCallback(NO, error);
        self.callKitCompletionCallback = nil;
    }
    [self.callKitProvider reportCallWithUUID:call.uuid endedAtDate:[NSDate date] reason:CXCallEndedReasonFailed];

    [self callDisconnected:call];
}

- (void)callDisconnected:(TVOCall *)call {
    for (NSString *uuidKey in [self.callMap allKeys]) {
        TVOCall *activeCall = self.callMap[uuidKey];
        if (activeCall == call) {
            [self.callMap removeObjectForKey:uuidKey];
            [self.callConnectMap removeObjectForKey:call.uuid.UUIDString];
            break;
        }
    }

    // Remove the corresponding call invite only when the incoming call is finished.
    [self.callInviteMap removeObjectForKey:call.uuid.UUIDString];

    [self stopRingback];
    self.userInitiatedDisconnect = NO;
}

- (void)call:(TVOCall *)call isReconnectingWithError:(NSError *)error {
    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                       body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventReconnecting,
                              kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call],
                              kTwilioVoiceReactNativeVoiceErrorKeyError: @{kTwilioVoiceReactNativeVoiceErrorKeyCode: @(error.code),
                                                                           kTwilioVoiceReactNativeVoiceErrorKeyMessage: [error localizedDescription]}}];
}

- (void)callDidReconnect:(TVOCall *)call {
    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                       body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventReconnected,
                              kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call]}];
}

- (void)call:(TVOCall *)call
didReceiveQualityWarnings:(NSSet<NSNumber *> *)currentWarnings
previousWarnings:(NSSet<NSNumber *> *)previousWarnings {
    NSMutableArray<NSString *> *currentWarningEvents = [NSMutableArray array];
    for (NSNumber *warning in currentWarnings) {
        NSString *event = [self warningNameWithNumber:warning];
        [currentWarningEvents addObject:event];
    }

    NSMutableArray<NSString *> *previousWarningEvents = [NSMutableArray array];
    for (NSNumber *warning in previousWarnings) {
        NSString *event = [self warningNameWithNumber:warning];
        [previousWarningEvents addObject:event];
    }

    [self sendEventWithName:kTwilioVoiceReactNativeScopeCall
                       body:@{kTwilioVoiceReactNativeVoiceEventType: kTwilioVoiceReactNativeCallEventQualityWarningsChanged,
                              kTwilioVoiceReactNativeEventKeyCall: [self callInfo:call],
                              kTwilioVoiceReactNativeCallEventCurrentWarnings: currentWarningEvents,
                              kTwilioVoiceReactNativeCallEventPreviousWarnings: previousWarningEvents}];
}

#pragma mark - Ringback

- (void)playRingback {
    NSString *ringtonePath = [[NSBundle mainBundle] pathForResource:@"ringtone" ofType:@"wav"];
    if ([ringtonePath length] <= 0) {
        NSLog(@"Can't find sound file");
        return;
    }

    NSError *error;
    self.ringbackPlayer = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL URLWithString:ringtonePath] error:&error];
    if (error != nil) {
        NSLog(@"Failed to initialize audio player: %@", error);
    } else {
        self.ringbackPlayer.delegate = self;
        self.ringbackPlayer.numberOfLoops = -1;

        self.ringbackPlayer.volume = 1.0f;
        [self.ringbackPlayer play];
    }
}

- (void)stopRingback {
    if (!self.ringbackPlayer.isPlaying) {
        return;
    }

    [self.ringbackPlayer stop];
}

- (void)audioPlayerDidFinishPlaying:(AVAudioPlayer *)player successfully:(BOOL)flag {
    if (flag) {
        NSLog(@"Audio player finished playing successfully");
    } else {
        NSLog(@"Audio player finished playing with some error");
    }
}

- (void)audioPlayerDecodeErrorDidOccur:(AVAudioPlayer *)player error:(NSError *)error {
    NSLog(@"Decode error occurred: %@", error);
}

#pragma mark - Warning event conversion

- (NSString *)getSimplifiedISO8601FormattedTimestamp:(NSDate *)date {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    NSLocale *locale = [NSLocale currentLocale];
    [formatter setLocale:locale];
    [formatter setDateFormat:@"yyyy'-'MM'-'dd'T'HH':'mm':'ss'.'SSSZ"];

    return [formatter stringFromDate:date];
}

- (nullable TVOIceOptions *)buildTVOIceOptionsWithServers:(nullable NSArray<NSDictionary *> *)jsIceServers
                                          transportPolicy:(nullable NSString *)jsIceTransportPolicy {
    NSMutableArray<TVOIceServer *> *nativeIceServers = [NSMutableArray new];
    for (NSDictionary *jsIceServer in jsIceServers) {
        NSString *password = [jsIceServer objectForKey:kTwilioVoiceReactNativeIceServerKeyPassword];
        NSString *username = [jsIceServer objectForKey:kTwilioVoiceReactNativeIceServerKeyUsername];
        NSString *serverUrl = [jsIceServer objectForKey:kTwilioVoiceReactNativeIceServerKeyServerUrl];

        if (serverUrl != nil && username != nil && password != nil) {
            TVOIceServer *nativeIceServer =
                [[TVOIceServer alloc] initWithURLString:serverUrl
                                               username:username
                                               password:password];
            [nativeIceServers addObject:nativeIceServer];
        } else if (serverUrl != nil) {
            TVOIceServer *nativeIceServer =
                [[TVOIceServer alloc] initWithURLString:serverUrl];
            [nativeIceServers addObject:nativeIceServer];
        }
    }

    const BOOL hasTransportPolicy =
        [jsIceTransportPolicy isEqualToString:kTwilioVoiceReactNativeIceTransportPolicyValueAll] ||
        [jsIceTransportPolicy isEqualToString:kTwilioVoiceReactNativeIceTransportPolicyValueRelay];

    if (nativeIceServers.count == 0 && !hasTransportPolicy) {
        return nil;
    }

    return [TVOIceOptions optionsWithBlock:^(TVOIceOptionsBuilder *builder) {
        if (nativeIceServers.count > 0) {
            builder.servers = nativeIceServers;
        }
        if ([jsIceTransportPolicy isEqualToString:kTwilioVoiceReactNativeIceTransportPolicyValueAll]) {
            builder.transportPolicy = TVOIceTransportPolicyAll;
        } else if ([jsIceTransportPolicy isEqualToString:kTwilioVoiceReactNativeIceTransportPolicyValueRelay]) {
            builder.transportPolicy = TVOIceTransportPolicyRelay;
        }
    }];
}

@end
