import android.app.UiAutomation;
import android.graphics.Rect;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;
import java.util.concurrent.ThreadLocalRandom;

/**
 * A finger tap on a screen control, as a person makes it: the thumb needs time to travel to the target
 * (longer for a far or small target, Fitts' law, see `approach`), lands near the centre rather than on its
 * exact pixel, and stays down for a moment with some pressure and a tiny wobble.
 */
final class HumanTouch {
    /** Where the thumb last touched the screen in this process; NaN before the first touch. */
    private static float lastX = Float.NaN;
    private static float lastY = Float.NaN;

    private HumanTouch() {}

    /** Notes where the thumb is after a tap or swipe made elsewhere (keyboard, feed swipe). */
    static void moved(float x, float y) {
        lastX = x;
        lastY = y;
    }

    /**
     * Waits while the thumb travels to `target`. Callers read the control's bounds again afterwards and tap
     * where it is then: a feed still settling after a swipe may have moved it.
     */
    static void approach(Rect target) {
        if (target == null || target.isEmpty()) return;
        SystemClock.sleep(travel(target.exactCenterX(), target.exactCenterY(),
            Math.min(target.width(), target.height()), ThreadLocalRandom.current()));
    }

    /** Taps inside `target` right away. False if Android refused an event; the finger is never left down. */
    static boolean tap(UiAutomation automation, Rect target) {
        if (target == null || target.isEmpty()) return false;
        ThreadLocalRandom random = ThreadLocalRandom.current();
        // Taps cluster around the centre with a slight downward bias; never closer than 20% of the size to an edge.
        double dx = Math.max(-.3, Math.min(.3, .12 * random.nextGaussian()));
        double dy = Math.max(-.3, Math.min(.3, .04 + .1 * random.nextGaussian()));
        float x = target.exactCenterX() + (float) dx * target.width();
        float y = target.exactCenterY() + (float) dy * target.height();

        MotionEvent.PointerProperties finger = new MotionEvent.PointerProperties();
        finger.id = 0;
        finger.toolType = MotionEvent.TOOL_TYPE_FINGER;
        MotionEvent.PointerCoords point = new MotionEvent.PointerCoords();
        point.x = x;
        point.y = y;
        point.pressure = (float) random.nextDouble(.45, .75);
        point.size = (float) random.nextDouble(.035, .055);
        MotionEvent.PointerProperties[] pointers = {finger};
        MotionEvent.PointerCoords[] coordinates = {point};
        long hold = Math.round(Math.max(45, Math.min(160, 85 * Math.exp(.25 * random.nextGaussian()))));

        long down = SystemClock.uptimeMillis();
        if (!inject(automation, down, MotionEvent.ACTION_DOWN, pointers, coordinates)) return false;
        moved(x, y);
        boolean lifted = false;
        try {
            if (!rest(automation, down, pointers, coordinates, hold, random)) return false;
            point.pressure = 0;
            lifted = inject(automation, down, MotionEvent.ACTION_UP, pointers, coordinates);
            return lifted;
        } finally {
            if (!lifted) {
                point.pressure = 0;
                inject(automation, down, MotionEvent.ACTION_CANCEL, pointers, coordinates);
            }
        }
    }

    /**
     * Holds the finger down for `hold` ms. A real fingertip is not perfectly still: most taps report one or two
     * tiny moves (under 2 px, far below the touch slop, so no scroll starts) while the contact flattens.
     */
    static boolean rest(UiAutomation automation, long down, MotionEvent.PointerProperties[] pointers,
                        MotionEvent.PointerCoords[] coordinates, long hold, ThreadLocalRandom random) {
        int moves = random.nextDouble() < .65 ? random.nextInt(1, 3) : 0;
        long slice = hold / (moves + 1);
        MotionEvent.PointerCoords point = coordinates[0];
        for (int index = 0; index < moves; index++) {
            SystemClock.sleep(slice);
            point.x += (float) Math.max(-1.5, Math.min(1.5, .6 * random.nextGaussian()));
            point.y += (float) Math.max(-1.5, Math.min(1.5, .3 + .6 * random.nextGaussian()));
            point.pressure = Math.min(1f, point.pressure + (float) random.nextDouble(-.03, .06));
            point.size = Math.min(.08f, point.size + .003f);
            if (!inject(automation, down, MotionEvent.ACTION_MOVE, pointers, coordinates)) return false;
        }
        SystemClock.sleep(hold - slice * moves);
        return true;
    }

    /**
     * Milliseconds for the thumb to reach (x, y): 100 + 95·log2(1 + distance / width), ±10%.
     * Before the first touch the thumb's position is unknown: a short, plain pause.
     */
    static long travel(float x, float y, int width, ThreadLocalRandom random) {
        if (Float.isNaN(lastX)) return random.nextLong(120, 261);
        double distance = Math.hypot(x - lastX, y - lastY);
        double ms = (100 + 95 * Math.log(1 + distance / Math.max(24, width)) / Math.log(2)) * random.nextDouble(.9, 1.1);
        return Math.round(Math.min(900, ms));
    }

    private static boolean inject(UiAutomation automation, long down, int action,
                                  MotionEvent.PointerProperties[] pointers, MotionEvent.PointerCoords[] coordinates) {
        MotionEvent event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, 1,
            pointers, coordinates, 0, 0, 1, 1, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, 0);
        try {
            AccessibilitySession.requireProfile();
            return automation.injectInputEvent(event, true);
        } finally {
            event.recycle();
        }
    }
}
