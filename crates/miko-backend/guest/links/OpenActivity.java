// SPDX-License-Identifier: Apache-2.0
// Adapted from Avo's guest/links OpenActivity (Apache-2.0).
package miko.guest.links;

import android.app.Activity;
import android.os.Bundle;
import android.util.Log;
import java.nio.charset.StandardCharsets;
import java.util.Base64;

public final class OpenActivity extends Activity {
    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        String url = getIntent().getDataString();
        if (url != null) {
            byte[] bytes = url.getBytes(StandardCharsets.UTF_8);
            if (bytes.length <= 2304) {
                Log.i("MikoLinks", System.currentTimeMillis() + " " + Base64.getEncoder().encodeToString(bytes));
            }
        }
        finish();
    }
}
