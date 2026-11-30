import android.os.IBinder;

import java.lang.reflect.Method;

/**
 * Turns the phone's physical display panel off or on: `DisplayPower off|on`.
 * Only the panel changes (SurfaceControl power mode, as scrcpy's "turn screen off"): Android stays awake
 * (interactive), apps keep running, injected input, accessibility and screen capture keep working. Unlike
 * scrcpy, nothing turns the panel back on when this process ends. Prints {"display":"off","panels":N}.
 */
public final class DisplayPower {
    private static final int POWER_MODE_OFF = 0;
    private static final int POWER_MODE_NORMAL = 2;

    public static void main(String[] args) throws Exception {
        if (args.length != 1 || !(args[0].equals("on") || args[0].equals("off"))) {
            System.out.println("{\"display\":\"invalid_request\"}");
            return;
        }
        boolean on = args[0].equals("on");
        Class<?> surfaceControl = Class.forName("android.view.SurfaceControl");
        Method setMode = surfaceControl.getMethod("setDisplayPowerMode", IBinder.class, int.class);
        int panels = 0;
        try {
            // Android 10+: every physical display.
            long[] ids = (long[]) surfaceControl.getMethod("getPhysicalDisplayIds").invoke(null);
            Method token = surfaceControl.getMethod("getPhysicalDisplayToken", long.class);
            for (long id : ids) {
                IBinder display = (IBinder) token.invoke(null, id);
                if (display == null) continue;
                setMode.invoke(null, display, on ? POWER_MODE_NORMAL : POWER_MODE_OFF);
                panels++;
            }
        } catch (NoSuchMethodException older) {
            IBinder display = (IBinder) surfaceControl.getMethod("getBuiltInDisplay", int.class).invoke(null, 0);
            if (display != null) {
                setMode.invoke(null, display, on ? POWER_MODE_NORMAL : POWER_MODE_OFF);
                panels++;
            }
        }
        System.out.println("{\"display\":\"" + (on ? "on" : "off") + "\",\"panels\":" + panels + "}");
    }
}
