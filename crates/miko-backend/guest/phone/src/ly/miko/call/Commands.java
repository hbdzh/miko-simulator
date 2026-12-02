package ly.miko.call;
import android.content.*;
import android.telecom.*;
import android.net.Uri;
import android.os.Bundle;
public class Commands extends BroadcastReceiver {
 @Override public void onReceive(Context c, Intent i) {
  try {
   TelecomManager t=c.getSystemService(TelecomManager.class);
   PhoneAccountHandle h=new PhoneAccountHandle(new ComponentName(c,CallService.class),"miko");
   String op=i.getStringExtra("op");
   if ("register".equals(op)) t.registerPhoneAccount(PhoneAccount.builder(h,"miko test").setCapabilities(PhoneAccount.CAPABILITY_CALL_PROVIDER).build());
   else if ("call".equals(op)) { if (CallService.current != null) throw new IllegalStateException("a simulated call is already active"); Bundle b=new Bundle(); b.putParcelable(TelecomManager.EXTRA_INCOMING_CALL_ADDRESS,Uri.fromParts("tel",i.getStringExtra("number"),null)); t.addNewIncomingCall(h,b); }
   else if ("answer".equals(op) && CallService.current != null) CallService.current.onAnswer();
   else if ("end".equals(op) && CallService.current != null) CallService.current.onDisconnect();
   else throw new IllegalStateException("no simulated call is active");
   setResultData("ok");
  } catch (Exception e) { android.util.Log.e("MikoCall", "command failed", e); setResultData(e.toString()); }
 }
}
