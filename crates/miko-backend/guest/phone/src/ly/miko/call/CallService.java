package ly.miko.call;
import android.telecom.*;
import android.net.Uri;
public class CallService extends ConnectionService {
 static Connection current;
 @Override public Connection onCreateIncomingConnection(PhoneAccountHandle h, ConnectionRequest r) {
  Connection c = new Connection() {
   @Override public void onAnswer() { setActive(); }
   @Override public void onReject() { setDisconnected(new DisconnectCause(DisconnectCause.REJECTED)); destroy(); current=null; }
   @Override public void onDisconnect() { setDisconnected(new DisconnectCause(DisconnectCause.LOCAL)); destroy(); current=null; }
  };
  c.setAddress(r.getAddress(), TelecomManager.PRESENTATION_ALLOWED); c.setRinging(); current=c; return c;
 }
}
