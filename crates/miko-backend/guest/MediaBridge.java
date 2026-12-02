// SPDX-License-Identifier: Apache-2.0
// Media session monitoring adapted from Avo guest/clipboard Media (Apache-2.0).
package miko.guest;

import android.content.Context;
import android.graphics.Bitmap;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import java.io.BufferedWriter;
import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import org.json.JSONObject;

final class MediaBridge {
    private final BufferedWriter output;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final MediaSessionManager manager;
    private final List<MediaController> controllers = new ArrayList<>();
    private final MediaSessionManager.OnActiveSessionsChangedListener listener = this::follow;
    private final MediaController.Callback callback = new MediaController.Callback() {
        @Override public void onPlaybackStateChanged(PlaybackState state) { report(); }
        @Override public void onMetadataChanged(MediaMetadata metadata) { report(); }
        @Override public void onSessionDestroyed() { follow(manager.getActiveSessions(null)); }
    };

    MediaBridge(Context context, BufferedWriter output) throws Exception {
        this.output = output;
        Class<?> services = Class.forName("android.media.MediaServiceManager");
        Object registry = services.getConstructor().newInstance();
        for (String name : new String[]{"android.media.MediaFrameworkPlatformInitializer", "android.media.MediaFrameworkInitializer"}) {
            try { Class.forName(name).getMethod("setMediaServiceManager", services).invoke(null, registry); }
            catch (ClassNotFoundException | NoSuchMethodException absent) { }
        }
        manager = context.getSystemService(MediaSessionManager.class);
        manager.addOnActiveSessionsChangedListener(listener, null, handler);
        follow(manager.getActiveSessions(null));
    }

    void close() {
        manager.removeOnActiveSessionsChangedListener(listener);
        for (MediaController controller : controllers) controller.unregisterCallback(callback);
    }

    void perform(String command, long position) throws Exception {
        java.util.concurrent.FutureTask<Void> task = new java.util.concurrent.FutureTask<>(() -> {
            MediaController controller = shown();
            if (controller == null) throw new IllegalStateException("media session is gone");
            MediaController.TransportControls controls = controller.getTransportControls();
            switch (command) {
                case "play": controls.play(); break;
                case "pause": controls.pause(); break;
                case "toggle": if (playing(controller)) controls.pause(); else controls.play(); break;
                case "next": controls.skipToNext(); break;
                case "previous": controls.skipToPrevious(); break;
                case "stop": controls.stop(); break;
                case "seek": controls.seekTo(position); break;
                default: throw new IllegalArgumentException("unknown media command");
            }
            return null;
        });
        handler.post(task);
        task.get();
    }

    private void follow(List<MediaController> active) {
        for (MediaController controller : controllers) controller.unregisterCallback(callback);
        controllers.clear();
        if (active != null) for (MediaController controller : active) {
            controllers.add(controller);
            controller.registerCallback(callback, handler);
        }
        report();
    }

    private static boolean playing(MediaController controller) {
        PlaybackState state = controller.getPlaybackState();
        return state != null && state.getState() == PlaybackState.STATE_PLAYING;
    }

    private MediaController shown() {
        for (MediaController controller : controllers) if (playing(controller)) return controller;
        for (MediaController controller : controllers) {
            MediaMetadata metadata = controller.getMetadata();
            PlaybackState state = controller.getPlaybackState();
            if (metadata != null && metadata.getString(MediaMetadata.METADATA_KEY_TITLE) != null
                    && state != null && state.getState() != PlaybackState.STATE_NONE) return controller;
        }
        return null;
    }

    private void report() {
        try {
            MediaController controller = shown();
            if (controller == null) { GuestHelper.send(output, "media " + GuestHelper.encode("null")); return; }
            MediaMetadata metadata = controller.getMetadata();
            PlaybackState state = controller.getPlaybackState();
            long actions = state == null ? 0 : state.getActions();
            long position = state == null ? 0 : state.getPosition();
            if (playing(controller) && state.getLastPositionUpdateTime() > 0)
                position += (long) ((SystemClock.elapsedRealtime() - state.getLastPositionUpdateTime()) * state.getPlaybackSpeed());
            JSONObject value = new JSONObject().put("package", controller.getPackageName())
                    .put("title", text(metadata, MediaMetadata.METADATA_KEY_TITLE))
                    .put("artist", text(metadata, MediaMetadata.METADATA_KEY_ARTIST))
                    .put("album", text(metadata, MediaMetadata.METADATA_KEY_ALBUM))
                    .put("durationMs", metadata == null ? 0 : metadata.getLong(MediaMetadata.METADATA_KEY_DURATION))
                    .put("positionMs", Math.max(0, position)).put("playing", playing(controller))
                    .put("speed", state == null ? 0 : state.getPlaybackSpeed())
                    .put("next", (actions & PlaybackState.ACTION_SKIP_TO_NEXT) != 0)
                    .put("previous", (actions & PlaybackState.ACTION_SKIP_TO_PREVIOUS) != 0)
                    .put("seek", (actions & PlaybackState.ACTION_SEEK_TO) != 0);
            Bitmap art = metadata == null ? null : metadata.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
            if (art == null && metadata != null) art = metadata.getBitmap(MediaMetadata.METADATA_KEY_ART);
            if (art != null && art.getWidth() > 0 && art.getHeight() > 0) {
                float scale = Math.min(1f, 256f / Math.max(art.getWidth(), art.getHeight()));
                Bitmap scaled = scale < 1 ? Bitmap.createScaledBitmap(art, Math.max(1, Math.round(art.getWidth() * scale)), Math.max(1, Math.round(art.getHeight() * scale)), true) : art;
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                scaled.compress(Bitmap.CompressFormat.JPEG, 80, bytes);
                value.put("artwork", Base64.getEncoder().encodeToString(bytes.toByteArray()));
            }
            GuestHelper.send(output, "media " + GuestHelper.encode(value.toString()));
        } catch (Exception error) { System.err.println("Media report: " + error); }
    }

    private static String text(MediaMetadata metadata, String key) {
        if (metadata == null || metadata.getText(key) == null) return "";
        return metadata.getText(key).toString();
    }
}
