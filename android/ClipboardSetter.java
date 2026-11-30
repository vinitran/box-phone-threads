import android.content.ClipData;
import android.os.IBinder;
import android.util.Base64;

import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;

/**
 * Puts text on the clipboard of one Android user: `ClipboardSetter <base64 UTF-8 text> <userId>`.
 * A process started from ADB writes the clipboard of user 0, so pasting in a ROM profile (user 16, 17…)
 * would paste something else; the shell may name the user explicitly. Prints {"clipboard":"set"}.
 */
public final class ClipboardSetter {
    public static void main(String[] args) throws Exception {
        if (args.length != 2) {
            System.out.println("{\"clipboard\":\"invalid_request\"}");
            return;
        }
        String text = new String(Base64.decode(args[0], Base64.DEFAULT), StandardCharsets.UTF_8);
        int user = Integer.parseInt(args[1]);
        IBinder binder = (IBinder) Class.forName("android.os.ServiceManager")
            .getMethod("getService", String.class).invoke(null, "clipboard");
        Object clipboard = Class.forName("android.content.IClipboard$Stub")
            .getMethod("asInterface", IBinder.class).invoke(null, binder);
        ClipData clip = ClipData.newPlainText(null, text);
        for (Method method : clipboard.getClass().getMethods()) {
            if (!method.getName().equals("setPrimaryClip")) continue;
            // Android 10: (clip, package, user); 12+: (clip, package, attributionTag, user[, deviceId]).
            Class<?>[] types = method.getParameterTypes();
            Object[] values = new Object[types.length];
            boolean packageSet = false;
            boolean userSet = false;
            for (int index = 0; index < types.length; index++) {
                if (types[index] == ClipData.class) {
                    values[index] = clip;
                } else if (types[index] == String.class) {
                    values[index] = packageSet ? null : "com.android.shell";
                    packageSet = true;
                } else if (types[index] == int.class) {
                    values[index] = userSet ? 0 : user;
                    userSet = true;
                }
            }
            method.invoke(clipboard, values);
            System.out.println("{\"clipboard\":\"set\"}");
            return;
        }
        System.out.println("{\"clipboard\":\"unsupported\"}");
    }
}
