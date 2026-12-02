// SPDX-License-Identifier: Apache-2.0
package miko.guest;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.os.Looper;
import java.io.FileInputStream;
import java.lang.reflect.Method;

/** Route a PCM file into this Android guest's recording streams. */
public final class AudioInput {
    public static void main(String[] args) {
        Object policy = null; AudioManager manager = null; Class<?> policyClass = null;
        try {
            Looper.prepareMainLooper(); Context ctx = SystemBridge.systemContext();
            manager = (AudioManager) ctx.getSystemService(Context.AUDIO_SERVICE);
            Class<?> rb = Class.forName("android.media.audiopolicy.AudioMixingRule$Builder");
            Class<?> ruleClass = Class.forName("android.media.audiopolicy.AudioMixingRule");
            Object rules = rb.getConstructor().newInstance();
            Method addRule = rb.getMethod("addRule", AudioAttributes.class, int.class);
            Method preset = AudioAttributes.Builder.class.getMethod("setCapturePreset", int.class);
            for (int source : new int[]{1, 5, 6, 7, 9, 10}) {
                AudioAttributes.Builder ab = new AudioAttributes.Builder(); preset.invoke(ab, source);
                addRule.invoke(rules, ab.build(), 2);
            }
            Object rule = rb.getMethod("build").invoke(rules);
            Class<?> mb = Class.forName("android.media.audiopolicy.AudioMix$Builder");
            Class<?> mixClass = Class.forName("android.media.audiopolicy.AudioMix");
            Object builder = mb.getConstructor(ruleClass).newInstance(rule);
            int rate = Integer.parseInt(args[1]), channels = Integer.parseInt(args[2]);
            int mask = channels == 2 ? AudioFormat.CHANNEL_OUT_STEREO : AudioFormat.CHANNEL_OUT_MONO;
            AudioFormat fmt = new AudioFormat.Builder().setSampleRate(rate).setChannelMask(mask)
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build();
            mb.getMethod("setFormat", AudioFormat.class).invoke(builder, fmt);
            mb.getMethod("setRouteFlags", int.class).invoke(builder, 2);
            Object mix = mb.getMethod("build").invoke(builder);
            Class<?> pb = Class.forName("android.media.audiopolicy.AudioPolicy$Builder");
            policyClass = Class.forName("android.media.audiopolicy.AudioPolicy");
            Object policyBuilder = pb.getConstructor(Context.class).newInstance(ctx);
            pb.getMethod("addMix", mixClass).invoke(policyBuilder, mix);
            policy = pb.getMethod("build").invoke(policyBuilder);
            if ((int) AudioManager.class.getMethod("registerAudioPolicy", policyClass).invoke(manager, policy) != 0)
                throw new IllegalStateException("could not register audio injection");
            AudioTrack track = (AudioTrack) policyClass.getMethod("createAudioTrackSource", mixClass).invoke(policy, mix);
            if (track == null || track.getState() != AudioTrack.STATE_INITIALIZED)
                throw new IllegalStateException("audio injection track unavailable");
            Thread lifetime = new Thread(() -> { try { while (System.in.read() != -1) {} } catch (Exception ignored) {} System.exit(0); }, "miko-audio-lifetime");
            lifetime.setDaemon(true); lifetime.start();
            System.out.println("READY"); System.out.flush();
            track.play(); byte[] data = new byte[8192];
            do {
                try (FileInputStream file = new FileInputStream(args[0])) {
                    for (int n; (n = file.read(data)) != -1;) {
                        for (int offset = 0; offset < n;) {
                            int written = track.write(data, offset, n - offset);
                            if (written <= 0) throw new IllegalStateException("audio injection write failed: " + written);
                            offset += written;
                        }
                    }
                }
            } while (Boolean.parseBoolean(args[3]));
            track.stop(); track.release();
        } catch (Throwable error) { System.out.println("ERROR " + error); System.out.flush(); }
        finally {
            if (manager != null && policy != null && policyClass != null)
                try { AudioManager.class.getMethod("unregisterAudioPolicy", policyClass).invoke(manager, policy); } catch (Exception ignored) {}
        }
        System.exit(0);
    }
}
