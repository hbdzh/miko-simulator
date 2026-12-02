// SPDX-License-Identifier: Apache-2.0
// SMS injection follows Android's class-1 test injection interface.
package miko.guest;

import android.app.PendingIntent;
import android.os.IBinder;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.Locale;
import java.util.TimeZone;

final class SmsBridge {
    private static Object service(String name, String api) throws Exception {
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
                .getMethod("getService", String.class).invoke(null, name);
        if (binder == null) throw new IOException("Android telephony service is unavailable");
        return Class.forName(api + "$Stub").getMethod("asInterface", IBinder.class).invoke(null, binder);
    }

    static void inject(String number, String text) throws Exception {
        boolean international = number.startsWith("+");
        String digits = international ? number.substring(1) : number;
        if (!digits.matches("[0-9]{1,20}") || text.isEmpty() || text.length() > 70) {
            throw new IOException("SMS needs a phone number and 1–70 UTF-16 characters");
        }
        int subscription = (int) Class.forName("com.android.internal.telephony.ISub")
                .getMethod("getDefaultSmsSubId").invoke(service("isub", "com.android.internal.telephony.ISub"));
        if (subscription < 0) throw new IOException("No active SMS subscription; enable the test SIM first");
        ByteArrayOutputStream pdu = new ByteArrayOutputStream();
        pdu.write(0); // no explicit SMSC
        pdu.write(4); // SMS-DELIVER
        pdu.write(digits.length());
        pdu.write(international ? 0x91 : 0x81);
        for (int i = 0; i < digits.length(); i += 2) {
            int low = digits.charAt(i) - '0';
            int high = i + 1 < digits.length() ? digits.charAt(i + 1) - '0' : 15;
            pdu.write(low | (high << 4));
        }
        pdu.write(0); // TP-PID
        pdu.write(0x19); // UCS-2, class 1
        SimpleDateFormat date = new SimpleDateFormat("yyMMddHHmmss", Locale.US);
        date.setTimeZone(TimeZone.getTimeZone("UTC"));
        String timestamp = date.format(new Date());
        for (int i = 0; i < timestamp.length(); i += 2) {
            pdu.write((timestamp.charAt(i) - '0') | ((timestamp.charAt(i + 1) - '0') << 4));
        }
        pdu.write(0); // UTC offset
        byte[] body = text.getBytes(StandardCharsets.UTF_16BE);
        pdu.write(body.length);
        pdu.write(body);
        Class.forName("com.android.internal.telephony.ISms")
                .getMethod("injectSmsPduForSubscriber", int.class, byte[].class, String.class, PendingIntent.class)
                .invoke(service("isms", "com.android.internal.telephony.ISms"), subscription, pdu.toByteArray(), "3gpp", null);
    }
}
