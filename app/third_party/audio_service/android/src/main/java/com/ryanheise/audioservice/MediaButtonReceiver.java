package com.ryanheise.audioservice;

import android.content.Context;
import android.content.Intent;
import android.view.KeyEvent;

public class MediaButtonReceiver extends androidx.media.session.MediaButtonReceiver {
    public static final String ACTION_NOTIFICATION_DELETE = "com.ryanheise.audioservice.intent.action.ACTION_NOTIFICATION_DELETE";

    @Override
    public void onReceive(Context context, Intent intent) {
        if (intent != null
                && ACTION_NOTIFICATION_DELETE.equals(intent.getAction())
                && AudioService.instance != null) {
            AudioService.instance.handleDeleteNotification();
            return;
        }
        if (!hasKeyEvent(intent)) return;
        // Закрыт человеком: наушники при переподключении шлют «Играть» и поднимали плеер в фоне
        if (AudioService.instance == null && isClosed(context)) return;
        super.onReceive(context, intent);
    }

    /// Ставит «Закрыть плеер», снимают окно и виджет (MainActivity.setClosed в приложении).
    static boolean isClosed(Context context) {
        return context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean(CLOSED, false);
    }

    private static final String PREFS = "pereliv.media_button";
    private static final String CLOSED = "closed";

    /// Ресивер открыт наружу: extra чужого приложения не того типа ронял процесс.
    static boolean hasKeyEvent(Intent intent) {
        if (intent == null) return false;
        try {
            return intent.getParcelableExtra(Intent.EXTRA_KEY_EVENT) instanceof KeyEvent;
        } catch (RuntimeException e) {
            return false;
        }
    }
}
