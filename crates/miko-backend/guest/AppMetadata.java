// SPDX-License-Identifier: Apache-2.0
// App label and icon rendering adapted from Avo guest/clipboard AppInfo (Apache-2.0).
package miko.guest;

import android.content.pm.ApplicationInfo;
import android.content.pm.PackageManager;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import java.io.ByteArrayOutputStream;
import java.util.Base64;
import org.json.JSONObject;

final class AppMetadata {
    static void print(String[] args) {
        try {
            // AdaptiveIconDrawable reads resources from the initial Application.
            // Only this short-lived metadata process needs a full system context.
            Class<?> thread = Class.forName("android.app.ActivityThread");
            Object activityThread = thread.getMethod("systemMain").invoke(null);
            android.content.Context context = (android.content.Context)
                    thread.getMethod("getSystemContext").invoke(activityThread);
            PackageManager manager = context.getPackageManager();
            for (int index = 1; index < args.length; index++) {
                String name = args[index];
                try {
                    ApplicationInfo app = manager.getApplicationInfo(name, 0);
                    JSONObject record = new JSONObject().put("package", name)
                            .put("name", app.loadLabel(manager).toString());
                    try {
                        putImage(record, "icon", app.loadIcon(manager), 128, 128);
                        if (app.banner != 0) {
                            putImage(record, "banner", app.loadBanner(manager), 320, 180);
                        }
                    } catch (android.content.res.Resources.NotFoundException error) {
                        System.err.println("App artwork: " + error);
                    }
                    System.out.println(record.toString());
                } catch (Exception error) {
                    System.err.println("App metadata: " + error);
                }
            }
        } catch (Exception error) {
            System.err.println("App metadata: " + error);
        }
    }
    private static void putImage(JSONObject record, String key, Drawable drawable, int width, int height)
            throws org.json.JSONException {
        if (drawable == null) return;
        Bitmap bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
        drawable.setBounds(0, 0, width, height);
        drawable.draw(new Canvas(bitmap));
        ByteArrayOutputStream png = new ByteArrayOutputStream();
        if (bitmap.compress(Bitmap.CompressFormat.PNG, 100, png)) {
            record.put(key, Base64.getEncoder().encodeToString(png.toByteArray()));
        }
        bitmap.recycle();
    }

}
