// SPDX-License-Identifier: Apache-2.0
// Clipboard operations adapted from Avo guest/clipboard (Apache-2.0).
// System locale updates adapted from Avo guest/macstate (Apache-2.0).
package miko.guest;

import android.app.UiAutomation;
import android.accessibilityservice.AccessibilityServiceInfo;
import android.content.ClipData;
import android.content.res.Configuration;
import android.graphics.Rect;
import android.graphics.Point;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.LocaleList;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.system.Os;
import android.system.OsConstants;
import android.system.VmSocketAddress;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import android.view.InputEvent;
import android.view.Display;
import android.view.KeyEvent;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.Objects;
import java.util.concurrent.FutureTask;
import org.json.JSONArray;
import org.json.JSONObject;

/** Resident clipboard and UI automation for the default Android display. */
public final class GuestHelper {
    private static final java.util.Map<Long, Long> keyDownTimes = new java.util.HashMap<>();
    private static final int PORT = 6010;
    private static final int MAX_CLIPBOARD_BYTES = 256 * 1024;
    private static final int MAX_TREE_NODES = 5000;
    private final Object clipboard;
    private final Method getClip;
    private final Method setClip;
    private String lastClip;
    private static native int acceptHost(int listener);

    private GuestHelper() throws Exception {
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                .getMethod("getService", String.class).invoke(null, "clipboard");
        clipboard = Class.forName("android.content.IClipboard$Stub")
                .getMethod("asInterface", IBinder.class).invoke(null, binder);
        Class<?> api = Class.forName("android.content.IClipboard");
        getClip = method(api, "getPrimaryClip");
        setClip = method(api, "setPrimaryClip");
    }

    private static Method method(Class<?> api, String name) throws NoSuchMethodException {
        for (Method method : api.getMethods()) {
            if (method.getName().equals(name)) return method;
        }
        throw new NoSuchMethodException(name);
    }

    private static Object[] clipboardArgs(Method method, ClipData clip) {
        Class<?>[] types = method.getParameterTypes();
        Object[] args = new Object[types.length];
        int index = 0;
        if (clip != null) args[index++] = clip;
        args[index++] = "com.android.shell";
        for (; index < types.length; index++) {
            if (types[index] == int.class) args[index] = 0;
        }
        return args;
    }

    private String readClip() throws Exception {
        ClipData clip = (ClipData) getClip.invoke(clipboard, clipboardArgs(getClip, null));
        if (clip == null || clip.getItemCount() == 0) return null;
        CharSequence text = clip.getItemAt(0).getText();
        return text == null ? null : text.toString();
    }

    private synchronized void watchClip(BufferedWriter output) throws Exception {
        String text = readClip();
        if (Objects.equals(text, lastClip)) return;
        lastClip = text;
        if (text == null) {
            send(output, "clip");
        } else if (text.getBytes(StandardCharsets.UTF_8).length <= MAX_CLIPBOARD_BYTES) {
            send(output, "clip " + encode(text));
        }
    }

    private synchronized void writeClip(String encoded) throws Exception {
        byte[] bytes = Base64.getDecoder().decode(encoded);
        if (bytes.length > MAX_CLIPBOARD_BYTES) throw new IOException("clipboard too large");
        String text = new String(bytes, StandardCharsets.UTF_8);
        setClip.invoke(clipboard, clipboardArgs(setClip, ClipData.newPlainText("miko", text)));
        lastClip = text;
    }

    static String encode(String value) {
        return Base64.getEncoder().encodeToString(value.getBytes(StandardCharsets.UTF_8));
    }

    static void send(BufferedWriter output, String line) throws IOException {
        synchronized (output) {
            output.write(line);
            output.newLine();
            output.flush();
        }
    }

    private void serve(FileDescriptor fd, int linksUid) throws Exception {
        BufferedReader input = new BufferedReader(new InputStreamReader(new FileInputStream(fd), StandardCharsets.UTF_8));
        BufferedWriter output = new BufferedWriter(new OutputStreamWriter(new FileOutputStream(fd), StandardCharsets.UTF_8));
        lastClip = readClip();
        send(output, "ready 1");
        Thread watcher = new Thread(() -> {
            try {
                while (true) {
                    Thread.sleep(250);
                    watchClip(output);
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } catch (Exception error) {
                System.err.println("Clipboard watch: " + error);
            }
        }, "miko-clipboard");
        watcher.setDaemon(true);
        watcher.start();
        SystemBridge.Listener notifications = null;
        MediaBridge media = null;
        Thread packages = new Thread(() -> {
            try {
                String previous = command("pm", "list", "packages", "-3", "-f");
                while (!Thread.currentThread().isInterrupted()) {
                    Thread.sleep(5000);
                    String current = command("pm", "list", "packages", "-3", "-f");
                    if (!current.equals(previous)) {
                        previous = current;
                        send(output, "packages_changed");
                    }
                }
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            } catch (Exception error) {
                System.err.println("Package watch: " + error);
            }
        }, "miko-packages");
        packages.setDaemon(true);
        packages.start();
        Process links = null;
        try {
            try {
                FutureTask<SystemBridge.Listener> register = new FutureTask<>(() -> SystemBridge.listen(output));
                new Handler(Looper.getMainLooper()).post(register);
                notifications = register.get();
            } catch (Exception error) {
                System.err.println("Notification listener: " + error);
            }
            try {
                final android.content.Context context = notifications == null ? SystemBridge.systemContext() : notifications.context();
                FutureTask<MediaBridge> register = new FutureTask<>(() -> new MediaBridge(context, output));
                new Handler(Looper.getMainLooper()).post(register);
                media = register.get();
            } catch (Exception error) {
                System.err.println("Media listener: " + error);
            }
            if (linksUid >= 0) {
                try {
                    links = SystemBridge.watchLinks(linksUid, output);
                } catch (IOException error) {
                    System.err.println("Link listener: " + error);
                }
            }
            for (String line; (line = input.readLine()) != null;) {
                String response;
                try {
                    if (line.equals("get")) {
                        String text = readClip();
                        if (text != null && text.getBytes(StandardCharsets.UTF_8).length > MAX_CLIPBOARD_BYTES) {
                            throw new IOException("clipboard too large");
                        }
                        response = text == null ? "ok" : "ok " + encode(text);
                    } else if (line.startsWith("set ")) {
                        writeClip(line.substring(4));
                        response = "ok";
                    } else if (line.startsWith("text ")) {
                        writeClip(line.substring(5));
                        injectKey(KeyEvent.KEYCODE_V, KeyEvent.META_CTRL_ON);
                        response = "ok";
                    } else if (line.startsWith("sms ")) {
                        JSONObject sms = new JSONObject(new String(Base64.getDecoder().decode(line.substring(4)), StandardCharsets.UTF_8));
                        SmsBridge.inject(sms.getString("from"), sms.getString("text"));
                        response = "ok";
                    } else if (line.startsWith("notification_action ")) {
                        if (notifications == null) throw new IOException("notification listener is unavailable");
                        JSONObject action = new JSONObject(new String(Base64.getDecoder().decode(line.substring(20)), StandardCharsets.UTF_8));
                        notifications.perform(action.getString("key"), action.getInt("index"), action.isNull("text") ? null : action.optString("text", null));
                        response = "ok";
                    } else if (line.startsWith("media_action ")) {
                        if (media == null) throw new IOException("media listener is unavailable");
                        JSONObject action = new JSONObject(new String(Base64.getDecoder().decode(line.substring(13)), StandardCharsets.UTF_8));
                        media.perform(action.getString("command"), action.optLong("position_ms", 0));
                        response = "ok";
                    } else if (line.equals("ui")) {
                        response = "ok " + encode(uiTree().toString());
                    } else if (line.equals("size")) {
                        Point size = displaySize();
                        response = "ok " + encode(size.x + "x" + size.y);
                    } else if (line.startsWith("env ")) {
                        applyEnvironment(new String(Base64.getDecoder().decode(line.substring(4)), StandardCharsets.UTF_8));
                        response = "ok";
                    } else if (line.equals("recents")) {
                        // The stock Avo keyboard cannot advertise KEY_APPSELECT (580).
                        injectKey(KeyEvent.KEYCODE_APP_SWITCH, 0);
                        response = "ok";
                    } else if (line.startsWith("display_key ")) {
                        String[] parts = line.split(" ");
                        int display = Integer.parseInt(parts[1]);
                        int key = Integer.parseInt(parts[2]);
                        boolean down = Boolean.parseBoolean(parts[3]);
                        int meta = Integer.parseInt(parts[4]);
                        Class<?> api = Class.forName("android.hardware.input.InputManagerGlobal");
                        Object manager = api.getMethod("getInstance").invoke(null);
                        long now = SystemClock.uptimeMillis();
                        long identity = ((long) display << 32) | (key & 0xffffffffL);
                        long start = down ? keyDownTimes.computeIfAbsent(identity, ignored -> now) : keyDownTimes.getOrDefault(identity, now);
                        KeyEvent event = new KeyEvent(start, now, down ? KeyEvent.ACTION_DOWN : KeyEvent.ACTION_UP, key, 0, meta);
                        InputEvent.class.getMethod("setDisplayId", int.class).invoke(event, display);
                        boolean accepted = (boolean) api.getMethod("injectInputEvent", InputEvent.class, int.class).invoke(manager, event, 2);
                        if (!accepted) throw new IOException("Android rejected the injected key");
                        if (!down) keyDownTimes.remove(identity);
                        response = "ok";
                    } else {
                        throw new IOException("unknown guest command");
                    }
                } catch (Exception error) {
                    Throwable cause = error.getCause() == null ? error : error.getCause();
                    response = "error " + encode(cause.toString());
                }
                send(output, response);
            }
        } finally {
            watcher.interrupt();
            if (links != null) links.destroy();
            packages.interrupt();
            if (media != null) media.close();
            if (notifications != null) notifications.close();
        }
    }

    private static void applyEnvironment(String payload) throws Exception {
        String[] state = payload.split("\\n", -1);
        if (state.length != 3 || !state[0].matches("[A-Za-z0-9_+/\\-]*")
                || !state[1].matches("[A-Za-z0-9,\\-]*")
                || !state[2].matches("yes|no")) {
            throw new IOException("invalid Mac environment");
        }
        command("cmd", "uimode", "night", state[2]);
        if (!state[0].isEmpty() && !command("getprop", "persist.sys.timezone").equals(state[0])) {
            command("su", "0", "cmd", "time_zone_detector", "set_auto_detection_enabled", "false");
            command("su", "0", "cmd", "time_zone_detector", "suggest_manual_time_zone", "--zone_id", state[0]);
            if (!command("getprop", "persist.sys.timezone").equals(state[0])) {
                throw new IOException("Android did not apply time zone " + state[0]);
            }
        }
        if (!state[1].isEmpty()) {
            IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                    .getMethod("getService", String.class).invoke(null, "activity");
            Class<?> api = Class.forName("android.app.IActivityManager");
            Object activity = Class.forName("android.app.IActivityManager$Stub")
                    .getMethod("asInterface", IBinder.class).invoke(null, binder);
            LocaleList locales = LocaleList.forLanguageTags(state[1]);
            Configuration current = (Configuration) api.getMethod("getConfiguration").invoke(activity);
            if (!current.getLocales().equals(locales)) {
                Configuration config = new Configuration();
                config.setLocales(locales);
                Configuration.class.getField("userSetLocale").setBoolean(config, true);
                api.getMethod("updatePersistentConfigurationWithAttribution",
                        Configuration.class, String.class, String.class)
                        .invoke(activity, config, "com.android.shell", null);
            }
        }
    }

    private static String command(String... args) throws Exception {
        Process child = new ProcessBuilder(args).redirectErrorStream(true).start();
        StringBuilder output = new StringBuilder();
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(child.getInputStream(), StandardCharsets.UTF_8))) {
            for (String line; (line = reader.readLine()) != null;) output.append(line).append('\n');
        }
        String result = output.toString().trim();
        if (child.waitFor() != 0) throw new IOException(String.join(" ", args) + ": " + result);
        return result;
    }

    private static void injectKey(int key, int modifiers) throws Exception {
        Class<?> api = Class.forName("android.hardware.input.InputManagerGlobal");
        Object input = api.getMethod("getInstance").invoke(null);
        Method inject = api.getMethod("injectInputEvent", InputEvent.class, int.class);
        // WAIT_FOR_FINISH keeps the clipboard payload stable until the paste is handled.
        final int waitForFinish = 2;
        long now = SystemClock.uptimeMillis();
        boolean down = (boolean) inject.invoke(input,
                new KeyEvent(now, now, KeyEvent.ACTION_DOWN, key, 0, modifiers), waitForFinish);
        boolean up = (boolean) inject.invoke(input,
                new KeyEvent(now, SystemClock.uptimeMillis(), KeyEvent.ACTION_UP, key, 0, modifiers), waitForFinish);
        if (!down || !up) throw new IOException("Android rejected the injected key");
    }

    private static Point displaySize() throws Exception {
        Class<?> global = Class.forName("android.hardware.display.DisplayManagerGlobal");
        Object manager = global.getMethod("getInstance").invoke(null);
        Display display = (Display) global.getMethod("getRealDisplay", int.class).invoke(manager, Display.DEFAULT_DISPLAY);
        Point size = new Point();
        display.getRealSize(size);
        return size;
    }

    private static JSONObject uiTree() throws Exception {
        HandlerThread thread = new HandlerThread("miko-ui");
        thread.start();
        try {
            Class<?> connectionType = Class.forName("android.app.IUiAutomationConnection");
            Object connection = Class.forName("android.app.UiAutomationConnection").getConstructor().newInstance();
            UiAutomation automation = UiAutomation.class.getConstructor(Looper.class, connectionType)
                    .newInstance(thread.getLooper(), connection);
            UiAutomation.class.getMethod("connect", int.class)
                    .invoke(automation, UiAutomation.FLAG_DONT_SUPPRESS_ACCESSIBILITY_SERVICES);
            try {
                AccessibilityServiceInfo service = automation.getServiceInfo();
                service.flags |= AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
                        | AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS;
                automation.setServiceInfo(service);
                AccessibilityNodeInfo root = activeRoot(automation);
                if (root == null) throw new IOException("no active Android window");
                Rect windowBounds = new Rect();
                root.getBoundsInScreen(windowBounds);
                Point size = displaySize();
                return new JSONObject()
                        .put("format", "json")
                        .put("screen", new JSONObject().put("width", size.x).put("height", size.y))
                        .put("tree", node(root, windowBounds, 0, new int[]{MAX_TREE_NODES}));
            } finally {
                UiAutomation.class.getMethod("disconnect").invoke(automation);
            }
        } finally {
            thread.quitSafely();
        }
    }

    private static AccessibilityNodeInfo activeRoot(UiAutomation automation) throws InterruptedException {
        // Android may still be publishing its interactive windows after connect.
        for (int attempt = 0; attempt < 4; attempt++) {
            AccessibilityNodeInfo root = automation.getRootInActiveWindow();
            if (root != null) return root;
            for (AccessibilityWindowInfo window : automation.getWindows()) {
                if (window.isActive() || window.isFocused()) {
                    root = window.getRoot();
                    if (root != null) return root;
                }
            }
            Thread.sleep(20);
        }
        return null;
    }

    private static JSONObject node(AccessibilityNodeInfo info, Rect windowBounds, int depth, int[] remaining) throws Exception {
        try {
            remaining[0]--;
            Rect bounds = new Rect();
            info.getBoundsInScreen(bounds);
            boolean visible = info.isVisibleToUser() && bounds.intersect(windowBounds);
            JSONObject value = new JSONObject()
                    .put("text", Objects.toString(info.getText(), ""))
                    .put("resource-id", Objects.toString(info.getViewIdResourceName(), ""))
                    .put("content-desc", Objects.toString(info.getContentDescription(), ""))
                    .put("class", Objects.toString(info.getClassName(), ""))
                    .put("package", Objects.toString(info.getPackageName(), ""))
                    .put("bounds", bounds.toShortString())
                    .put("clickable", info.isClickable())
                    .put("enabled", info.isEnabled())
                    .put("focused", info.isFocused())
                    .put("scrollable", info.isScrollable())
                    .put("visible", visible);
            JSONArray children = new JSONArray();
            for (int index = 0; depth < 48 && remaining[0] > 0 && index < info.getChildCount(); index++) {
                AccessibilityNodeInfo child = info.getChild(index);
                if (child != null) children.put(node(child, windowBounds, depth + 1, remaining));
            }
            return value.put("children", children);
        } finally {
            info.recycle();
        }
    }

    public static void main(String[] args) {
        Looper.prepareMainLooper();
        if (args.length > 0 && args[0].equals("apps")) {
            AppMetadata.print(args);
            return;
        }
        int linksUid = args.length == 0 ? -1 : Integer.parseInt(args[0]);
        new Thread(() -> run(linksUid), "miko-vsock").start();
        Looper.loop();
    }

    private static void run(int linksUid) {
        try {
            GuestHelper helper = new GuestHelper();
            // Same AF_VSOCK listen/accept transport as Avo's Bridge Agent.
            FileDescriptor listener = Os.socket(OsConstants.AF_VSOCK,
                    OsConstants.SOCK_STREAM | OsConstants.SOCK_CLOEXEC, 0);
            Os.bind(listener, new VmSocketAddress(PORT, OsConstants.VMADDR_CID_ANY));
            Os.listen(listener, 1);
            Thread bootstrap = new Thread(() -> {
                try {
                    while (System.in.read() != -1) {}
                } catch (IOException ignored) {}
                System.exit(0);
            }, "miko-helper-lifetime");
            bootstrap.setDaemon(true);
            bootstrap.start();
            System.load("/data/local/tmp/miko-guest-vsock.so");
            try (ParcelFileDescriptor server = ParcelFileDescriptor.dup(listener)) {
                int accepted = acceptHost(server.getFd());
                if (accepted < 0) throw new IOException("vsock accept failed: errno " + -accepted);
                try (ParcelFileDescriptor socket = ParcelFileDescriptor.adoptFd(accepted)) {
                    helper.serve(socket.getFileDescriptor(), linksUid);
                }
            }
            Os.close(listener);
            System.exit(0);
        } catch (Throwable error) {
            error.printStackTrace(System.err);
            System.exit(1);
        }
    }
}
