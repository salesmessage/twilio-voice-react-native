package com.twiliovoicereactnative;

import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;

import java.util.Map;
import java.util.Objects;

import android.annotation.SuppressLint;
import android.app.Notification;
import android.app.PendingIntent;
import android.content.ContentResolver;
import android.content.Context;
import android.content.Intent;
import android.graphics.Color;
import android.media.AudioAttributes;
import android.net.Uri;
import android.text.Spannable;
import android.text.SpannableString;
import android.text.style.ForegroundColorSpan;

import androidx.annotation.ColorRes;
import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.StringRes;
import androidx.core.app.NotificationChannelCompat;
import androidx.core.app.NotificationChannelGroupCompat;
import androidx.core.app.NotificationCompat;
import androidx.core.app.NotificationManagerCompat;

import com.twilio.voice.CallInvite;

import static com.twiliovoicereactnative.Constants.VOICE_CHANNEL_DEFAULT_IMPORTANCE;
import static com.twiliovoicereactnative.Constants.VOICE_CHANNEL_HIGH_IMPORTANCE;
import static com.twiliovoicereactnative.Constants.VOICE_CHANNEL_HIGH_IMPORTANCE_WITH_VIBRATION;
import static com.twiliovoicereactnative.Constants.VOICE_CHANNEL_LOW_IMPORTANCE;
import static com.twiliovoicereactnative.VoiceService.constructMessage;

import com.twiliovoicereactnative.CallRecordDatabase.CallRecord;

class NotificationUtility {
  private static final SDKLog logger = new SDKLog(NotificationUtility.class);
  private static final SecureRandom secureRandom = new SecureRandom();
  /** 18 rings of a short buzz and a second of pause. */
  private static final long[] INCOMING_CALL_VIBRATION_PATTERN = buildIncomingCallVibrationPattern();

  private static long[] buildIncomingCallVibrationPattern() {
    final long[] ring = {0, 300, 1000, 50};
    final long[] pattern = new long[ring.length * 18];
    for (int i = 0; i < pattern.length; i++) {
      pattern[i] = ring[i % ring.length];
    }
    return pattern;
  }

  private static class NotificationResource {
    enum Type { INCOMING, OUTGOING, ANSWERED }

    private final Type type;
    private final Context ctx;
    private final CallRecord callRecord;

    public NotificationResource(Context context, Type type, CallRecord callRecord) {
      this.ctx = context;
      this.type = type;
      this.callRecord = callRecord;
    }

    private int getSmallIconId() {
      switch (this.type) {
        case INCOMING:
          return this.getDrawableResourceId("incoming_call_small_icon");
        case OUTGOING:
          return this.getDrawableResourceId("outgoing_call_small_icon");
        default:
          return this.getDrawableResourceId("answered_call_small_icon");
      }
    }

    private String getContentText() {
      switch (this.type) {
        case INCOMING:
          return this.ctx.getString(this.getTextResourceId("incoming_call_caller_name_text"));
        case OUTGOING:
          return this.ctx.getString(this.getTextResourceId("outgoing_call_caller_name_text"));
        default:
          return this.ctx.getString(this.getTextResourceId("answered_call_caller_name_text"));
      }
    }

    public String getName() {
      // CallStyle throws for an empty name. A whitespace-only name, such as a
      // template whose values are all empty, does not throw and shows as blank.
      String name;
      try {
        name = this.resolveName();
      } catch (RuntimeException e) {
        // Fall back so the call still rings. Only the exception class is
        // logged, because the exception message can contain caller data.
        logger.warning("Failed to build the call notification name: " + e.getClass().getName());
        name = "";
      }
      return name.isEmpty()
        ? this.ctx.getString(R.string.unknown_call_recipient)
        : name;
    }

    private String resolveName() {
      if (this.callRecord.getDirection() == CallRecord.Direction.INCOMING) {
        final String template = ConfigurationProperties.getIncomingCallContactHandleTemplate(ctx);
        if (template != null) {
          final String processedTemplate =
            templateDisplayName(template, this.callRecord.getCustomParameters());
          if (!processedTemplate.isEmpty()) {
            return processedTemplate;
          }
        }

        final CallInvite callInvite = this.callRecord.getCallInvite();
        final String from = null != callInvite ? getDisplayName(callInvite) : "";
        return this.getContentText().replace("${from}", from);
      }

      // this.callRecord.Direction == CallRecord.Direction.OUTGOING
      final String notificationDisplayName = this.callRecord.getNotificationDisplayName();
      if (notificationDisplayName != null && !notificationDisplayName.isEmpty()) {
        return notificationDisplayName;
      }

      final String to = this.callRecord.getCallRecipient();
      return this.getContentText().replace("${to}", to);
    }

    @SuppressLint("DiscouragedApi")
    private int getDrawableResourceId(String id) {
      return ctx.getResources().getIdentifier(id, "drawable", ctx.getPackageName());
    }

    @SuppressLint("DiscouragedApi")
    private int getTextResourceId(String id) {
      return ctx.getResources().getIdentifier(id, "string", ctx.getPackageName());
    }

    private static String getDisplayName(@NonNull CallInvite callInvite) {
      final String title = callInvite.getFrom();
      if (title == null) {
        return "";
      }
      if (title.startsWith("client:")) {
        return title.replaceFirst("client:", "");
      }
      return title;
    }

    private static String templateDisplayName(final String template, final Map<String, String> twimlParams) {
      String processedTemplate = template;

      for (Map.Entry<String, String> e : twimlParams.entrySet()) {
        // The native SDK stores null for an empty value, and replace() throws on null.
        final String paramValue = e.getValue();
        processedTemplate = processedTemplate.replace(
          "${" + e.getKey() + "}",
          null != paramValue ? paramValue : "");
      }

      return processedTemplate;
    }
  }

  public static int createNotificationIdentifier() {
    return (secureRandom.nextInt() & 0x7FFFFFFF) + 1; // prevent 0 as an id
  }

  public static Notification createIncomingCallNotification(@NonNull Context context,
                                                            @NonNull final CallRecord callRecord,
                                                            @NonNull final String channelImportance) {
    final NotificationResource notificationResource = new NotificationResource(
      context,
      NotificationResource.Type.INCOMING,
      callRecord);

    Intent foregroundIntent = constructMessage(
      context,
      Constants.ACTION_FOREGROUND_AND_DEPRIORITIZE_INCOMING_CALL_NOTIFICATION,
      Objects.requireNonNull(VoiceApplicationProxy.getMainActivityClass()),
      callRecord.getUuid());
    PendingIntent piForegroundIntent = constructPendingIntentForActivity(
      context, callRecord, foregroundIntent);

    // Carry the id so the service can still dismiss the notification after the call record is
    // evicted (for example, after process death); otherwise the accept/reject button lingers forever.
    Intent rejectIntent = constructMessage(
      context,
      Constants.ACTION_REJECT_CALL,
      VoiceService.class,
      callRecord.getUuid());
    rejectIntent.putExtra(Constants.MSG_KEY_NOTIFICATION_ID, callRecord.getNotificationId());
    PendingIntent piRejectIntent = constructPendingIntentForService(
      context, callRecord, rejectIntent);

    // Accept targets the main activity, not VoiceService: it must foreground the in-call UI (a
    // service cannot launch activities on Android 12+). VoiceActivityProxy forwards it to the
    // service, extra intact.
    Intent acceptIntent = constructMessage(
      context,
      Constants.ACTION_ACCEPT_CALL,
      Objects.requireNonNull(VoiceApplicationProxy.getMainActivityClass()),
      callRecord.getUuid());
    acceptIntent.putExtra(Constants.MSG_KEY_NOTIFICATION_ID, callRecord.getNotificationId());
    PendingIntent piAcceptIntent = constructPendingIntentForActivity(
      context, callRecord, acceptIntent);

    // SMR-5880: a plain notification with Decline / Answer actions instead of CallStyle, with the
    // caller's name from the CallerName parameter and the app's call icon.
    NotificationCompat.Action answerAction = new NotificationCompat.Action.Builder(
      android.R.drawable.ic_menu_call,
      getActionText(context, R.string.answer, R.color.colorGreen),
      piAcceptIntent
    ).build();

    NotificationCompat.Action rejectAction = new NotificationCompat.Action.Builder(
      android.R.drawable.ic_menu_delete,
      getActionText(context, R.string.decline, R.color.colorRed),
      piRejectIntent
    ).build();

    return constructNotificationBuilder(context, channelImportance)
      .setSmallIcon(R.drawable.ic_call_white_24dp)
      .setContentTitle("Incoming call")
      .setContentText(getCallerName(callRecord, notificationResource) + " is calling")
      .setAutoCancel(true)
      .addAction(rejectAction)
      .addAction(answerAction)
      .setFullScreenIntent(piForegroundIntent, true)
      .setPriority(NotificationCompat.PRIORITY_HIGH)
      .setCategory(Notification.CATEGORY_CALL)
      .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
      .setContentIntent(piForegroundIntent)
      .build();
  }

  public static Notification createCallAnsweredNotificationWithLowImportance(@NonNull Context context,
                                                                             @NonNull final CallRecord callRecord) {
    Intent foregroundIntent = constructMessage(
      context,
      Constants.ACTION_PUSH_APP_TO_FOREGROUND,
      Objects.requireNonNull(VoiceApplicationProxy.getMainActivityClass()),
      callRecord.getUuid());
    PendingIntent piForegroundIntent = constructPendingIntentForActivity(
      context, callRecord, foregroundIntent);

    Intent endCallIntent = constructMessage(
      context,
      Constants.ACTION_CALL_DISCONNECT,
      VoiceService.class,
      callRecord.getUuid());
    PendingIntent piEndCallIntent = constructPendingIntentForService(
      context, callRecord, endCallIntent);

    return createActiveCallNotification(context, piForegroundIntent, piEndCallIntent);
  }

  public static Notification createOutgoingCallNotificationWithLowImportance(@NonNull Context context,
                                                                             @NonNull final CallRecord callRecord) {
    Intent foregroundIntent = constructMessage(
      context,
      Constants.ACTION_PUSH_APP_TO_FOREGROUND,
      Objects.requireNonNull(VoiceApplicationProxy.getMainActivityClass()),
      callRecord.getUuid());
    PendingIntent piForegroundIntent = constructPendingIntentForActivity(
      context, callRecord, foregroundIntent);

    Intent endCallIntent = constructMessage(
      context,
      Constants.ACTION_CALL_DISCONNECT,
      VoiceService.class,
      callRecord.getUuid());
    PendingIntent piEndCallIntent = constructPendingIntentForService(
      context, callRecord, endCallIntent);

    return createActiveCallNotification(context, piForegroundIntent, piEndCallIntent);
  }

  /**
   * SMR-5880: the notification of an answered or outgoing call: "Call in progress" with a Decline
   * action that hangs up, instead of CallStyle.
   */
  private static Notification createActiveCallNotification(@NonNull Context context,
                                                           @NonNull final PendingIntent piForegroundIntent,
                                                           @NonNull final PendingIntent piEndCallIntent) {
    NotificationCompat.Action rejectAction = new NotificationCompat.Action.Builder(
      android.R.drawable.ic_menu_delete,
      getActionText(context, R.string.decline, R.color.colorRed),
      piEndCallIntent
    ).build();

    return constructNotificationBuilder(context, Constants.VOICE_CHANNEL_LOW_IMPORTANCE)
      .setSmallIcon(R.drawable.ic_call_white_24dp)
      .setCategory(Notification.CATEGORY_CALL)
      .setContentTitle("Call in progress")
      .setContentText("Show call details in the app")
      .setAutoCancel(false)
      .addAction(rejectAction)
      .setFullScreenIntent(piForegroundIntent, true)
      .setPriority(NotificationCompat.PRIORITY_LOW)
      .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
      .setContentIntent(piForegroundIntent)
      .build();
  }

  private static Spannable getActionText(Context context, @StringRes int stringRes, @ColorRes int colorRes) {
    Spannable spannable = new SpannableString(context.getText(stringRes));
    spannable.setSpan(
      new ForegroundColorSpan(context.getColor(colorRes)),
      0,
      spannable.length(),
      0);
    return spannable;
  }

  /**
   * SMR-5880: the caller's name for the incoming call notification. The app's TwiML passes it as
   * CallerName (or displayName), form-encoded; without them, the name 1.8.2 builds (the caller's
   * number, or "Unknown").
   */
  private static String getCallerName(@NonNull final CallRecord callRecord,
                                      @NonNull final NotificationResource notificationResource) {
    final CallInvite callInvite = callRecord.getCallInvite();
    final Map<String, String> customParameters = null != callInvite ? callInvite.getCustomParameters() : null;
    String name = null;
    if (null != customParameters) {
      name = decodeParameter(customParameters.get(Constants.CALLER_NAME));
      if (null == name) {
        name = decodeParameter(customParameters.get(Constants.DISPLAY_NAME));
      }
    }
    return null != name ? name : notificationResource.getName();
  }

  @Nullable
  private static String decodeParameter(@Nullable final String value) {
    if (null == value || value.isEmpty()) {
      return null;
    }
    try {
      final String decoded = URLDecoder.decode(value.replace("+", "%20"), StandardCharsets.UTF_8.name());
      return decoded.trim().isEmpty() ? null : decoded;
    } catch (Exception e) {
      // A malformed escape: show the value as it came. Only the class is logged, as the value is caller data.
      logger.warning("Failed to decode a caller name: " + e.getClass().getName());
      return value;
    }
  }

  public static void createNotificationChannels(@NonNull Context context) {
    NotificationManagerCompat notificationManager = NotificationManagerCompat.from(context);
    notificationManager.createNotificationChannelGroup(
      new NotificationChannelGroupCompat.Builder(Constants.VOICE_CHANNEL_GROUP)
        .setName("Twilio Voice").build());

    for (String channelId:
      new String[]{
        VOICE_CHANNEL_HIGH_IMPORTANCE,
        VOICE_CHANNEL_HIGH_IMPORTANCE_WITH_VIBRATION,
        VOICE_CHANNEL_DEFAULT_IMPORTANCE,
        VOICE_CHANNEL_LOW_IMPORTANCE}) {
      notificationManager.createNotificationChannel(
        createNotificationChannel(context, channelId));
    }
  }

  public static void destroyNotificationChannels(@NonNull Context context) {
    NotificationManagerCompat notificationManager = NotificationManagerCompat.from(context);
    notificationManager.deleteNotificationChannelGroup(Constants.VOICE_CHANNEL_GROUP);
  }

  private static NotificationChannelCompat createNotificationChannel(@NonNull Context context,
                                                                     @NonNull final String voiceChannelId) {
    final int notificationImportance = getChannelImportance(voiceChannelId);
    NotificationChannelCompat.Builder voiceChannelBuilder =
      new NotificationChannelCompat.Builder(voiceChannelId, notificationImportance)
        .setName("Primary Voice Channel")
        .setLightColor(Color.GREEN)
        .setGroup(Constants.VOICE_CHANNEL_GROUP);

    // SMR-5880: the incoming call notification vibrates when the phone is in vibrate mode.
    if (VOICE_CHANNEL_HIGH_IMPORTANCE_WITH_VIBRATION.equals(voiceChannelId)) {
      voiceChannelBuilder.setVibrationPattern(INCOMING_CALL_VIBRATION_PATTERN);
    }

    // low-importance notifications don't have sound
    if (!Constants.VOICE_CHANNEL_LOW_IMPORTANCE.equals(voiceChannelId)) {
      // set audio attributes for channel
      Uri soundUri = provideResourceSilent_wav(context);
      AudioAttributes audioAttributes = new AudioAttributes.Builder()
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
        .setUsage(AudioAttributes.USAGE_NOTIFICATION)
        .build();
      voiceChannelBuilder.setSound(soundUri, audioAttributes);
    }
    return voiceChannelBuilder.build();
  }

  private static int getChannelImportance(@NonNull final String voiceChannel) {
    final Map<String, Integer> importanceMapping = Map.of(
      Constants.VOICE_CHANNEL_HIGH_IMPORTANCE, NotificationManagerCompat.IMPORTANCE_HIGH,
      Constants.VOICE_CHANNEL_HIGH_IMPORTANCE_WITH_VIBRATION, NotificationManagerCompat.IMPORTANCE_HIGH,
      Constants.VOICE_CHANNEL_DEFAULT_IMPORTANCE, NotificationManagerCompat.IMPORTANCE_DEFAULT,
      Constants.VOICE_CHANNEL_LOW_IMPORTANCE, NotificationManagerCompat.IMPORTANCE_LOW);
    return Objects.requireNonNull(importanceMapping.get(voiceChannel));
  }

  private static String getChannel(@NonNull Context context, @NonNull final String voiceChannelId) {
    // construct channel if it has not been created
    NotificationManagerCompat notificationManager = NotificationManagerCompat.from(context);

    if (null == notificationManager.getNotificationChannel(voiceChannelId)) {
      createNotificationChannels(context);
    }
    return voiceChannelId;
  }

  /**
   * The request code that gives a call's notification actions their own PendingIntent identity.
   *
   * Android identifies a PendingIntent by its request code plus {@link Intent#filterEquals}, which
   * compares action, data, type, component and categories but not extras. The call uuid travels
   * only as an extra, so with a shared request code every call's "accept" resolved to one
   * PendingIntent, and FLAG_UPDATE_CURRENT rewrote the extras of notifications already posted for
   * other calls. A button then acted on whichever call was notified last, not the call its
   * notification displayed.
   *
   * The notification id is unique per call record, so two calls' PendingIntents can only coincide
   * when their notifications would replace each other anyway. Within one call the actions differ,
   * which keeps its accept, reject, hang-up and content intents apart. The uuid covers the case
   * where no notification id has been assigned.
   */
  static int getPendingIntentRequestCode(@NonNull final CallRecord callRecord) {
    final int notificationId = callRecord.getNotificationId();
    return (CallRecord.INVALID_NOTIFICATION_ID != notificationId)
      ? notificationId
      : Objects.requireNonNull(callRecord.getUuid()).hashCode();
  }

  private static PendingIntent constructPendingIntentForActivity(@NonNull Context context,
                                                                 @NonNull final CallRecord callRecord,
                                                                 @NonNull final Intent intent) {
    return PendingIntent.getActivity(
      context.getApplicationContext(),
      getPendingIntentRequestCode(callRecord),
      intent,
      PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
  }

  private static PendingIntent constructPendingIntentForService(@NonNull Context context,
                                                                @NonNull final CallRecord callRecord,
                                                                @NonNull final Intent intent) {
    return PendingIntent.getService(
      context.getApplicationContext(),
      getPendingIntentRequestCode(callRecord),
      intent,
      PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
  }

  private static NotificationCompat.Builder constructNotificationBuilder(
    @NonNull Context context,
    @NonNull final String channelImportance) {
    return new NotificationCompat.Builder(context,
        getChannel(context.getApplicationContext(),
          channelImportance));
  }

  static Uri provideResourceSilent_wav(@NonNull Context context) {
    return provideResource(context, R.raw.silent);
  }

  private static Uri provideResource(@NonNull Context context, int id) {
    return (new Uri.Builder()
      .scheme(ContentResolver.SCHEME_ANDROID_RESOURCE)
      .authority(context.getResources().getResourcePackageName(id))
      .appendPath(String.valueOf(id))
    ).build();
  }
}
