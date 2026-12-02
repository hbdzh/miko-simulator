// SPDX-License-Identifier: Apache-2.0
// Notification listener adapted from Avo guest/clipboard Notifications and AppInfo (Apache-2.0).
package miko.guest;

import android.app.Notification;
import android.app.ActivityOptions;
import android.app.RemoteInput;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.IOException;
import java.io.InputStreamReader;
import java.lang.reflect.Constructor;
import java.lang.reflect.Field;
import java.nio.charset.StandardCharsets;
import org.json.JSONObject;
import org.json.JSONArray;

final class SystemBridge {
    static final class Listener extends NotificationListenerService {
        private final BufferedWriter output;
        private final Context context;

        Listener(Context context, BufferedWriter output) { this.context = context; this.output = output; }
        Context context() { return context; }

        private static String text(CharSequence value) {
            return value == null ? "" : value.subSequence(0, Math.min(value.length(), 1024)).toString();
        }

        @Override public void onNotificationPosted(StatusBarNotification item) {
            Notification notification = item.getNotification();
            if (item.isOngoing() || (notification.flags & Notification.FLAG_GROUP_SUMMARY) != 0) return;
            try {
                String title = text(notification.extras.getCharSequence(Notification.EXTRA_TITLE));
                String body = text(notification.extras.getCharSequence(Notification.EXTRA_BIG_TEXT));
                if (body.isEmpty()) body = text(notification.extras.getCharSequence(Notification.EXTRA_TEXT));
                if (title.isEmpty() && body.isEmpty()) return;
                JSONObject value = new JSONObject()
                        .put("key", item.getKey())
                        .put("package", item.getPackageName())
                        .put("title", title)
                        .put("body", body);
                JSONArray actions = new JSONArray();
                Notification.Action[] available = notification.actions;
                for (int index = 0; available != null && index < available.length; index++) {
                    Notification.Action action = available[index];
                    if (action == null || action.title == null || action.actionIntent == null) continue;
                    RemoteInput reply = freeForm(action);
                    actions.put(new JSONObject().put("index", index).put("title", text(action.title))
                            .put("reply", reply != null).put("hint", reply == null ? "" : text(reply.getLabel())));
                }
                value.put("actions", actions);
                GuestHelper.send(output, "notification " + GuestHelper.encode(value.toString()));
            } catch (Exception ignored) {
                // The socket may have closed while Android posted the notification.
            }
        }

        @Override public void onNotificationRemoved(StatusBarNotification item) {
            try {
                GuestHelper.send(output, "notification_removed " + GuestHelper.encode(item.getKey()));
            } catch (IOException ignored) {}
        }

        void close() throws Exception {
            NotificationListenerService.class.getMethod("unregisterAsSystemService").invoke(this);
        }

        void perform(String key, int index, String text) throws Exception {
            StatusBarNotification[] found = getActiveNotifications(new String[]{key});
            if (found == null || found.length == 0) throw new IllegalStateException("notification is gone");
            Notification.Action[] actions = found[0].getNotification().actions;
            if (actions == null || index < 0 || index >= actions.length || actions[index] == null || actions[index].actionIntent == null)
                throw new IllegalArgumentException("notification action is gone");
            Notification.Action action = actions[index];
            Intent intent = new Intent();
            RemoteInput[] inputs = action.getRemoteInputs();
            if (text != null && inputs != null) {
                Bundle results = new Bundle();
                for (RemoteInput input : inputs) if (input.getAllowFreeFormInput()) results.putCharSequence(input.getResultKey(), text);
                RemoteInput.addResultsToIntent(inputs, intent, results);
                RemoteInput.setResultsSource(intent, RemoteInput.SOURCE_FREE_FORM_INPUT);
            }
            Bundle options = Build.VERSION.SDK_INT >= 34 ? ActivityOptions.makeBasic()
                    .setPendingIntentBackgroundActivityStartMode(ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED).toBundle() : null;
            action.actionIntent.send(context, 0, intent, null, null, null, options);
        }
    }

    private static RemoteInput freeForm(Notification.Action action) {
        RemoteInput[] inputs = action.getRemoteInputs();
        if (inputs != null) for (RemoteInput input : inputs) if (input.getAllowFreeFormInput()) return input;
        return null;
    }

    static Context systemContext() throws Exception {
        Class<?> activityThread = Class.forName("android.app.ActivityThread");
        Object thread;
        try {
            Constructor<?> constructor = activityThread.getDeclaredConstructor();
            constructor.setAccessible(true);
            thread = constructor.newInstance();
            Field current = activityThread.getDeclaredField("sCurrentActivityThread");
            current.setAccessible(true);
            current.set(null, thread);
            Field system = activityThread.getDeclaredField("mSystemThread");
            system.setAccessible(true);
            system.setBoolean(thread, true);
        } catch (ReflectiveOperationException error) {
            thread = activityThread.getMethod("systemMain").invoke(null);
        }
        return (Context) activityThread.getMethod("getSystemContext").invoke(thread);
    }

    static Listener listen(BufferedWriter output) throws Exception {
        Context context = systemContext();
        Listener listener = new Listener(context, output);
        NotificationListenerService.class.getMethod(
                "registerAsSystemService", Context.class, ComponentName.class, int.class)
                .invoke(listener, context, new ComponentName(context.getPackageName(), Listener.class.getName()), 0);
        return listener;
    }

    static Process watchLinks(int uid, BufferedWriter output) throws IOException {
        Process logcat = new ProcessBuilder("logcat", "--uid=" + uid,
                "-T", "1", "-v", "raw", "-s", "MikoLinks:I").redirectErrorStream(true).start();
        long started = System.currentTimeMillis();
        Thread watcher = new Thread(() -> {
            try (BufferedReader reader = new BufferedReader(new InputStreamReader(logcat.getInputStream(), StandardCharsets.UTF_8))) {
                for (String line; (line = reader.readLine()) != null;) {
                    int space = line.indexOf(' ');
                    if (space < 1 || line.length() > 3200) continue;
                    try {
                        if (Long.parseLong(line.substring(0, space)) >= started) {
                            GuestHelper.send(output, "link " + line.substring(space + 1));
                        }
                    } catch (NumberFormatException ignored) {}
                }
            } catch (IOException ignored) {} finally {
                logcat.destroy();
            }
        }, "miko-links");
        watcher.setDaemon(true);
        watcher.start();
        return logcat;
    }
}
