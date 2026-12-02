// SPDX-License-Identifier: Apache-2.0
package miko.guest;

import android.content.Context;
import android.hardware.Sensor;
import android.hardware.SensorEvent;
import android.hardware.SensorEventListener;
import android.hardware.SensorManager;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.Looper;
import android.os.SystemClock;
import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.lang.reflect.Method;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.Set;
import java.util.HashSet;
import java.util.concurrent.atomic.AtomicReference;
import org.json.JSONArray;
import org.json.JSONObject;

/** Per-guest sensor replay. Stdin closure restores Android's normal sensor mode. */
public final class SensorInput {
    private static final String[] NAMES = {"acceleration", "gyroscope", "magnetic_field", "temperature", "proximity", "light", "pressure", "humidity"};
    private static final int[] TYPES = {1, 4, 2, 13, 8, 5, 6, 12};
    private static final float[][] DEFAULTS = {{0, 0, 9.8f}, {0, 0, 0}, {0, 5.9f, -48.4f}, {25}, {1}, {1000}, {1013.25f}, {40}};
    private static void mode(String... args) throws Exception {
        String[] cmd = new String[args.length + 2]; cmd[0] = "dumpsys"; cmd[1] = "sensorservice";
        System.arraycopy(args, 0, cmd, 2, args.length);
        Process p = new ProcessBuilder(cmd).redirectErrorStream(true).redirectOutput(new java.io.File("/dev/null")).start();
        if (p.waitFor() != 0) throw new IllegalStateException("sensor service mode failed");
    }
    private static void requireNormalMode() throws Exception {
        Process p = new ProcessBuilder("dumpsys", "sensorservice").redirectErrorStream(true).start();
        boolean normal = false;
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(p.getInputStream()))) {
            for (String line; (line = reader.readLine()) != null;) if (line.equals("Mode : NORMAL")) normal = true;
        }
        if (p.waitFor() != 0 || !normal) throw new IllegalStateException("another sensor replay is active");
    }
    public static void main(String[] args) {
        boolean replay = false;
        try {
            Looper.prepareMainLooper();
            Context ctx = SystemBridge.systemContext();
            SensorManager manager = (SensorManager) ctx.getSystemService(Context.SENSOR_SERVICE);
            Map<String, Sensor> sensors = new LinkedHashMap<>();
            Map<String, float[]> values = new LinkedHashMap<>();
            Set<String> observed = new HashSet<>();
            for (int i = 0; i < NAMES.length; i++) {
                Sensor sensor = manager.getDefaultSensor(TYPES[i]);
                if (sensor != null) { sensors.put(NAMES[i], sensor); values.put(NAMES[i], DEFAULTS[i].clone()); }
            }
            HandlerThread sampler = new HandlerThread("miko-sensor-sample"); sampler.start();
            SensorEventListener listener = new SensorEventListener() {
                public void onAccuracyChanged(Sensor sensor, int accuracy) {}
                public void onSensorChanged(SensorEvent event) {
                    for (Map.Entry<String, Sensor> entry : sensors.entrySet()) if (entry.getValue().getType() == event.sensor.getType()) {
                        synchronized (values) { values.put(entry.getKey(), event.values.clone()); observed.add(entry.getKey()); }
                    }
                }
            };
            for (Sensor sensor : sensors.values()) manager.registerListener(listener, sensor, SensorManager.SENSOR_DELAY_NORMAL, new Handler(sampler.getLooper()));
            Thread.sleep(1500);
            manager.unregisterListener(listener); sampler.quitSafely();
            if (args.length == 2 && args[0].equals("read")) {
                float[] sample = values.get(args[1]);
                if (sample == null) throw new IllegalArgumentException("sensor not present in this image");
                if (!observed.contains(args[1])) throw new IllegalStateException("sensor did not report a reading");
                JSONArray result = new JSONArray(); for (float v : sample) result.put((double) v);
                System.out.println("OK " + new JSONObject().put("values", result)); System.out.flush();
                System.exit(0);
            }
            if (!observed.containsAll(sensors.keySet())) throw new IllegalStateException("could not read all sensors before replay");
            requireNormalMode();
            mode("hal_bypass_replay_data_injection", "android");
            replay = true;
            Method init = SensorManager.class.getMethod("initDataInjection", boolean.class, int.class);
            if (!(boolean) init.invoke(manager, true, 4)) throw new IllegalStateException("this Android sensor service does not support replay injection");
            Method inject = SensorManager.class.getMethod("injectSensorData", Sensor.class, float[].class, int.class, long.class);
            AtomicReference<Throwable> failure = new AtomicReference<>();
            Thread feeder = new Thread(() -> {
                try {
                    while (!Thread.currentThread().isInterrupted()) {
                        synchronized (values) {
                            for (Map.Entry<String, Sensor> entry : sensors.entrySet()) {
                                float[] v = values.get(entry.getKey());
                                if (!(boolean) inject.invoke(manager, entry.getValue(), v, 3, SystemClock.elapsedRealtimeNanos()))
                                    throw new IllegalStateException("sensor injection failed");
                            }
                        }
                        Thread.sleep(20);
                    }
                } catch (InterruptedException ignored) {
                } catch (Exception error) { failure.set(error); }
            }, "miko-sensor-replay");
            feeder.setDaemon(true); feeder.start();
            System.out.println("READY"); System.out.flush();
            BufferedReader input = new BufferedReader(new InputStreamReader(System.in));
            for (String line; (line = input.readLine()) != null;) {
                try {
                    JSONObject request = new JSONObject(line); String op = request.getString("op");
                    if (op.equals("reset")) { System.out.println("OK {}"); System.out.flush(); break; }
                    if (failure.get() != null) throw new IllegalStateException("sensor replay stopped", failure.get());
                    String name = request.getString("sensor");
                    if (!sensors.containsKey(name)) throw new IllegalArgumentException("sensor not present in this image");
                    synchronized (values) {
                        if (op.equals("set")) {
                            JSONArray array = request.getJSONArray("values"); float[] sample = new float[array.length()];
                            for (int i = 0; i < sample.length; i++) sample[i] = (float) array.getDouble(i);
                            values.put(name, sample);
                        }
                        JSONArray result = new JSONArray(); for (float v : values.get(name)) result.put((double) v);
                        System.out.println("OK " + new JSONObject().put("values", result));
                    }
                } catch (Exception error) { System.out.println("ERROR " + error); }
                System.out.flush();
            }
            feeder.interrupt(); init.invoke(manager, false, 4);
        } catch (Throwable error) { System.out.println("ERROR " + error); System.out.flush(); }
        finally { if (replay) try { mode("enable"); } catch (Exception ignored) {} }
        System.exit(0);
    }
}
