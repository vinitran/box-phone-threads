import android.app.UiAutomation;
import android.graphics.Rect;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import org.json.JSONArray;
import org.json.JSONObject;
import java.io.File;
import java.text.Normalizer;
import java.util.concurrent.ThreadLocalRandom;

final class KeyboardTyper {
    private final UiAutomation automation;
    private final AccessibilityNodeInfo editor;
    private final String packageName;
    private final KeyboardReader.Layout keyboard;
    private final File cancellationMarker;
    private final ThreadLocalRandom random = ThreadLocalRandom.current();
    private final int minimum;
    private final int maximum;
    private final int total;
    private int done;
    /** Per-comment speed: some replies are typed a little faster or slower than others. */
    private final double sessionPace;
    private final double keyboardWidth;
    /** Keys left in the current burst, typed at `burstPace`; a new burst picks a new pace. */
    private int burstLeft;
    private double burstPace = 1;
    /** Slowly wandering speed (log scale): a slow key tends to be followed by another slow one. */
    private double rhythm;

    /** Telex never changes letters for these keys, so a slip onto one and its Delete leave the word as it was. */
    private static final String SLIP_KEYS = "bcghklmnpqtv";
    private static final String[] ROWS = {"qwertyuiop", "asdfghjkl", "zxcvbnm"};
    /** Chance of hitting a neighbouring key, per eligible key (roughly 1 key in 100). */
    private static final double SLIP_RATE = .08;

    private static final class TypingFailure extends Exception {
        final String status;
        TypingFailure(String status) { this.status = status; }
    }

    private KeyboardTyper(UiAutomation automation, JSONObject request) throws Exception {
        this.automation = automation;
        editor = focusedEditor(automation.getRootInActiveWindow());
        if (editor == null) throw new TypingFailure("editor_changed");
        String expectedPackage = request.getString("packageName");
        if (!expectedPackage.contentEquals(editor.getPackageName())) throw new TypingFailure("editor_changed");
        packageName = expectedPackage;
        if (request.optBoolean("requireEmpty") && !text().isEmpty()) throw new TypingFailure("draft_exists");
        KeyboardReader.Layout layout = KeyboardReader.layout(automation);
        // A keyboard left on its symbols page ("?123") shows few letters: go back to the letters first.
        Rect letters = layout.keys.size() < 28 ? label(layout, "abc", "letters", "letter keyboard", "chữ cái", "bàn phím chữ") : null;
        if (letters != null) {
            tapPlain(letters);
            for (int attempt = 0; attempt < 10 && layout.keys.size() < 28; attempt++) {
                SystemClock.sleep(150);
                layout = KeyboardReader.layout(automation);
            }
        }
        keyboard = layout;
        if (keyboard.keys.size() < 28) throw new TypingFailure("keyboard_unavailable");
        cancellationMarker = new File(System.getenv("CLASSPATH"));
        minimum = Math.max(30, request.getInt("minimumDelay"));
        maximum = Math.min(1_000, request.getInt("maximumDelay"));
        if (maximum < minimum) throw new TypingFailure("invalid_request");
        JSONArray segments = request.getJSONArray("segments");
        int count = 0;
        for (int index = 0; index < segments.length(); index++) {
            JSONObject segment = segments.getJSONObject(index);
            count += segment.getString("keys").length() + segment.getString("separator").length();
        }
        total = count;
        sessionPace = Math.exp(0.12 * random.nextGaussian());
        Rect q = keyboard.keys.get("q");
        Rect p = keyboard.keys.get("p");
        keyboardWidth = q != null && p != null ? Math.max(1, p.right - q.left) : 1_000;
    }

    static JSONObject type(UiAutomation automation, JSONObject request) throws Exception {
        try {
            KeyboardTyper typer = new KeyboardTyper(automation, request);
            typer.run(request.getJSONArray("segments"));
            return new JSONObject().put("typingStatus", "typed").put("completed", typer.done);
        } catch (TypingFailure failure) {
            return new JSONObject().put("typingStatus", failure.status);
        }
    }

    private void run(JSONArray segments) throws Exception {
        checkFocus();
        // A person reads the composer and starts typing after a moment, not instantly.
        if (minimum != maximum) SystemClock.sleep(random.nextLong(700, 2_001));
        // Typed text is not compared with the requested reply: Gboard may change words and typing continues.
        for (int index = 0; index < segments.length(); index++) {
            checkKeyboard();
            JSONObject segment = segments.getJSONObject(index);
            String word = normalize(segment.getString("text"));
            String keys = segment.getString("keys");
            String separator = segment.getString("separator");
            String mention = segment.optString("mention");
            if (!mention.isEmpty()) {
                typeMention(mention, keys, separator);
                continue;
            }
            typeWord(word, keys, true);
            boolean addedSpace = !separator.isEmpty() && !word.isEmpty() && commitSuggestion(word);
            if (addedSpace && !separator.equals(" ")) {
                // Gboard adds a space when accepting a candidate. Remove only that new space
                // before punctuation; the next tap must not autocorrect the literal word.
                tap(keyboard.keys.get("delete"));
                SystemClock.sleep(100);
                addedSpace = false;
            }
            if (!separator.isEmpty()) {
                if (addedSpace) reportKey();
                else key(separator.charAt(0), true);
                pauseAfter(separator);
            } else {
                SystemClock.sleep(100);
            }
        }
    }

    /** `slips`: may hit a neighbouring key and delete it; off for a tag, whose suggestion needs the exact text. */
    private void typeWord(String word, String keys, boolean slips) throws Exception {
        boolean checkCase = true;
        // Telex adds keys beyond the visible letters; a trailing tone key gets a short hesitation.
        boolean toneAtEnd = keys.length() > word.length() && "sfrxjSFRXJ".indexOf(keys.charAt(keys.length() - 1)) >= 0;
        for (int index = 0; index < keys.length(); index++) {
            char key = keys.charAt(index);
            if (index > 0) {
                boolean tone = toneAtEnd && index == keys.length() - 1;
                SystemClock.sleep(keyInterval(keys.charAt(index - 1), key, index == 1, tone));
            }
            if (Character.isLetter(key) && (checkCase || Character.isUpperCase(key))) {
                KeyboardReader.Layout state = KeyboardReader.layout(automation);
                if (state.isUppercase() != Character.isUpperCase(key)) tap(keyboard.keys.get("shift"));
                checkCase = false;
            }
            if (slips && index > 0) slip(keys, index);
            key(key, true);
            if (Character.isUpperCase(key)) checkCase = true;
        }
    }

    /**
     * Time between two key taps inside a word. Human inter-key intervals are right-skewed
     * (log-normal), grow with the distance the thumb travels and shrink for a repeated key.
     */
    private long keyInterval(char previous, char next, boolean early, boolean tone) {
        if (minimum == maximum) return minimum;
        double median = (minimum + maximum) / 2.0 * sessionPace;
        Rect from = keyboard.keys.get(String.valueOf(Character.toLowerCase(previous)));
        Rect to = keyboard.keys.get(String.valueOf(Character.toLowerCase(next)));
        if (Character.toLowerCase(previous) == Character.toLowerCase(next)) {
            median *= 0.6;
        } else if (from != null && to != null) {
            double distance = Math.hypot(from.centerX() - to.centerX(), from.centerY() - to.centerY());
            median *= 0.8 + 0.45 * Math.min(1, distance / (keyboardWidth * 0.7));
        }
        if (early) median *= 1.15;
        if (tone) median *= 1.35;
        median *= drift();
        // Burst and rhythm add about 0.2 of log spread, so the total stays near the former 0.33 (now ~0.34).
        double sample = median * Math.exp(0.25 * random.nextGaussian());
        return Math.round(Math.max(minimum * 0.5, Math.min(maximum * 3.0, sample)));
    }

    /**
     * Speed changes inside one reply: a run of 4–18 keys shares a pace (0.75–1.15×), and on top of that the
     * rhythm drifts from key to key instead of each interval being drawn on its own.
     */
    private double drift() {
        if (burstLeft <= 0) {
            burstLeft = random.nextInt(4, 19);
            burstPace = random.nextDouble(.75, 1.15);
        }
        burstLeft--;
        rhythm = .8 * rhythm + .12 * random.nextGaussian();
        return burstPace * Math.exp(rhythm);
    }

    /**
     * Now and then the thumb lands on the key next to `keys[index]`; the typist notices, deletes it and goes on.
     * Only where this key and every key after it in the word are plain consonants: the slip and its Delete never
     * touch a Telex tone or vowel key, and no Telex key comes after them that would have to combine with letters
     * typed before the slip. Never in fixed-delay mode.
     */
    private void slip(String keys, int index) throws Exception {
        if (minimum == maximum || random.nextDouble() >= SLIP_RATE) return;
        for (int rest = index; rest < keys.length(); rest++) {
            if (SLIP_KEYS.indexOf(keys.charAt(rest)) < 0) return;
        }
        char next = keys.charAt(index);
        StringBuilder near = new StringBuilder();
        for (String row : ROWS) {
            int at = row.indexOf(next);
            if (at < 0) continue;
            for (int side = at - 1; side <= at + 1; side += 2) {
                if (side < 0 || side >= row.length()) continue;
                char key = row.charAt(side);
                if (SLIP_KEYS.indexOf(key) >= 0 && keyboard.keys.containsKey(String.valueOf(key))) near.append(key);
            }
        }
        Rect delete = keyboard.keys.get("delete");
        if (near.length() == 0 || delete == null) return;
        String before = settledText();
        tap(keyboard.keys.get(String.valueOf(near.charAt(random.nextInt(near.length())))));
        SystemClock.sleep(random.nextLong(120, 331));
        tap(delete);
        SystemClock.sleep(random.nextLong(65, 191));
        // Typed text is otherwise never compared: if Gboard did anything but remove the slip, stop here
        // rather than post a changed reply (the caller clears the box).
        String after = text();
        for (int attempt = 0; attempt < 5 && !after.equals(before); attempt++) {
            SystemClock.sleep(80);
            after = text();
        }
        if (!after.equals(before)) throw new TypingFailure("text_changed");
    }

    /** The box's text once Gboard has applied the last key: two reads 50 ms apart agree. */
    private String settledText() throws Exception {
        String text = text();
        for (int attempt = 0; attempt < 4; attempt++) {
            SystemClock.sleep(50);
            String again = text();
            if (again.equals(text)) return text;
            text = again;
        }
        return text;
    }

    /** Log-normal pause scaled by the comment's pace. */
    private long pause(double median, double spread) {
        return Math.round(median * sessionPace * Math.exp(spread * random.nextGaussian()));
    }

    private void key(char key, boolean progress) throws Exception {
        String name = String.valueOf(Character.toLowerCase(key));
        if (key == ' ') name = "space";
        if (key == '\n') name = "enter";
        if (!Character.isLetter(key) && key != ' ' && key != '\n' && !keyboard.keys.containsKey(name)) {
            // Some fields (e.g. Threads' reply box) show no comma/period on the letters page;
            // "@", digits and "_" always live on the symbols page.
            symbolKey(key, progress);
            return;
        }
        tap(keyboard.keys.get(name));
        if (progress) {
            reportKey();
        }
    }

    /**
     * A tag such as "@meta.ai": types "@" and the start of the handle (`keys`, cut by Swift before any letter
     * Telex would change), then picks the exact handle from the app's suggestions, which inserts
     * "@handle " with its space. Without that suggestion the typed part is removed again and typing stops,
     * so a reply never goes out with a broken tag.
     */
    private void typeMention(String handle, String keys, String separator) throws Exception {
        typeWord(keys, keys, false);
        if (!pickMention(handle)) {
            Rect delete = keyboard.keys.get("delete");
            for (int typed = 0; typed < keys.length() && delete != null; typed++) {
                tap(delete);
                SystemClock.sleep(random.nextLong(60, 121));
            }
            throw new TypingFailure("mention_not_found");
        }
        // The picked suggestion sometimes inserts "@handle" without a space; the next word would then join the
        // tag ("@meta.aicamr") and Telex would leave its tone keys as letters. Look at the box before going on.
        String now = text();
        boolean spaced = now.endsWith(" ") || now.endsWith("\u00a0");
        if (separator.equals(" ") || separator.isEmpty()) {
            if (!spaced) key(' ', !separator.isEmpty());
            else if (!separator.isEmpty()) reportKey();
        } else {
            if (spaced) {
                tap(keyboard.keys.get("delete"));
                SystemClock.sleep(100);
            }
            key(separator.charAt(0), true);
        }
        pauseAfter(separator.isEmpty() ? " " : separator);
    }

    /** Taps the suggestion row showing exactly `handle` in the app (not the keyboard). */
    private boolean pickMention(String handle) throws Exception {
        for (int attempt = 0; attempt < 25; attempt++) {
            SystemClock.sleep(200);
            for (AccessibilityWindowInfo window : automation.getWindows()) {
                if (window.getType() != AccessibilityWindowInfo.TYPE_APPLICATION) continue;
                AccessibilityNodeInfo root = window.getRoot();
                if (root == null || root.getPackageName() == null || !packageName.contentEquals(root.getPackageName())) continue;
                AccessibilityNodeInfo row = exactText(root, handle, 0);
                if (row == null) continue;
                Rect bounds = new Rect();
                row.getBoundsInScreen(bounds);
                tap(bounds);
                SystemClock.sleep(random.nextLong(450, 651));
                // Some accounts (e.g. meta.ai at times) refuse tags: "Can't @mention … [OK]".
                if (refusedMention()) throw new TypingFailure("mention_refused");
                return true;
            }
        }
        return false;
    }

    /** Closes Threads' "Can't @mention" dialog and empties the reply box; true if the dialog showed. */
    private boolean refusedMention() {
        for (AccessibilityWindowInfo window : automation.getWindows()) {
            AccessibilityNodeInfo root = window.getRoot();
            if (root == null || root.getPackageName() == null || !packageName.contentEquals(root.getPackageName())) continue;
            if (containsText(root, "mention", 0) == null) continue;
            AccessibilityNodeInfo ok = exactText(root, "OK", 0);
            if (ok == null) continue;
            AccessibilityNodeInfo button = ok;
            while (button != null && !button.isClickable()) button = button.getParent();
            if (button != null) button.performAction(AccessibilityNodeInfo.ACTION_CLICK);
            SystemClock.sleep(400);
            android.os.Bundle empty = new android.os.Bundle();
            empty.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, "");
            editor.refresh();
            editor.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, empty);
            return true;
        }
        return false;
    }

    /** A dialog's message such as "Can't @mention": a short visible text containing `word`. */
    private static AccessibilityNodeInfo containsText(AccessibilityNodeInfo node, String word, int depth) {
        if (node == null || depth > 60 || !node.isVisibleToUser()) return null;
        String text = String.valueOf(node.getText()).toLowerCase(java.util.Locale.ROOT);
        if (!node.isEditable() && text.length() < 80 && (text.contains("can't @" + word) || text.contains("can’t @" + word)
                || text.contains("không thể @") || text.contains("không thể nhắc"))) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = containsText(node.getChild(index), word, depth + 1);
            if (match != null) return match;
        }
        return null;
    }

    private static AccessibilityNodeInfo exactText(AccessibilityNodeInfo node, String text, int depth) {
        if (node == null || depth > 60 || !node.isVisibleToUser()) return null;
        // The editor itself shows "@…" while typing; only a suggestion shows the bare handle.
        if (!node.isEditable() && text.equalsIgnoreCase(String.valueOf(node.getText()).trim())) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = exactText(node.getChild(index), text, depth + 1);
            if (match != null) return match;
        }
        return null;
    }

    /** Types a punctuation key from the symbols page ("?123"), then returns to the letters page. */
    private void symbolKey(char key, boolean progress) throws Exception {
        Rect symbols = label(KeyboardReader.layout(automation), "?123", "symbols", "symbol keyboard", "ký hiệu", "biểu tượng");
        if (symbols == null) throw new TypingFailure("keyboard_unavailable");
        tap(symbols);
        SystemClock.sleep(random.nextLong(180, 301));
        Rect target = null;
        KeyboardReader.Layout page = null;
        for (int attempt = 0; attempt < 10 && target == null; attempt++) {
            page = KeyboardReader.layout(automation);
            target = page.keys.get(String.valueOf(key));
            // The reader names only letters, comma, period and a few control keys; "@", digits and other
            // symbols are kept under their plain label.
            if (target == null) target = page.suggestions.get(String.valueOf(key));
            if (target == null) SystemClock.sleep(100);
        }
        if (target == null) throw new TypingFailure("keyboard_unavailable");
        tap(target);
        if (progress) reportKey();
        SystemClock.sleep(random.nextLong(150, 261));
        Rect letters = label(KeyboardReader.layout(automation), "abc", "letters", "letter keyboard", "chữ cái", "bàn phím chữ");
        if (letters != null) tap(letters);
        for (int attempt = 0; attempt < 10; attempt++) {
            KeyboardReader.Layout current = KeyboardReader.layout(automation);
            if (sameKey(keyboard, current, "q")) return;
            SystemClock.sleep(100);
        }
        throw new TypingFailure("keyboard_changed");
    }

    /** Finds a non-character key (like "?123" or "ABC") by its text or description. */
    private static Rect label(KeyboardReader.Layout layout, String... names) {
        for (java.util.Map.Entry<String, Rect> entry : layout.suggestions.entrySet()) {
            String value = entry.getKey().toLowerCase(java.util.Locale.ROOT);
            for (String name : names) if (value.equals(name)) return entry.getValue();
        }
        return null;
    }

    private void reportKey() throws Exception {
        done++;
        System.out.println(new JSONObject().put("event", "progress").put("stage", "typing")
            .put("completed", done).put("total", total));
        System.out.flush();
    }

    private boolean commitSuggestion(String word) throws Exception {
        // Gboard updates candidates asynchronously after the last Telex tone/shape key.
        // Give that update a short settling period before accepting the literal candidate.
        SystemClock.sleep(100);
        KeyboardReader.Layout state = KeyboardReader.layout(automation);
        Rect suggestion = state.suggestions.get(word);
        for (int attempt = 0; suggestion == null && attempt < 3; attempt++) {
            SystemClock.sleep(80);
            state = KeyboardReader.layout(automation);
            suggestion = state.suggestions.get(word);
        }
        Rect q = state.keys.get("q");
        Rect p = state.keys.get("p");
        if (suggestion == null || q == null || p == null || suggestion.bottom > q.top) return false;
        // Explicitly accept the exact candidate, including the middle candidate: a Space
        // can otherwise apply a later autocorrection rather than the word just displayed.
        String before = text();
        tap(suggestion);
        SystemClock.sleep(random.nextLong(140, 221));
        String after = text();
        // Accepting a candidate may correct the composing word as well as append a space.
        // Detect only that trailing space, without comparing the comment with its requested text.
        return !before.endsWith(" ") && after.endsWith(" ");
    }

    private void pauseAfter(String separator) {
        if (minimum == maximum) { SystemClock.sleep(minimum); return; }
        if (separator.equals(".") || separator.equals("\n")) {
            SystemClock.sleep(Math.min(4_000, pause(1_300, .35)));
            // Sometimes re-read what was written before the next sentence.
            if (random.nextDouble() < .25) SystemClock.sleep(random.nextLong(800, 2_501));
        } else if (separator.equals(",")) {
            SystemClock.sleep(Math.min(2_500, pause(650, .35)));
        } else {
            SystemClock.sleep(Math.min(1_500, pause(330, .4)));
            // An occasional longer stop, as if thinking about the next word.
            if (random.nextDouble() < .06) SystemClock.sleep(random.nextLong(1_200, 3_501));
        }
    }

    private void checkKeyboard() throws TypingFailure {
        checkFocus();
        KeyboardReader.Layout current = KeyboardReader.layout(automation);
        if (!sameKey(keyboard, current, "q") || !sameKey(keyboard, current, "space")) {
            throw new TypingFailure("keyboard_changed");
        }
    }

    private boolean sameKey(KeyboardReader.Layout first, KeyboardReader.Layout second, String key) {
        Rect rect = first.keys.get(key);
        return rect != null && rect.equals(second.keys.get(key));
    }

    private void checkFocus() throws TypingFailure {
        AccessibilitySession.requireProfile();
        if (!cancellationMarker.exists()) throw new TypingFailure("cancelled");
        if (!editor.refresh() || !editor.isFocused() || !editor.isEditable()) throw new TypingFailure("editor_changed");
    }

    private String text() throws TypingFailure {
        if (!editor.refresh()) throw new TypingFailure("editor_changed");
        // An empty field reports its hint ("Reply to…") as text on Android 10 and older; treat it as empty.
        if (android.os.Build.VERSION.SDK_INT >= 26 && editor.isShowingHintText()) return "";
        String value = editor.getText() == null ? "" : editor.getText().toString();
        CharSequence hint = android.os.Build.VERSION.SDK_INT >= 26 ? editor.getHintText() : null;
        if (hint != null && hint.length() > 0 && value.contentEquals(hint)) return "";
        return normalize(value);
    }

    /** A centre tap for the constructor, before the typing session's state is ready. */
    private void tapPlain(Rect rect) throws Exception {
        long down = SystemClock.uptimeMillis();
        inject(down, MotionEvent.ACTION_DOWN, rect.exactCenterX(), rect.exactCenterY(), .6f);
        try { SystemClock.sleep(80); }
        finally { inject(down, MotionEvent.ACTION_UP, rect.exactCenterX(), rect.exactCenterY(), 0); }
    }

    private void tap(Rect rect) throws Exception {
        checkFocus();
        if (rect == null || rect.isEmpty()) throw new TypingFailure("keyboard_unavailable");
        long down = SystemClock.uptimeMillis();
        // Thumb taps cluster around the key centre, slightly below it.
        double dx = Math.max(-.3, Math.min(.3, .12 * random.nextGaussian()));
        double dy = Math.max(-.25, Math.min(.35, .06 + .1 * random.nextGaussian()));
        float x = rect.centerX() + (float) dx * rect.width();
        float y = rect.centerY() + (float) dy * rect.height();
        float pressure = (float) random.nextDouble(.45, .75);
        long hold = Math.round(Math.max(45, Math.min(160, 85 * Math.exp(.25 * random.nextGaussian()))));
        inject(down, MotionEvent.ACTION_DOWN, x, y, pressure);
        HumanTouch.moved(x, y);
        try {
            // Like HumanTouch.rest: sometimes one tiny move while the key is held, well inside the key.
            if (random.nextDouble() < .5) {
                long first = hold / 2;
                SystemClock.sleep(first);
                x += (float) Math.max(-1.5, Math.min(1.5, .6 * random.nextGaussian()));
                y += (float) Math.max(-1.5, Math.min(1.5, .3 + .6 * random.nextGaussian()));
                inject(down, MotionEvent.ACTION_MOVE, x, y, Math.min(1f, pressure + .03f));
                SystemClock.sleep(hold - first);
            } else SystemClock.sleep(hold);
        }
        finally { inject(down, MotionEvent.ACTION_UP, x, y, 0); }
    }

    private void inject(long down, int action, float x, float y, float pressure) throws TypingFailure {
        MotionEvent.PointerProperties finger = new MotionEvent.PointerProperties();
        finger.id = 0;
        finger.toolType = MotionEvent.TOOL_TYPE_FINGER;
        MotionEvent.PointerCoords point = new MotionEvent.PointerCoords();
        point.x = x; point.y = y; point.pressure = pressure; point.size = .05f;
        MotionEvent event = MotionEvent.obtain(down, SystemClock.uptimeMillis(), action, 1,
            new MotionEvent.PointerProperties[]{finger}, new MotionEvent.PointerCoords[]{point},
            0, 0, 1, 1, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, 0);
        try {
            AccessibilitySession.requireProfile();
            if (!automation.injectInputEvent(event, true)) throw new TypingFailure("input_failed");
        } finally { event.recycle(); }
    }

    private static AccessibilityNodeInfo focusedEditor(AccessibilityNodeInfo root) {
        if (root == null || !root.isVisibleToUser()) return null;
        if (root.isFocused() && root.isEditable()) return root;
        for (int index = 0; index < root.getChildCount(); index++) {
            AccessibilityNodeInfo match = focusedEditor(root.getChild(index));
            if (match != null) return match;
        }
        return null;
    }

    private static String normalize(String value) {
        return Normalizer.normalize(value, Normalizer.Form.NFC);
    }
}
