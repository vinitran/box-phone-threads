import android.accessibilityservice.AccessibilityService;
import android.app.UiAutomation;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.SystemClock;
import android.util.Base64;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.ArrayList;
import java.util.Comparator;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.concurrent.ThreadLocalRandom;
import java.io.File;

public final class ThreadsReader {
    private static final String PACKAGE = "com.instagram.barcelona";
    private static final int LIMIT = 10;
    private static final int MAX_SWIPES = 24;
    private static final int AUTO_MAX_SWIPES = 90;

    public static void main(String[] args) throws Exception {
        boolean scrollOnly = args.length > 0 && args[0].equals("scroll");
        boolean autoFeed = args.length > 0 && args[0].equals("auto_feed");
        boolean refresh = args.length > 0 && args[0].equals("refresh");
        boolean afterPost = args.length > 0 && args[0].equals("home_after_post");
        boolean action = args.length == 2 && args[0].equals("action");
        boolean profile = args.length == 2 && args[0].equals("profile");
        boolean browse = args.length == 2 && args[0].equals("browse");
        boolean username = args.length > 0 && args[0].equals("username");
        AccessibilitySession.run(automation -> {
            JSONObject result;
            if (action || profile || browse) {
                JSONObject request = new JSONObject(new String(Base64.decode(args[1], Base64.DEFAULT), StandardCharsets.UTF_8));
                result = browse ? browseFeed(automation, request)
                    : profile ? updateProfile(automation, request) : performWithScreen(automation, request);
            } else {
                if (autoFeed) openFeed(automation);
                if (username) result = readUsername(automation);
                else if (afterPost) result = homeAfterPost(automation, args.length == 2
                    ? new JSONObject(new String(Base64.decode(args[1], Base64.DEFAULT), StandardCharsets.UTF_8)) : new JSONObject());
                else if (refresh) result = refreshFeed(automation);
                else if (scrollOnly) result = scroll(automation);
                else result = read(automation, ThreadLocalRandom.current().nextInt(5, 11));
            }
            System.out.println(result);
        });
    }

    /** Statuses after which the phone's screen is attached, so a failed comment step can be diagnosed from the log. */
    private static final java.util.Set<String> SCREEN_ON_FAILURE = new java.util.HashSet<>(java.util.Arrays.asList(
        "composer_unavailable", "control_unavailable", "feed_unavailable", "not_found", "ambiguous",
        "target_changed", "draft_exists", "draft_failed", "photos_failed", "photos_changed", "gallery_unavailable"));

    private static JSONObject performWithScreen(UiAutomation automation, JSONObject request) throws Exception {
        JSONObject result = perform(automation, request);
        try {
            if (SCREEN_ON_FAILURE.contains(result.optString("actionStatus")) && !result.has("screen")) {
                result.put("action", request.optString("action")).put("screen", screenSummary(automation));
            }
        } catch (RuntimeException ignored) {
        }
        return result;
    }

    private static JSONObject perform(UiAutomation automation, JSONObject request) throws Exception {
        String action = request.getString("action");
        if (action.equals("submit_reply")) return submitReply(automation, request);
        if (action.equals("attach_reply")) return attachReply(automation, request);
        if (action.equals("select_reply_photos")) return selectReplyPhotos(automation, request);
        if (action.equals("link_target")) return openLinkTarget(automation, request);
        if (action.equals("clear_reply")) return clearReply(automation);
        if (action.equals("discard_draft")) return discardDraft(automation);
        // Copies the link of our reply shown on this page (author/snippet as for home_after_post).
        if (action.equals("copy_link")) return outcome("link").put("link", copyPostedLink(automation, request)).put("linkNote", copyNote);
        String target = request.getString("id");
        boolean stable = request.optBoolean("stable");
        boolean forward = request.optBoolean("forward");
        String reply = request.optString("reply").trim();
        String control;
        switch (action) {
            case "like": control = "like"; break;
            case "repost": control = "repost"; break;
            case "reply": control = "reply"; break;
            case "photo_reply": control = "reply"; break;
            case "locate": control = ""; break;
            default: return outcome("unsupported");
        }
        if (action.equals("reply") && (reply.isEmpty() || reply.codePointCount(0, reply.length()) > 500)) {
            return outcome("invalid_reply");
        }
        if (stable) openFeed(automation);

        int legLimit = stable ? AUTO_MAX_SWIPES : MAX_SWIPES;
        int maxSwipes = stable ? legLimit * 2 : legLimit;
        long deadline = SystemClock.uptimeMillis() + 100_000;
        String previousViewport = "";
        int unchanged = 0;
        boolean reversed = false;
        for (int step = 0; step <= maxSwipes; step++) {
            if (SystemClock.uptimeMillis() >= deadline) break;
            AccessibilityNodeInfo feed = getFeed(automation);
            if (feed == null) return outcome("feed_unavailable");
            Post match = null;
            for (Post candidate : visiblePosts(feed)) {
                if (!candidate.isReadable() || (stable && (candidate.isReply || candidate.text.isEmpty()))
                        || !candidate.token(stable).equals(target)) continue;
                if (match != null) return outcome("ambiguous");
                match = candidate;
            }
            if (match != null) {
                if (action.equals("locate")) return outcome("located").put("controls", new JSONArray(match.controls.keySet()));
                AccessibilityNodeInfo button = match.controls.get(control);
                if (button == null && match.body != null && click(match.body)) {
                    SystemClock.sleep(550);
                    Post detail = detailPost(automation);
                    // Comments do not check that the opened post is the chosen one (the owner's choice); likes still do.
                    if (detail == null || (!action.equals("reply") && !match.sameContent(detail))) {
                        return outcome("target_changed").put("phase", "open_detail")
                            .put("reason", detail == null ? "detail_not_visible" : "detail_differs · " + oneLine(detail.author + " " + detail.token(true), 200));
                    }
                    button = detail.controls.get(control);
                }
                if (button == null) return outcome("control_unavailable");
                if (action.equals("like")) return like(automation, match, button);
                if (action.equals("repost")) return repost(automation, button);
                progress("opening_composer", 0, 0);
                return prepareReply(automation, match, button);
            }
            String currentViewport = viewport(feed);
            unchanged = !currentViewport.isEmpty() && currentViewport.equals(previousViewport) ? unchanged + 1 : 0;
            previousViewport = currentViewport;
            boolean atTop = !forward && isFeedAtTop(feed);
            if (atTop || unchanged >= 2 || (stable && step == legLimit && !reversed)) {
                if (reversed) break;
                forward = !forward;
                reversed = true;
                unchanged = 0;
                previousViewport = "";
            }
            if (step == maxSwipes || !swipe(automation, bounds(feed), forward)) break;
            progress(action.equals("like") ? "locating_like" : "locating_reply", step + 1, 0);
            SystemClock.sleep(ThreadLocalRandom.current().nextLong(300, 601));
        }
        return outcome("not_found");
    }

    private static JSONObject like(UiAutomation automation, Post target, AccessibilityNodeInfo button) throws JSONException {
        if (liked(button)) return outcome("already_liked");
        progress("liking", 0, 0);
        String label = string(button.getContentDescription()).toLowerCase(Locale.ROOT);
        if (!label.startsWith("like") && !label.startsWith("thích")) return outcome("control_unavailable");
        if (!press(automation, button)) return outcome("control_unavailable");
        for (int attempt = 0; attempt < 6; attempt++) {
            SystemClock.sleep(160);
            if (button.refresh() && liked(button)) return outcome("liked");
            AccessibilityNodeInfo feed = getFeed(automation);
            Post detail = feed == null ? detailPost(automation) : null;
            List<Post> posts = feed != null ? visiblePosts(feed)
                : detail == null ? java.util.Collections.emptyList() : java.util.Collections.singletonList(detail);
            for (Post post : posts) {
                AccessibilityNodeInfo current = post.controls.get("like");
                if (current != null && target.sameContent(post) && liked(current)) return outcome("liked");
            }
        }
        return outcome("unverified");
    }

    private static boolean liked(AccessibilityNodeInfo button) {
        String label = string(button.getContentDescription()).toLowerCase(Locale.ROOT);
        return label.startsWith("unlike") || label.startsWith("bỏ thích") || label.startsWith("đã thích");
    }

    private static JSONObject repost(UiAutomation automation, AccessibilityNodeInfo button) throws JSONException {
        if (!press(automation, button)) return outcome("control_unavailable");
        for (int attempt = 0; attempt < 6; attempt++) {
            SystemClock.sleep(180);
            AccessibilityNodeInfo root = threadsRoot(automation);
            AccessibilityNodeInfo option = find(root, "repost_menu_repost_button");
            if (option == null) continue;
            if (findLabel(option, "Remove repost", "Undo repost", "Gỡ bài đăng lại") != null) {
                AccessibilitySession.requireProfile();
                automation.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK);
                return outcome("already_reposted");
            }
            if (findLabel(option, "Repost only", "Repost", "Đăng lại") != null
                    && press(automation, option)) return outcome("repost_requested");
        }
        return outcome("repost_menu_unavailable");
    }

    private static JSONObject prepareReply(UiAutomation automation, Post match, AccessibilityNodeInfo button)
            throws Exception {
        if (!press(automation, button)) return outcome("control_unavailable");
        // The post screen can take a few seconds to load, and while the keyboard slides in Threads reports the
        // composer as not visible: wait up to about 5 seconds and accept a composer that is reported hidden.
        AccessibilityNodeInfo editor = null;
        for (int attempt = 0; attempt < 30 && editor == null; attempt++) {
            SystemClock.sleep(160);
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (fullReplyScreen(root)) {
                return prepareFullReply(automation, match);
            }
            editor = find(find(root, "PermalinkScreen"), "permalink_inline_composer");
            if (editor == null) editor = findAnywhere(root, "permalink_inline_composer");
        }
        if (editor == null) return outcome("composer_unavailable");
        if (!editorText(editor).isEmpty() && !clearLeftoverDraft(editor)) return outcome("draft_exists");
        // Tapping Reply usually focuses the composer already (keyboard up); tap it only when it is not.
        if (!editor.isFocused() && !press(automation, editor)) return outcome("control_unavailable");
        for (int attempt = 0; attempt < 20; attempt++) {
            SystemClock.sleep(180);
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (fullReplyScreen(root)) return prepareFullReply(automation, match);
            AccessibilityNodeInfo detail = find(root, "PermalinkScreen");
            editor = find(detail, "permalink_inline_composer");
            if (editor == null) editor = findAnywhere(root, "permalink_inline_composer");
            if (editor == null) continue;
            if (!editorText(editor).isEmpty() && !clearLeftoverDraft(editor)) return outcome("draft_exists");
            // No check of which post the composer answers: type and post (the owner's choice).
            String context = replyContext(detail, match.author);
            showKeyboard(automation, editor);
            return outcome("reply_ready").put("target", context != null ? context : match.author).put("author", match.author)
                .put("composer", "inline").put("postID", match.token(true));
        }
        return outcome("composer_unavailable");
    }

    private static JSONObject prepareFullReply(UiAutomation automation, Post match) throws Exception {
        // Large quoted photos can put the editor below the keyboard's visible viewport.
        hideKeyboard(automation);
        AccessibilityNodeInfo editor = waitFor(automation, "new_thread_screen_composer");
        if (editor == null) return outcome("composer_unavailable");
        // Text left by an earlier attempt that failed after typing (Threads keeps it for that post) is emptied, as in the
        // inline box; a draft that already holds photos is not touched.
        if (!editorText(editor).isEmpty() && !clearLeftoverDraft(editor)) return outcome("draft_exists");
        if (composerCarousel(editor) != null) return outcome("draft_exists");
        editor = revealFullReplyEditor(automation);
        if (editor == null || !press(automation, editor)) return outcome("composer_unavailable");
        editor = waitFor(automation, "new_thread_screen_composer");
        if (editor == null) return outcome("composer_unavailable");
        if (!editorText(editor).isEmpty() && !clearLeftoverDraft(editor)) return outcome("draft_exists");
        showKeyboard(automation, editor);
        return outcome("reply_ready").put("target", match.token(true)).put("author", match.author)
            .put("composer", "full").put("postID", match.token(true));
    }

    private static boolean keyboardShown(UiAutomation automation) {
        for (AccessibilityWindowInfo window : automation.getWindows()) {
            if (window.getType() != AccessibilityWindowInfo.TYPE_INPUT_METHOD) continue;
            AccessibilityNodeInfo keyboard = window.getRoot();
            if (keyboard != null && keyboard.isVisibleToUser()) return true;
        }
        return false;
    }

    /**
     * Focusing a field with ACTION_CLICK does not always bring up Gboard (seen on Edit bio and on a reply box right
     * after Gboard's Telex setup); a finger tap on the field does. Best effort: waits about 1.5 s after each try.
     */
    private static boolean showKeyboard(UiAutomation automation, AccessibilityNodeInfo editor) {
        for (int attempt = 0; attempt < 3; attempt++) {
            for (int wait = 0; wait < 8; wait++) {
                if (keyboardShown(automation)) return true;
                SystemClock.sleep(200);
            }
            if (editor == null || !editor.refresh()) return false;
            Rect rect = bounds(editor);
            if (rect.isEmpty()) return false;
            // A tall editor (Edit bio) is tapped on its first lines, where the cursor goes.
            int half = Math.min(rect.height() / 2, 60);
            Rect field = new Rect(rect.left, rect.top + half - half / 2, rect.right, rect.top + half + half / 2);
            if (!tapPoint(automation, field)) return false;
        }
        return keyboardShown(automation);
    }

    private static void hideKeyboard(UiAutomation automation) {
        for (AccessibilityWindowInfo window : automation.getWindows()) {
            if (window.getType() != AccessibilityWindowInfo.TYPE_INPUT_METHOD) continue;
            AccessibilityNodeInfo keyboard = window.getRoot();
            if (keyboard != null && keyboard.isVisibleToUser()) {
                AccessibilitySession.requireProfile();
                automation.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK);
                SystemClock.sleep(450);
                return;
            }
        }
    }

    private static Post fullReplyPost(AccessibilityNodeInfo root) {
        if (!fullReplyScreen(root)) return null;
        List<Post> posts = visiblePosts(root);
        return posts.isEmpty() ? null : posts.get(0);
    }

    private static AccessibilityNodeInfo fullReplyScroll(AccessibilityNodeInfo node) {
        if (node == null || !node.isVisibleToUser()) return null;
        if (node.isScrollable() && string(node.getClassName()).equals("android.widget.ScrollView")) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo scroll = fullReplyScroll(node.getChild(index));
            if (scroll != null) return scroll;
        }
        return null;
    }

    private static Post inspectFullReplyPost(UiAutomation automation) {
        for (int attempt = 0; attempt < 10; attempt++) {
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (!fullReplyScreen(root)) return null;
            AccessibilityNodeInfo scroll = fullReplyScroll(root);
            AccessibilitySession.requireProfile();
            if (scroll == null || !scroll.performAction(AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)) break;
            SystemClock.sleep(250);
        }
        return fullReplyPost(threadsRoot(automation));
    }

    private static AccessibilityNodeInfo revealFullReplyEditor(UiAutomation automation) {
        for (int attempt = 0; attempt < 10; attempt++) {
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (!fullReplyScreen(root)) return null;
            AccessibilityNodeInfo editor = find(root, "new_thread_screen_composer");
            if (editor != null) return editor;
            AccessibilityNodeInfo scroll = fullReplyScroll(root);
            AccessibilitySession.requireProfile();
            if (scroll == null || !scroll.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)) return null;
            SystemClock.sleep(250);
        }
        return null;
    }

    private static boolean fullReplyScreen(AccessibilityNodeInfo root) {
        return findLabel(find(root, "navigation_bar_title"), "Reply", "Trả lời") != null
            && find(root, "PermalinkScreen") == null;
    }

    private static JSONObject submitReply(UiAutomation automation, JSONObject request) throws Exception {
        String reply = request.optString("reply").trim();
        boolean withPhoto = request.optBoolean("withPhoto");
        if ((!withPhoto && reply.isEmpty()) || reply.codePointCount(0, reply.length()) > 500) {
            return outcome("invalid_reply");
        }
        String target = request.getString("target");
        String author = request.getString("author");
        if (request.optString("composer").equals("full")) {
            AccessibilityNodeInfo editor = find(threadsRoot(automation), "new_thread_screen_composer");
            if (editor == null) return outcome("composer_unavailable");
            hideKeyboard(automation);
            editor = revealFullReplyEditor(automation);
            if (request.optInt("photoCount") == 3 && !hasThreePhotos(automation)) return outcome("photos_changed").put("reason", photoCountNote);
            if (request.has("photoCount") && request.optInt("photoCount") == 0 && (editor == null || composerCarousel(editor) != null)) return outcome("photos_changed");
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (withPhoto) return openReplyGallery(automation, root);
            if (find(root, "new_thread_screen_post_button") == null) return outcome("composer_unavailable");
            progress("sending_reply", 0, 0);
            if (postingWindowExpired(request)) return outcome("posting_window_ended");
            return sendReply(automation, "new_thread_screen_post_button", true);
        }
        for (int attempt = 0; attempt < 8; attempt++) {
            SystemClock.sleep(180);
            AccessibilityNodeInfo detail = find(threadsRoot(automation), "PermalinkScreen");
            AccessibilityNodeInfo editor = find(detail, "permalink_inline_composer");
            AccessibilityNodeInfo submit = find(detail, "permalink_inline_composer_post_button");
            if (editor == null) continue;
            if (request.has("photoCount") && request.optInt("photoCount") == 0 && composerCarousel(editor) != null) return outcome("photos_changed");
            if (withPhoto) return openReplyGallery(automation, detail);
            if (submit != null) {
                progress("sending_reply", 0, 0);
                if (postingWindowExpired(request)) return outcome("posting_window_ended");
                return sendReply(automation, "permalink_inline_composer_post_button", false);
            }
        }
        return outcome("draft_failed");
    }

    /**
     * Taps a Post button and waits for Threads to take the reply. The keyboard opening or closing moves
     * the button (in the full composer its resting spot is where Gboard's Enter key sits), so it is
     * tapped only once its position holds still and nothing covers its centre: not the keyboard, the
     * system bars or Threads' tab bar. The reply counts as sent only when the composer clears.
     */
    private static JSONObject sendReply(UiAutomation automation, String buttonID, boolean full) throws JSONException {
        for (int attempt = 0; attempt < 2; attempt++) {
            AccessibilityNodeInfo button = settledButton(automation, buttonID);
            // With the keyboard closed the reply sheet can sit low enough that Post slides under the
            // navigation bar. Focusing the editor brings the keyboard back, which lifts Post above it.
            if (button == null && full && raiseFullComposer(automation)) button = settledButton(automation, buttonID);
            if (button == null || !press(automation, button)) return outcome("draft_failed");
            int sent = replySent(automation, full);
            if (sent > 0) return outcome("reply_submitted");
            // The draft is still there untouched: the tap missed. Only the full composer is retried,
            // where a sent reply always closes the screen; elsewhere a second tap could post twice.
            if (sent < 0 || !full) return outcome(sent < 0 ? "post_unconfirmed" : "draft_failed");
            hideKeyboard(automation);
        }
        return outcome("draft_failed");
    }

    private static boolean raiseFullComposer(UiAutomation automation) {
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (!fullReplyScreen(root)) return false;
        AccessibilityNodeInfo editor = revealFullReplyEditor(automation);
        if (editor == null || !press(automation, editor)) return false;
        for (int attempt = 0; attempt < 12; attempt++) {
            SystemClock.sleep(200);
            for (AccessibilityWindowInfo window : automation.getWindows()) {
                if (window.getType() == AccessibilityWindowInfo.TYPE_INPUT_METHOD) return true;
            }
        }
        return false;
    }

    private static AccessibilityNodeInfo settledButton(UiAutomation automation, String id) {
        Rect previous = null;
        for (int attempt = 0; attempt < 16; attempt++) {
            if (cancelled()) return null;
            AccessibilityNodeInfo root = threadsRoot(automation);
            AccessibilityNodeInfo button = find(root, id);
            Rect rect = button == null ? null : bounds(button);
            if (rect != null && rect.equals(previous) && button.isEnabled() && uncovered(automation, root, rect)) {
                return button;
            }
            previous = rect;
            SystemClock.sleep(200);
        }
        return null;
    }

    private static boolean uncovered(UiAutomation automation, AccessibilityNodeInfo root, Rect rect) {
        int x = rect.centerX();
        int y = rect.centerY();
        if (rect.isEmpty() || !bounds(root).contains(x, y)) return false;
        for (AccessibilityWindowInfo window : automation.getWindows()) {
            if (window.getType() == AccessibilityWindowInfo.TYPE_APPLICATION) continue;
            Rect area = new Rect();
            window.getBoundsInScreen(area);
            if (area.contains(x, y)) return false;
        }
        return !onTabBar(root, x, y);
    }

    private static boolean onTabBar(AccessibilityNodeInfo node, int x, int y) {
        if (node == null || !node.isVisibleToUser()) return false;
        if (id(node).startsWith("barcelona_tab_") && bounds(node).contains(x, y)) return true;
        for (int index = 0; index < node.getChildCount(); index++) {
            if (onTabBar(node.getChild(index), x, y)) return true;
        }
        return false;
    }

    /** 1 once the composer clears, 0 while the draft stays open, -1 if Threads moved somewhere else. */
    private static int replySent(UiAutomation automation, boolean full) {
        int state = 0;
        for (int attempt = 0; attempt < 30; attempt++) {
            SystemClock.sleep(200);
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (root == null) continue;
            if (full) {
                if (fullReplyScreen(root)) { state = 0; continue; }
                boolean back = find(root, "PermalinkScreen") != null || find(root, "barcelona_tab_main_feed") != null;
                if (back && find(root, "new_thread_screen_composer") == null) return 1;
                state = -1;
            } else {
                AccessibilityNodeInfo editor = find(find(root, "PermalinkScreen"), "permalink_inline_composer");
                if (editor == null) { state = -1; continue; }
                if (editorText(editor).isEmpty() && composerCarousel(editor) == null) return 1;
                state = 0;
            }
        }
        return state;
    }

    private static boolean postingWindowExpired(JSONObject request) {
        double deadline = request.optDouble("deadline", 0);
        return deadline > 0 && System.currentTimeMillis() / 1000.0 >= deadline;
    }

    /**
     * Text typed in a composer. An empty field reports its hint ("Reply to…") as text on Android 10
     * and older, which must not count as a draft.
     */
    private static String editorText(AccessibilityNodeInfo editor) {
        if (editor == null) return "";
        if (android.os.Build.VERSION.SDK_INT >= 26 && editor.isShowingHintText()) return "";
        String text = string(editor.getText());
        CharSequence hint = android.os.Build.VERSION.SDK_INT >= 26 ? editor.getHintText() : null;
        return hint != null && hint.length() > 0 && text.contentEquals(hint) ? "" : text;
    }

    private static AccessibilityNodeInfo composerCarousel(AccessibilityNodeInfo editor) {
        return editor == null ? null : find(editor.getParent(), "IgLazyRow");
    }

    /** What the last photo count was based on, for the log when the photos are not accepted. */
    private static String photoCountNote = "";

    /**
     * The photos in the composer's carousel. It is a lazy row that reports only the cards inside the screen (on a
     * 1080 px wide screen two of three fit), so counting its children says 2 when three are attached. The row's own
     * size is used when Threads gives it; otherwise the row is scrolled and the highest card index seen counts.
     */
    private static int photoCount(AccessibilityNodeInfo row) {
        int shown = row.getChildCount();
        AccessibilityNodeInfo.CollectionInfo info = row.getCollectionInfo();
        int declared = info == null ? -1 : Math.max(info.getRowCount(), info.getColumnCount());
        photoCountNote = "children=" + shown + " collection=" + (info == null ? "none" : info.getRowCount() + "x" + info.getColumnCount());
        if (shown == 3 && declared <= 3) return 3;
        if (declared > 0) return declared;
        int highest = highestCardIndex(row);
        if (highest >= 0) {
            for (int step = 0; step < 6; step++) {
                AccessibilitySession.requireProfile();
                if (!row.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)) break;
                SystemClock.sleep(350);
                row.refresh();
                highest = Math.max(highest, highestCardIndex(row));
            }
            for (int step = 0; step < 6; step++) {
                AccessibilitySession.requireProfile();
                if (!row.performAction(AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)) break;
                SystemClock.sleep(200);
            }
            photoCountNote += " highestIndex=" + highest;
            return highest + 1;
        }
        return shown;
    }

    private static int highestCardIndex(AccessibilityNodeInfo row) {
        int highest = -1;
        for (int index = 0; index < row.getChildCount(); index++) {
            AccessibilityNodeInfo card = row.getChild(index);
            AccessibilityNodeInfo.CollectionItemInfo item = card == null ? null : card.getCollectionItemInfo();
            if (item != null) highest = Math.max(highest, Math.max(item.getRowIndex(), item.getColumnIndex()));
        }
        return highest;
    }

    private static boolean hasThreePhotos(UiAutomation automation) {
        AccessibilityNodeInfo editor = find(threadsRoot(automation), "new_thread_screen_composer");
        AccessibilityNodeInfo container = editor == null ? null : editor.getParent();
        for (int attempt = 0; attempt < 8; attempt++) {
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (!fullReplyScreen(root)) return false;
            if (container == null || !container.refresh()) return false;
            AccessibilityNodeInfo row = find(container, "IgLazyRow");
            if (row != null) return photoCount(row) == 3;
            AccessibilityNodeInfo scroll = fullReplyScroll(root);
            AccessibilitySession.requireProfile();
            if (scroll == null || !scroll.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)) return false;
            SystemClock.sleep(250);
        }
        return false;
    }

    private static JSONObject attachReply(UiAutomation automation, JSONObject request) throws Exception {
        String reply = request.getString("reply");
        String author = request.getString("author");
        String postID = request.getString("postID");
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (root == null) return outcome("composer_unavailable");
        // The comment's content is not checked; a missing composer node does not stop the flow either.
        AccessibilityNodeInfo editor = replyEditor(root);
        if (composerCarousel(editor) != null) return outcome("draft_exists");
        if (fullReplyScreen(root)) {
            hideKeyboard(automation);
            editor = revealFullReplyEditor(automation);
            root = threadsRoot(automation);
        }
        progress("opening_photos", 0, 3);
        return openReplyGallery(automation, root);
    }

    private static JSONObject selectReplyPhotos(UiAutomation automation, JSONObject request) throws Exception {
        String reply = request.getString("reply");
        String author = request.getString("author");
        String postID = request.getString("postID");
        if (request.getJSONObject("photos").getJSONArray("ids").length() != 3) return outcome("photos_changed");
        SystemClock.sleep(1_000);
        AccessibilityNodeInfo root = threadsRoot(automation);
        AccessibilityNodeInfo recents = findLabel(root, "Recents", "Gần đây");
        if (recents == null || findLabel(find(root, "navigation_bar_title"), "Gallery", "Thư viện") == null) return outcome("photos_changed");
        Rect screen = bounds(root);
        if (screen.width() >= screen.height() || screen.width() < 300) return outcome("photos_failed");
        int cell = screen.width() / 3;
        int gridTop = bounds(recents).bottom + screen.width() / 40;
        // Threads' native grid has no Accessibility children. Recents has a camera tile
        // followed by the three MediaStore IDs verified above. Select them in that order.
        for (int index = 0; index < 3; index++) {
            root = threadsRoot(automation);
            if (findLabel(find(root, "navigation_bar_title"), "Gallery", "Thư viện") == null) return outcome("photos_failed");
            int position = index + 1;
            int left = screen.left + position % 3 * cell;
            int top = gridTop + position / 3 * cell;
            // Inset so a tap off the centre still lands on the tile, not the gap between tiles.
            Rect tile = new Rect(left + cell / 8, top + cell / 8, left + cell - cell / 8, top + cell - cell / 8);
            if (!tapPoint(automation, tile)) return outcome("photos_failed");
            progress("selecting_photos", index + 1, 3);
            SystemClock.sleep(ThreadLocalRandom.current().nextLong(300, 551));
        }
        AccessibilityNodeInfo done = findLabel(threadsRoot(automation), "Done", "Xong");
        if (done == null || !press(automation, done)) return outcome("photos_failed");
        for (int attempt = 0; attempt < 60; attempt++) {
            SystemClock.sleep(300);
            root = threadsRoot(automation);
            if (fullReplyScreen(root) && find(root, "new_thread_screen_composer") != null) break;
        }
        hideKeyboard(automation);
        revealFullReplyEditor(automation);
        if (!hasThreePhotos(automation)) return outcome("photos_failed").put("reason", photoCountNote);
        progress("photos_ready", 3, 3);
        return outcome("reply_ready").put("target", postID).put("postID", postID).put("author", author).put("composer", "full");
    }

    /** Taps a spot that does not move by itself (a gallery tile, an editor that is already open). */
    private static boolean tapPoint(UiAutomation automation, Rect target) {
        if (cancelled()) return false;
        HumanTouch.approach(target);
        if (cancelled()) return false;
        return HumanTouch.tap(automation, target);
    }

    private static JSONObject openReplyGallery(UiAutomation automation, AccessibilityNodeInfo detail) throws JSONException {
        if (fullReplyScreen(detail)) {
            for (int attempt = 0; attempt < 8 && find(detail, "new_thread_screen_gallery_button") == null; attempt++) {
                AccessibilityNodeInfo scroll = fullReplyScroll(detail);
                AccessibilitySession.requireProfile();
                if (scroll == null || !scroll.performAction(AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)) break;
                SystemClock.sleep(250);
                detail = threadsRoot(automation);
            }
        }
        AccessibilityNodeInfo gallery = find(detail, "new_thread_screen_gallery_button");
        if (gallery == null) gallery = findLabel(detail, "Gallery", "Thư viện");
        if (gallery == null) {
            AccessibilityNodeInfo attachments = findLabel(detail, "Add attachment", "Thêm tệp đính kèm");
            if (attachments == null || !press(automation, attachments)) return galleryFailure(automation, "no_attachment_button");
            for (int attempt = 0; attempt < 8 && gallery == null; attempt++) {
                SystemClock.sleep(150);
                AccessibilityNodeInfo current = threadsRoot(automation);
                if (fullReplyScreen(current)) {
                    hideKeyboard(automation);
                    return openReplyGallery(automation, threadsRoot(automation));
                }
                gallery = find(current, "new_thread_screen_gallery_button");
                if (gallery == null) gallery = findLabel(current, "Gallery", "Photo", "Photos", "Thư viện", "Ảnh");
            }
        }
        if (gallery == null || !press(automation, gallery)) return galleryFailure(automation, gallery == null ? "no_gallery_button" : "gallery_tap_failed");
        return waitForGallery(automation, "reply_picker_open");
    }

    /** The gallery did not open: which step failed and what was on screen, for the log. */
    private static JSONObject galleryFailure(UiAutomation automation, String step) throws JSONException {
        return outcome("gallery_unavailable").put("phase", step).put("screen", screenSummary(automation));
    }

    private static boolean setText(AccessibilityNodeInfo editor, String value) {
        Bundle arguments = new Bundle();
        arguments.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value);
        AccessibilitySession.requireProfile();
        return editor.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments);
    }

    private static JSONObject updateProfile(UiAutomation automation, JSONObject request) throws JSONException {
        String action = request.getString("action");
        String bio = request.optString("bio").trim();
        if (action.equals("select_avatar")) {
            return request.optInt("photoID") > 0 ? selectAvatarPhoto(automation) : outcome("avatar_unavailable");
        }
        if (action.equals("confirm_avatar")) return confirmAvatar(automation);
        if (action.equals("save_bio")) return finishBio(automation, bio);
        if (!action.equals("prepare_bio") && !action.equals("avatar")) return outcome("unsupported");
        if (action.equals("prepare_bio") && (bio.isEmpty() || bio.codePointCount(0, bio.length()) > 150)) {
            return outcome("invalid_bio");
        }
        AccessibilityNodeInfo root = threadsRoot(automation);
        // A post page, or Edit bio left open by an earlier attempt, hides both the tabs and the Edit profile card:
        // go back (dropping unsaved edits) until one of them shows.
        for (int step = 0; step < 4 && root != null && find(root, "profile_editor_card_done_button") == null
                && find(root, "barcelona_tab_profile") == null; step++) {
            AccessibilityNodeInfo discard = findLabel(root, "Discard", "Discard changes", "Don't save", "Don\u2019t save",
                "Không lưu", "Bỏ thay đổi", "Hủy thay đổi");
            if (discard == null || !press(automation, discard)) {
                AccessibilityNodeInfo back = find(root, "navigation_bar_back_button");
                if (back == null || !press(automation, back)) break;
            }
            SystemClock.sleep(700);
            root = threadsRoot(automation);
        }
        if (find(root, "profile_editor_card_done_button") == null) {
            AccessibilityNodeInfo profile = find(root, "barcelona_tab_profile");
            if (profile == null || !press(automation, profile)) return outcome("profile_unavailable");
            AccessibilityNodeInfo edit = waitFor(automation, "profile_screen_edit_profile_button");
            if (edit == null || !press(automation, edit)
                    || waitFor(automation, "profile_editor_card_done_button") == null) {
                return outcome("profile_unavailable");
            }
        }
        return action.equals("prepare_bio") ? prepareBio(automation) : openAvatarPicker(automation);
    }

    private static JSONObject selectAvatarPhoto(UiAutomation automation) throws JSONException {
        // Swift verifies the prepared MediaStore ID through ADB immediately before this action.
        AccessibilityNodeInfo root = threadsRoot(automation);
        AccessibilityNodeInfo recents = find(root, "spinner_title_text");
        if (recents == null || !("Recents".equals(string(recents.getText())) || "Gần đây".equals(string(recents.getText())))) return outcome("photos_changed");
        AccessibilityNodeInfo grid = find(root, "media_picker_grid_view");
        if (grid == null || grid.getChildCount() == 0) return outcome("avatar_unavailable");
        AccessibilityNodeInfo first = find(grid.getChild(0), "gallery_grid_item_thumbnail");
        if (first == null || !press(automation, first)) return outcome("avatar_unavailable");
        for (int attempt = 0; attempt < 16; attempt++) {
            SystemClock.sleep(180);
            root = threadsRoot(automation);
            grid = find(root, "media_picker_grid_view");
            first = grid == null || grid.getChildCount() == 0 ? null : find(grid.getChild(0), "gallery_grid_item_thumbnail");
            String label = first == null ? "" : string(first.getContentDescription());
            if (find(root, "crop_image_view") != null && (label.startsWith("Selected ") || label.startsWith("Đã chọn"))) return outcome("avatar_ready");
        }
        return outcome("avatar_unavailable");
    }

    /** Presses Done on the crop screen and waits for Edit profile, where the new picture waits to be saved. */
    private static JSONObject confirmAvatar(UiAutomation automation) throws JSONException {
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (find(root, "crop_image_view") == null) return outcome("avatar_unavailable");
        AccessibilityNodeInfo done = find(root, "next_button_textview");
        if (done == null || !press(automation, done)) return outcome("avatar_unavailable");
        for (int attempt = 0; attempt < 40; attempt++) {
            SystemClock.sleep(250);
            if (find(threadsRoot(automation), "profile_editor_card_done_button") != null) return outcome("avatar_confirmed");
        }
        return outcome("avatar_unavailable");
    }

    /**
     * Presses Done in Edit profile and waits until Threads leaves the editor with the new bio on the profile.
     * Saving a new picture uploads it first and can take well over ten seconds, and a Done tap made while
     * the editor is still settling may be ignored, so Done is pressed again (at most three times).
     */
    private static JSONObject saveEditedProfile(UiAutomation automation, String bio) throws JSONException {
        SystemClock.sleep(800);
        for (int attempt = 0; attempt < 3; attempt++) {
            AccessibilityNodeInfo done = find(threadsRoot(automation), "profile_editor_card_done_button");
            if (done != null && !press(automation, done)) return outcome("bio_unavailable");
            for (int check = 0; check < 50; check++) {
                SystemClock.sleep(300);
                AccessibilityNodeInfo root = threadsRoot(automation);
                if (find(root, "profile_editor_card_done_button") != null) continue;
                if (findLabel(find(root, "ProfileScreen"), bio) != null) return outcome("bio_saved");
            }
        }
        return outcome("bio_unverified");
    }

    private static JSONObject prepareBio(UiAutomation automation) throws JSONException {
        AccessibilityNodeInfo root = threadsRoot(automation);
        AccessibilityNodeInfo label = findLabel(root, "Bio", "Tiểu sử");
        if (label == null || label.getParent() == null) return outcome("bio_unavailable");
        AccessibilityNodeInfo row = label.getParent();
        AccessibilityNodeInfo value = null;
        for (int index = 0; index < row.getChildCount(); index++) {
            AccessibilityNodeInfo child = row.getChild(index);
            if (child != null && !child.equals(label) && !firstText(child).isEmpty()) {
                value = child;
                break;
            }
        }
        if (value == null || !press(automation, value)) return outcome("bio_unavailable");
        for (int attempt = 0; attempt < 12; attempt++) {
            SystemClock.sleep(180);
            root = threadsRoot(automation);
            if (findLabel(root, "Edit bio", "Chỉnh sửa tiểu sử") == null) continue;
            AccessibilityNodeInfo editor = findEditable(root);
            // Clear the previous bio only. Swift types the replacement through Gboard,
            // using the same native Telex tapper as comments, before calling save_bio.
            if (editor == null || !setText(editor, "") || !press(automation, editor)) continue;
            SystemClock.sleep(300);
            editor = findEditable(threadsRoot(automation));
            if (editor != null && editor.isFocused() && editorText(editor).isEmpty()) {
                showKeyboard(automation, editor);
                return outcome("bio_ready");
            }
        }
        return outcome("bio_unavailable");
    }

    private static JSONObject finishBio(UiAutomation automation, String bio) throws JSONException {
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (bio.isEmpty() || bio.codePointCount(0, bio.length()) > 150 ||
                findLabel(root, "Edit bio", "Chỉnh sửa tiểu sử") == null) return outcome("bio_unavailable");
        AccessibilityNodeInfo editor = findEditable(root);
        AccessibilityNodeInfo next = findLabel(root, "Next", "Tiếp");
        if (editor == null || !bio.equals(editorText(editor)) || next == null || !press(automation, next)) return outcome("bio_unavailable");
        AccessibilityNodeInfo done = waitFor(automation, "profile_editor_card_done_button");
        if (done == null || findLabel(threadsRoot(automation), bio) == null) return outcome("bio_unavailable");
        return saveEditedProfile(automation, bio);
    }

    private static JSONObject openAvatarPicker(UiAutomation automation) throws JSONException {
        for (int attempt = 0; attempt < 12; attempt++) {
            SystemClock.sleep(180);
            AccessibilityNodeInfo photo = findLabel(threadsRoot(automation),
                    "Add Profile Picture", "Edit Profile Picture", "Change Profile Picture", "Profile Picture",
                "Thêm ảnh đại diện", "Đổi ảnh đại diện");
            if (photo == null || !press(automation, photo)) continue;
            for (int check = 0; check < 8; check++) {
                SystemClock.sleep(150);
                AccessibilityNodeInfo newPhoto = findLabel(threadsRoot(automation),
                    "New profile picture", "Ảnh đại diện mới");
                if (newPhoto != null && press(automation, newPhoto)) {
                    return waitForGallery(automation, "avatar_picker_open");
                }
            }
            break;
        }
        return outcome("avatar_unavailable");
    }

    private static JSONObject waitForGallery(UiAutomation automation, String success) throws JSONException {
        GalleryWait wait = new GalleryWait(SystemClock.uptimeMillis());
        int lastRemaining = -1;
        boolean openedPermission = false, attemptedAllow = false;
        while (true) {
            AccessibilitySession.requireProfile();
            if (cancelled()) return outcome("cancelled");
            boolean permission = photoPermission(automation);
            long now = SystemClock.uptimeMillis();
            boolean expired = wait.expired(now, permission);
            if (permission) {
                if (expired) return outcome("permission_required");
                AccessibilityNodeInfo dialog = automation.getRootInActiveWindow();
                String packageName = dialog == null ? "" : string(dialog.getPackageName());
                if (!openedPermission && "com.instagram.barcelona".equals(packageName) && find(dialog, "gallery_picker_view") != null) {
                    AccessibilityNodeInfo enable = findLabel(dialog, "Turn on", "Bật");
                    if (enable != null) { openedPermission = true; press(automation, enable); }
                } else if (!attemptedAllow && GalleryPermission.controller(packageName)) {
                    AccessibilityNodeInfo message = find(dialog, "permission_message");
                    String prompt = message == null ? permissionText(dialog, 0) : string(message.getText());
                    if (GalleryPermission.canAllow(packageName, prompt)) {
                        AccessibilityNodeInfo allow = find(dialog, "permission_allow_all_button");
                        if (allow == null) allow = find(dialog, "permission_allow_button");
                        if (allow == null) allow = findLabel(dialog, "Allow", "Cho phép", "Allow all", "Cho phép tất cả");
                        if (allow != null) {
                            attemptedAllow = true;
                            progress("granting_photo_permission", 0, 0);
                            press(automation, allow);
                        }
                    }
                }
                int remaining = wait.remainingSeconds(now);
                if (remaining != lastRemaining) { progress("waiting_photo_permission", 15 - remaining, 15); lastRemaining = remaining; }
            } else {
                AccessibilityNodeInfo root = threadsRoot(automation);
                if (find(root, "media_picker_grid_view") != null ||
                    (findLabel(find(root, "navigation_bar_title"), "Gallery", "Thư viện") != null
                     && findLabel(root, "Done", "Xong") != null)) return outcome(success);
                if (expired) return galleryFailure(automation, "picker_not_shown");
            }
            SystemClock.sleep(150);
        }
    }

    private static AccessibilityNodeInfo waitFor(UiAutomation automation, String resourceID) {
        for (int attempt = 0; attempt < 16; attempt++) {
            AccessibilityNodeInfo node = find(threadsRoot(automation), resourceID);
            if (node != null) return node;
            SystemClock.sleep(160);
        }
        return null;
    }

    private static AccessibilityNodeInfo findEditable(AccessibilityNodeInfo node) {
        if (node == null || !node.isVisibleToUser()) return null;
        if (node.isEditable()) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = findEditable(node.getChild(index));
            if (match != null) return match;
        }
        return null;
    }

    private static boolean photoPermission(UiAutomation automation) {
        AccessibilityNodeInfo root = automation.getRootInActiveWindow();
        return root != null && root.getPackageName() != null &&
            (GalleryPermission.controller(root.getPackageName().toString()) ||
             (find(root, "gallery_picker_view") != null && findLabel(root, "Turn on", "Bật") != null));
    }

    private static String permissionText(AccessibilityNodeInfo node, int depth) {
        if (node == null || depth > 12) return "";
        StringBuilder text = new StringBuilder(string(node.getText()));
        for (int index = 0; index < node.getChildCount(); index++) text.append(' ').append(permissionText(node.getChild(index), depth + 1));
        return text.toString();
    }

    private static boolean replyingTo(AccessibilityNodeInfo detail, String author) {
        return findLabel(detail, "Replying to @" + author, "Reply to " + author,
            "Đang trả lời @" + author, "Trả lời " + author) != null;
    }

    private static String[] replyLabels(String author) {
        return new String[] { "Replying to @" + author, "Reply to " + author, "Đang trả lời @" + author, "Trả lời " + author };
    }

    private static String replyContext(AccessibilityNodeInfo detail, String author) {
        String[] labels = replyLabels(author);
        // While the keyboard slides in, Threads can report the composer's "Reply to <author>" as not visible to
        // the user. It still names the author whose post this screen (already matched when it opened) replies to.
        AccessibilityNodeInfo label = findLabel(detail, labels);
        if (label == null && detail != null) label = findLabelAnywhere(detail, labels);
        if (label == null || label.getParent() == null) return null;
        AccessibilityNodeInfo container = label.getParent();
        StringBuilder context = new StringBuilder(author);
        for (int index = 0; index < container.getChildCount(); index++) {
            AccessibilityNodeInfo child = container.getChild(index);
            if (find(child, "permalink_inline_composer") != null) continue;
            String text = postContent(firstText(child));
            // The empty inline composer shows its placeholder "Reply to <author>" as text, and typing replaces it.
            // It only names the author (already in the context), so it is never part of what is compared.
            if (!text.isEmpty() && !isReplyLabel(text, labels)) context.append("\n").append(text);
        }
        return context.toString();
    }

    private static boolean isReplyLabel(String text, String[] labels) {
        for (String label : labels) if (label.equalsIgnoreCase(text)) return true;
        return false;
    }

    /// After a failed check the comment typed into the inline composer is cleared, so the next attempt on this
    /// post does not stop at "draft_exists". Only the inline composer; nothing is sent.
    private static String clearTypedReply(AccessibilityNodeInfo root) {
        AccessibilityNodeInfo editor = find(root, "permalink_inline_composer");
        if (editor == null || editorText(editor).isEmpty()) return "";
        AccessibilityNodeInfo field = editor.isEditable() ? editor : editableIn(editor);
        if (field == null || !setText(field, "")) return " · chưa xoá được chữ đã gõ";
        SystemClock.sleep(300);
        return editorText(find(root, "permalink_inline_composer")).isEmpty() ? " · đã xoá chữ đã gõ" : " · chưa xoá được chữ đã gõ";
    }

    /// Text left in this post's inline composer by an earlier attempt that stopped before Post (the run's
    /// account is only typed in by the run). Cleared so the round can go on; a draft with photos is left alone.
    private static boolean clearLeftoverDraft(AccessibilityNodeInfo editor) {
        if (composerCarousel(editor) != null) return false;
        AccessibilityNodeInfo field = editor.isEditable() ? editor : editableIn(editor);
        if (field == null || !setText(field, "")) return false;
        SystemClock.sleep(300);
        editor.refresh();
        return editorText(editor).isEmpty();
    }

    /// Like find, but also returns a node Threads reports as not visible (scrolled, covered or animating).
    private static AccessibilityNodeInfo findAnywhere(AccessibilityNodeInfo node, String target) {
        if (node == null) return null;
        if (id(node).equals(target)) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = findAnywhere(node.getChild(index), target);
            if (match != null) return match;
        }
        return null;
    }

    private static AccessibilityNodeInfo editableIn(AccessibilityNodeInfo node) {
        if (node == null) return null;
        if (node.isEditable()) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = editableIn(node.getChild(index));
            if (match != null) return match;
        }
        return null;
    }

    private static Post detailPost(UiAutomation automation) {
        return detailPost(find(threadsRoot(automation), "PermalinkScreen"));
    }

    private static Post detailPost(AccessibilityNodeInfo detail) {
        AccessibilityNodeInfo list = find(detail, "IgLazyColumn");
        if (list == null) return null;
        List<Post> posts = visiblePosts(list);
        return posts.isEmpty() ? null : posts.get(0);
    }

    private static AccessibilityNodeInfo replyEditor(AccessibilityNodeInfo root) {
        AccessibilityNodeInfo inline = find(root, "permalink_inline_composer");
        return inline != null ? inline : find(root, "new_thread_screen_composer");
    }

    private static JSONObject outcome(String status) throws JSONException {
        return new JSONObject().put("actionStatus", status);
    }

    /// The reply context read now (`replyContext`) differs from the one read when the composer opened. The reason
    /// is one line for the run log: both contexts, whether the "Replying to" label exists at all (visible or not),
    /// and what its container holds now, so a change Threads makes while typing can be told from a wrong post.
    private static JSONObject contextMismatch(String phase, String expected, AccessibilityNodeInfo detail, String author) throws JSONException {
        String actual = replyContext(detail, author);
        StringBuilder reason = new StringBuilder(actual == null ? "reply_label_not_visible" : "context_changed");
        reason.append(" · trước: ").append(oneLine(expected, 300)).append(" · sau: ").append(oneLine(actual, 300));
        AccessibilityNodeInfo label = findLabelAnywhere(detail, replyLabels(author));
        if (detail == null) reason.append(" · không thấy PermalinkScreen");
        else if (label == null) reason.append(" · không có nhãn trả lời");
        else {
            reason.append(" · nhãn ").append(label.isVisibleToUser() ? "đang hiện" : "bị khuất");
            AccessibilityNodeInfo container = label.getParent();
            for (int index = 0; container != null && index < container.getChildCount() && index < 8; index++) {
                AccessibilityNodeInfo child = container.getChild(index);
                if (child == null) continue;
                String name = id(child).isEmpty() ? string(child.getClassName()).replaceAll(".*\\.", "") : id(child);
                reason.append(" · [").append(index).append("] ").append(name)
                    .append(child.isVisibleToUser() ? "" : " (khuất)")
                    .append(find(child, "permalink_inline_composer") != null ? " (ô soạn)" : "")
                    .append(": ").append(oneLine(anyText(child), 80));
            }
        }
        return outcome("target_changed").put("phase", phase).put("reason", reason.toString());
    }

    /// The full reply screen quotes another post (or none) than the one chosen.
    private static JSONObject quoteMismatch(String phase, String author, String postID, Post quoted) throws Exception {
        String reason = quoted == null ? "quote_not_visible"
            : (!author.equals(quoted.author) ? "author_mismatch" : "content_mismatch")
                + " · trước: " + author + " " + oneLine(postID, 200) + " · sau: " + quoted.author + " " + oneLine(quoted.token(true), 200);
        return outcome("target_changed").put("phase", phase).put("reason", reason);
    }

    private static String oneLine(String text, int limit) {
        if (text == null) return "null";
        String line = text.replace("\n", " ⏎ ").trim();
        return line.length() > limit ? line.substring(0, limit) + "…" : line;
    }

    /// Like findLabel, but also finds a node that is scrolled away or covered.
    private static AccessibilityNodeInfo findLabelAnywhere(AccessibilityNodeInfo node, String... labels) {
        if (node == null) return null;
        for (String label : labels) {
            if (label.equalsIgnoreCase(string(node.getText())) || label.equalsIgnoreCase(string(node.getContentDescription()))) return node;
        }
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = findLabelAnywhere(node.getChild(index), labels);
            if (match != null) return match;
        }
        return null;
    }

    /// The first text or description in this subtree, visible or not.
    private static String anyText(AccessibilityNodeInfo node) {
        if (node == null) return "";
        String text = string(node.getText());
        if (text.isEmpty()) text = string(node.getContentDescription());
        if (!text.isEmpty()) return text;
        for (int index = 0; index < node.getChildCount(); index++) {
            text = anyText(node.getChild(index));
            if (!text.isEmpty()) return text;
        }
        return "";
    }

    private static JSONObject targetMismatch(String phase, Post expected, Post actual) throws Exception {
        String reason = actual == null ? "quote_not_visible"
            : !expected.author.equals(actual.author) ? "author_mismatch" : "content_mismatch";
        return outcome("target_changed").put("phase", phase).put("reason", reason)
            .put("expectedPostID", expected.token(true))
            .put("actualPostID", actual == null ? JSONObject.NULL : actual.token(true));
    }

    private static void progress(String stage, int completed, int total) throws JSONException {
        System.out.println(new JSONObject().put("event", "progress").put("stage", stage)
            .put("completed", completed).put("total", total));
        System.out.flush();
    }

    private static boolean click(AccessibilityNodeInfo node) {
        AccessibilitySession.requireProfile();
        return node.isVisibleToUser() && node.isEnabled()
            && node.performAction(AccessibilityNodeInfo.ACTION_CLICK);
    }

    private static boolean press(UiAutomation automation, AccessibilityNodeInfo node) {
        if (cancelled()) return false;
        // Threads' Post buttons are not marked clickable; on Android 10 ACTION_CLICK on them reports
        // success without posting. Tap it like a finger unless the node itself is clickable.
        if (node.isClickable() && click(node)) return true;
        Rect rect = bounds(node);
        if (!node.isEnabled() || !node.isVisibleToUser() || rect.isEmpty()) return false;
        // The thumb takes a moment to get there: tap where the control is then, not where it was.
        HumanTouch.approach(rect);
        if (cancelled()) return false;
        AccessibilitySession.requireProfile();
        if (!node.refresh()) return false;
        rect = bounds(node);
        if (!node.isEnabled() || !node.isVisibleToUser() || rect.isEmpty()) return false;
        return HumanTouch.tap(automation, rect);
    }

    private static AccessibilityNodeInfo findLabel(AccessibilityNodeInfo node, String... labels) {
        if (node == null || !node.isVisibleToUser()) return null;
        for (String label : labels) {
            if (label.equalsIgnoreCase(string(node.getText())) ||
                    label.equalsIgnoreCase(string(node.getContentDescription()))) return node;
        }
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = findLabel(node.getChild(index), labels);
            if (match != null) return match;
        }
        return null;
    }

    private static JSONObject scroll(UiAutomation automation) throws Exception {
        AccessibilityNodeInfo feed = getFeed(automation);
        if (feed == null) return new JSONObject().put("stopReason", "feed_unavailable");
        return new JSONObject().put("scrolled", swipe(automation, bounds(feed)));
    }

    /**
     * Passes the time between comments like a person: from Home (so new posts load at the top),
     * read each screen for a few seconds, swipe on, and now and then like a post. Runs for
     * "seconds", then reports what it saw. "likeDelay" (ms) carries the gap between likes across
     * passes. Progress "browse_*" and "browsing" stages report completed = posts seen, total = likes.
     */
    private static JSONObject browseFeed(UiAutomation automation, JSONObject request) throws Exception {
        ThreadLocalRandom random = ThreadLocalRandom.current();
        long started = SystemClock.uptimeMillis();
        long end = started + request.getLong("seconds") * 1_000L;
        double likeChance = request.optDouble("likeChance", 0);
        long gapMin = request.optLong("likeGapMin", 60) * 1_000L;
        long gapMax = Math.max(gapMin, request.optLong("likeGapMax", 180) * 1_000L);
        long nextLike = started + Math.max(0, request.optLong("likeDelay", 0));
        LinkedHashSet<String> seen = new LinkedHashSet<>();
        int likes = 0;
        int swipes = 0;
        int refreshes = 0;
        String reason = "time_up";
        boolean needsRefresh = true;
        int screensWithoutNewPosts = 0;
        while (SystemClock.uptimeMillis() < end) {
            if (cancelled()) {
                reason = "cancelled";
                break;
            }
            if (needsRefresh) {
                // Loading new posts can take half a minute; never let it run into the next comment.
                if (refreshes > 0 && end - SystemClock.uptimeMillis() < 40_000) break;
                progress("browse_refreshing", seen.size(), likes);
                JSONObject refresh = refreshFeed(automation);
                String status = refresh.optString("actionStatus");
                if (!status.equals("home_ready")) {
                    if (refreshes == 0) return refresh;
                    reason = status;
                    break;
                }
                refreshes++;
                needsRefresh = false;
                screensWithoutNewPosts = 0;
            }
            AccessibilityNodeInfo feed = getFeed(automation);
            if (feed == null) {
                // A stray tap can open a post or a profile: go back Home once before giving up.
                openFeed(automation);
                feed = getFeed(automation);
                if (feed == null) {
                    reason = "feed_lost";
                    break;
                }
            }
            int seenBefore = seen.size();
            List<Post> visible = visiblePosts(feed);
            for (Post post : visible) {
                if (!post.isReadable() || post.isReply || !seen.add(post.token(true))) continue;
                AccessibilityNodeInfo button = post.controls.get("like");
                if (button == null || liked(button) || SystemClock.uptimeMillis() < nextLike
                        || random.nextDouble() >= likeChance) continue;
                AccessibilityNodeInfo root = threadsRoot(automation);
                if (root == null || !uncovered(automation, root, bounds(button))) continue;
                progress("browse_liking", seen.size(), likes);
                if (!rest(Math.min(end, SystemClock.uptimeMillis() + random.nextLong(600, 1_801)))) break;
                // Set before tapping, so a like Threads did not confirm is not retried right away.
                nextLike = SystemClock.uptimeMillis() + random.nextLong(gapMin, gapMax + 1);
                if (like(automation, post, button).optString("actionStatus").equals("liked")) likes++;
            }
            progress("browsing", seen.size(), likes);
            screensWithoutNewPosts = seen.size() > seenBefore ? 0 : screensWithoutNewPosts + 1;
            if (screensWithoutNewPosts >= 6) {
                // The end of what Threads loaded, or a stuck list: start again from new posts at the top.
                needsRefresh = true;
                continue;
            }
            if (!dwell(visible, end) || SystemClock.uptimeMillis() >= end) continue;
            feed = getFeed(automation);
            if (feed == null) continue;
            if (!swipe(automation, bounds(feed))) {
                reason = cancelled() ? "cancelled" : "scroll_unavailable";
                break;
            }
            swipes++;
            SystemClock.sleep(random.nextLong(220, 421));
        }
        return new JSONObject().put("actionStatus", "browsed").put("stopReason", reason)
            .put("seen", seen.size()).put("likes", likes).put("swipes", swipes).put("refreshes", refreshes)
            .put("nextLikeIn", Math.max(0, nextLike - SystemClock.uptimeMillis()));
    }

    /**
     * The signed-in account: opens the Profile tab, reads the handle under the name ("Username" node)
     * and the display name, then goes back to Home. Changes nothing on the account.
     */
    /** Presses the Profile tab, first leaving a post page or showing a collapsed tab bar if needed. */
    private static boolean openProfileTab(UiAutomation automation) throws Exception {
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (root == null) return false;
        AccessibilityNodeInfo tab = find(root, "barcelona_tab_profile");
        // A post or reply screen hides the tab bar. After a reply Threads can stack two (the post, then its
        // reply list), so go back up to three times until the tab bar shows.
        for (int step = 0; step < 3 && tab == null; step++) {
            AccessibilityNodeInfo back = find(threadsRoot(automation), "navigation_bar_back_button");
            if (back == null || !press(automation, back)) break;
            tab = waitFor(automation, "barcelona_tab_profile");
        }
        if (tab == null && getFeed(automation) != null) {
            // Scrolling down collapses the tab bar; one swipe back up shows it again.
            AccessibilityNodeInfo feed = getFeed(automation);
            if (feed != null && swipe(automation, bounds(feed), false)) tab = waitFor(automation, "barcelona_tab_profile");
        }
        return tab != null && press(automation, tab);
    }

    private static JSONObject readUsername(UiAutomation automation) throws Exception {
        AccessibilityNodeInfo root = threadsRoot(automation);
        for (int attempt = 0; attempt < 25 && root == null; attempt++) {
            SystemClock.sleep(200);
            root = threadsRoot(automation);
        }
        if (root == null) return outcome("threads_unavailable");
        if (!openProfileTab(automation)) return outcome("profile_unavailable").put("screen", screenSummary(automation));
        String handle = "";
        String fullName = "";
        for (int attempt = 0; attempt < 40 && handle.isEmpty(); attempt++) {
            SystemClock.sleep(250);
            AccessibilityNodeInfo profile = find(threadsRoot(automation), "ProfileScreen");
            handle = firstText(find(profile, "Username")).replaceFirst("^@", "").trim();
            fullName = firstText(find(profile, "profile_screen_full_name")).trim();
        }
        AccessibilityNodeInfo home = find(threadsRoot(automation), "barcelona_tab_main_feed");
        if (home != null) press(automation, home);
        if (!handle.matches("[A-Za-z0-9._]{1,30}")) {
            return outcome("username_unavailable").put("text", handle).put("screen", screenSummary(automation));
        }
        return outcome("username_read").put("username", handle).put("fullName", fullName);
    }

    /** Reading time for one screen while browsing; false once Phone Farm cancelled the run. */
    private static boolean dwell(List<Post> posts, long end) {
        int characters = 0;
        for (Post post : posts) {
            for (String text : post.text) characters += text.length();
        }
        ThreadLocalRandom random = ThreadLocalRandom.current();
        long pause = random.nextLong(1_200, 3_501) + Math.min(4_000, characters * 6L);
        // Now and then a post holds attention much longer.
        if (random.nextDouble() < .15) pause += random.nextLong(4_000, 12_001);
        return rest(Math.min(end, SystemClock.uptimeMillis() + pause));
    }

    /** Sleeps until the given uptime in short steps so Stop ends a long pause quickly. */
    private static boolean rest(long until) {
        while (!cancelled()) {
            long left = until - SystemClock.uptimeMillis();
            if (left <= 0) return true;
            SystemClock.sleep(Math.min(250, left));
        }
        return false;
    }

    private static JSONObject refreshFeed(UiAutomation automation) throws Exception {
        progress("opening_home", 0, 0);
        boolean homeTapped = openFeed(automation);
        AccessibilityNodeInfo feed = getFeed(automation);
        if (feed == null) {
            AccessibilityNodeInfo editor = replyEditor(threadsRoot(automation));
            if (editor != null && !editorText(editor).isEmpty()) return outcome("draft_exists");
            return outcome("feed_unavailable").put("screen", screenSummary(automation));
        }
        String before = viewport(feed);
        if (!homeTapped) {
            AccessibilityNodeInfo home = find(threadsRoot(automation), "barcelona_tab_main_feed");
            if (home == null) home = headerHome(find(threadsRoot(automation), "MainFeedScreen"), bounds(feed).top);
            // Threads hides its bottom tabs when scrolling down. Reveal them before
            // selecting Home instead of treating a hidden tab as a loading failure.
            for (int attempt = 0; home == null && attempt < 2; attempt++) {
                feed = getFeed(automation);
                if (feed == null || isFeedAtTop(feed) || !swipe(automation, bounds(feed), false)) break;
                SystemClock.sleep(350);
                home = find(threadsRoot(automation), "barcelona_tab_main_feed");
            }
            if (home == null || !press(automation, home)) return outcome("feed_unavailable").put("screen", screenSummary(automation));
        }
        progress("waiting_feed", 0, 0);
        long started = SystemClock.uptimeMillis();
        // A cold start through the proxy can take a while to fill the feed.
        long deadline = started + 30_000;
        String previous = "";
        int stable = 0;
        boolean loadingSeen = false;
        boolean changed = false;
        while (SystemClock.uptimeMillis() < deadline) {
            SystemClock.sleep(300);
            feed = getFeed(automation);
            if (feed == null) return outcome("feed_unavailable").put("screen", screenSummary(automation));
            boolean loading = loadingAtTop(threadsRoot(automation), bounds(feed));
            loadingSeen |= loading;
            String current = viewport(feed);
            changed |= !current.isEmpty() && !current.equals(before);
            stable = !loading && !current.isEmpty() && current.equals(previous) ? stable + 1 : 0;
            previous = current;
            if (SystemClock.uptimeMillis() - started >= 1_200 && stable >= 3) {
                progress("pausing_feed", 0, 0);
                SystemClock.sleep(ThreadLocalRandom.current().nextLong(800, 1_801));
                feed = getFeed(automation);
                if (feed == null) return outcome("feed_unavailable");
                progress("initial_swipe", 0, 0);
                if (!swipe(automation, bounds(feed), true)) return outcome("refresh_failed").put("screen", screenSummary(automation));
                SystemClock.sleep(ThreadLocalRandom.current().nextLong(300, 601));
                return outcome("home_ready")
                    .put("homeTaps", 1).put("upSwipes", 1).put("pulls", 0)
                    .put("loadingSeen", loadingSeen).put("feedChanged", changed)
                    .put("waitMilliseconds", SystemClock.uptimeMillis() - started);
            }
        }
        return outcome("refresh_timeout").put("loadingSeen", loadingSeen).put("screen", screenSummary(automation));
    }

    /**
     * What is on screen when the feed cannot be used: the app in front, every window, and the
     * view ids and texts of Threads (or whatever covers it), so a failure can be diagnosed from the log.
     */
    private static String screenSummary(UiAutomation automation) {
        StringBuilder out = new StringBuilder();
        AccessibilityNodeInfo active = automation.getRootInActiveWindow();
        out.append("active: ").append(active == null ? "none" : string(active.getPackageName()));
        try {
            for (AccessibilityWindowInfo window : automation.getWindows()) {
                AccessibilityNodeInfo root = window.getRoot();
                out.append("\nwindow type ").append(window.getType()).append(": ")
                    .append(root == null ? "?" : string(root.getPackageName()));
            }
        } catch (RuntimeException ignored) {
        }
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (root == null) root = active;
        LinkedHashSet<String> ids = new LinkedHashSet<>();
        List<String> texts = new ArrayList<>();
        collectScreen(root, ids, texts, 0);
        out.append("\nids: ").append(String.join(", ", ids));
        out.append("\ntexts: ").append(String.join(" / ", texts));
        return out.toString();
    }

    private static void collectScreen(AccessibilityNodeInfo node, LinkedHashSet<String> ids, List<String> texts, int depth) {
        if (node == null || depth > 40 || ids.size() >= 80) return;
        String id = id(node);
        if (!id.isEmpty()) ids.add(id);
        String text = string(node.getText());
        if (text.isEmpty()) text = string(node.getContentDescription());
        if (!text.isEmpty() && texts.size() < 30) {
            text = text.replace('\n', ' ');
            texts.add(text.length() > 60 ? text.substring(0, 60) : text);
        }
        for (int index = 0; index < node.getChildCount(); index++) {
            collectScreen(node.getChild(index), ids, texts, depth + 1);
        }
    }

    /**
     * After Post: wait for the compose screen's navigation transition, then let Threads finish posting
     * before going Home. Threads shows "Posting…" and then "✓ Posted" in a notice at the bottom; once
     * Posted shows, a moment later is enough. Never searches for the posted comment itself.
     */
    private static JSONObject homeAfterPost(UiAutomation automation, JSONObject options) throws Exception {
        boolean captureLink = options.optBoolean("captureLink");
        String linkStatus = captureLink ? "not_posted" : "";
        boolean navigated = false;
        for (int attempt = 0; attempt < 30 && !navigated; attempt++) {
            if (cancelled()) return outcome("cancelled");
            AccessibilityNodeInfo root = threadsRoot(automation);
            AccessibilityNodeInfo editor = replyEditor(root);
            boolean navigationReady = root != null && (editor != null || getFeed(automation) != null
                || find(root, "PermalinkScreen") != null || find(root, "barcelona_tab_main_feed") != null);
            navigated = navigationReady && (editor == null || editorText(editor).isEmpty());
            if (!navigated) SystemClock.sleep(200);
        }
        if (!navigated) return outcome("home_unavailable");
        ThreadLocalRandom random = ThreadLocalRandom.current();
        UploadWatch upload = new UploadWatch();
        progress("post_settling", 0, 0);
        // The reply composer keeps the keyboard up, and it covers Threads' notice at the bottom.
        hideKeyboard(automation);
        // Stay on this screen until Posted (plus a moment), or 10–15 s if the notice does not show here.
        // Copying the link needs the notice's View button, which only shows for a few seconds.
        if (!upload.await(automation, SystemClock.uptimeMillis() + random.nextLong(10_000, 15_001), captureLink)) return outcome("cancelled");
        if (captureLink && upload.posted()) linkStatus = copyPostedLink(automation, options);
        JSONObject home = refreshFeed(automation);
        if (!home.optString("actionStatus").equals("home_ready")) return home.put("upload", upload.json()).put("link", linkStatus).put("linkNote", copyNote);
        progress("home_settling", 0, 0);
        // The notice also shows over the feed: keep watching for Posted here if it has not shown yet.
        boolean settled;
        if (upload.posted()) {
            settled = rest(SystemClock.uptimeMillis() + random.nextLong(3_000, 6_001));
        } else {
            settled = upload.await(automation, SystemClock.uptimeMillis() + random.nextLong(10_000, 15_001), captureLink);
            if (settled && captureLink && upload.posted()) {
                linkStatus = copyPostedLink(automation, options);
                home = refreshFeed(automation);
                settled = rest(SystemClock.uptimeMillis() + random.nextLong(3_000, 6_001));
            }
        }
        if (!settled) return outcome("cancelled");
        return home.put("upload", upload.json()).put("link", linkStatus).put("linkNote", copyNote);
    }

    /**
     * Copies the link of the comment just posted to the clipboard (Phone Farm reads it from there):
     * View on the "Posted" notice opens the comment, its Share > Link copies the URL. Our comment is
     * found by its author (when known) and the end of its text. Changes nothing on the account.
     */
    private static String copyPostedLink(UiAutomation automation, JSONObject options) throws Exception {
        String author = options.optString("author");
        String snippet = options.optString("snippet");
        // View on the notice opens the new comment; without it, the comment is usually right below the
        // post just replied to, on the page we are on.
        AccessibilityNodeInfo view = postedNoticeView(automation);
        if (view != null && press(automation, view)) SystemClock.sleep(1_200);
        Post mine = null;
        for (int attempt = 0; attempt < 30 && mine == null; attempt++) {
            if (attempt > 0) SystemClock.sleep(250);
            AccessibilityNodeInfo list = find(find(threadsRoot(automation), "PermalinkScreen"), "IgLazyColumn");
            if (list == null) {
                if (view == null && attempt >= 3) break; // no post page here: try the profile instead
                continue;
            }
            List<Post> own = new ArrayList<>();
            Post byText = null;
            for (Post post : visiblePosts(list)) {
                if (!author.isEmpty() && !post.author.equals(author)) continue;
                own.add(post);
                // Gboard can still change a word, so the text only picks between several of our replies.
                if (byText == null && !snippet.isEmpty() && postText(post).contains(snippet)) byText = post;
            }
            Post candidate = byText;
            if (candidate == null && !author.isEmpty() && own.size() == 1) candidate = own.get(0);
            // Share on a reply that never uploaded copies the post it answers, not the reply.
            if (candidate != null && candidate.uploadFailed) return "upload_failed";
            if (candidate != null && candidate.controls.get("share") != null) {
                mine = candidate;
            } else if (candidate != null || attempt % 6 == 5) {
                // The new reply often sits at the bottom with its Share button below the screen.
                swipe(automation, bounds(list), true);
                SystemClock.sleep(600);
            }
        }
        if (mine != null) return copyShareLink(automation, mine, view != null ? "view_page" : "page");
        // Threads sometimes says Posted only in a system notification (no View button), and replying from
        // the feed leaves no post page open. The new reply is then the newest one on the profile's Replies tab.
        if (!author.isEmpty()) return copyFromProfileReplies(automation, author, snippet, options.optInt("maxAgeMinutes", 5));
        return view == null ? "no_view" : "own_post_not_found";
    }

    private static String postText(Post post) {
        return String.join("\n", post.text).replace('\u00a0', ' ');
    }

    /** Where the last link came from (page, author, age), returned with it so a wrong link can be traced. */
    private static String copyNote = "";

    /** Taps Share on `post`, then Copy link; the link lands on this Android user's clipboard. */
    private static String copyShareLink(UiAutomation automation, Post post, String where) throws Exception {
        AccessibilityNodeInfo share = post.controls.get("share");
        if (share == null || !share.refresh()) return "share_unavailable";
        Rect at = bounds(share);
        copyNote = where + " " + (post.author.isEmpty() ? "·tail" : post.author) + "@" + (post.timeLabel.isEmpty() ? "?" : post.timeLabel)
            + " header=" + post.headerTop + " share=" + at.top;
        // The Share button of this post sits under its own header; one above it belongs to the post this reply answers.
        if (post.headerTop >= 0 && at.top <= post.headerTop) return "share_not_own";
        if (!press(automation, share)) return "share_unavailable";
        // The sheet slides up: tap "Copy link"/"Link" only once its button holds still, on the whole button (icon
        // and label), and tap again if the sheet is still open afterwards (copying twice is harmless).
        for (int tap = 0; tap < 2; tap++) {
            AccessibilityNodeInfo link = settledShareLink(automation);
            if (link == null) break;
            if (!press(automation, link)) break;
            for (int wait = 0; wait < 10; wait++) {
                SystemClock.sleep(200);
                if (shareLinkButton(threadsRoot(automation)) == null) return "copied";
            }
        }
        if (shareLinkButton(threadsRoot(automation)) != null) back(automation);
        // Phone Farm compares the clipboard before and after, so a tap that did not copy is still caught there.
        return "copied";
    }

    private static AccessibilityNodeInfo shareLinkButton(AccessibilityNodeInfo root) {
        AccessibilityNodeInfo label = findLabel(root, "Copy link", "Link", "Sao chép liên kết", "Liên kết");
        if (label == null) return null;
        // The label sits under its icon; the clickable parent is the whole button.
        AccessibilityNodeInfo node = label;
        for (int level = 0; level < 3 && node != null && !node.isClickable(); level++) node = node.getParent();
        return node != null && node.isClickable() ? node : label;
    }

    private static AccessibilityNodeInfo settledShareLink(UiAutomation automation) {
        Rect last = null;
        for (int attempt = 0; attempt < 25; attempt++) {
            SystemClock.sleep(200);
            AccessibilityNodeInfo button = shareLinkButton(threadsRoot(automation));
            if (button == null) { last = null; continue; }
            Rect now = bounds(button);
            if (last != null && last.equals(now) && !now.isEmpty()) return button;
            last = now;
        }
        return null;
    }

    /** A post's age label from its header ("now", "45s", "3m" …) of at most `minutes`. */
    private static boolean postedWithin(String label, int minutes) {
        String text = label.trim().toLowerCase(Locale.ROOT);
        if (text.matches("now|just now|vừa xong|bây giờ")) return true;
        java.util.regex.Matcher age = java.util.regex.Pattern.compile("(\\d+)\\s*(s|giây|m|phút|h|giờ)").matcher(text);
        if (!age.matches()) return false;
        int value = Integer.parseInt(age.group(1));
        String unit = age.group(2);
        if (unit.equals("s") || unit.equals("giây")) return true;
        if (unit.equals("m") || unit.equals("phút")) return value <= minutes;
        return value * 60 <= minutes;
    }

    /**
     * Profile → Replies, then this account's newest reply: only one posted within `maxAgeMinutes` (promotions
     * share most of their wording, so an older reply must never be taken), preferring the one whose text ends
     * like the reply just sent. Copies its link; the caller goes back to Home afterwards.
     */
    private static String copyFromProfileReplies(UiAutomation automation, String author, String snippet, int maxAgeMinutes) throws Exception {
        if (!openProfileTab(automation)) return "profile_unavailable";
        AccessibilityNodeInfo replies = null;
        for (int attempt = 0; attempt < 30 && replies == null; attempt++) {
            SystemClock.sleep(250);
            AccessibilityNodeInfo profile = find(threadsRoot(automation), "ProfileScreen");
            replies = findLabel(profile, "Replies", "Câu trả lời", "Trả lời");
        }
        if (replies == null) return "replies_tab_unavailable";
        // The label itself is not clickable; its tab header is.
        AccessibilityNodeInfo tab = replies;
        while (tab != null && !tab.isClickable() && !id(tab).equals("TabHeaderItem")) tab = tab.getParent();
        if (!press(automation, tab != null ? tab : replies)) return "replies_tab_unavailable";
        SystemClock.sleep(1_500);
        boolean continuing = false;
        String lastSeen = "";
        for (int attempt = 0; attempt < 24; attempt++) {
            if (attempt > 0) SystemClock.sleep(400);
            AccessibilityNodeInfo profile = find(threadsRoot(automation), "ProfileScreen");
            // A new account's profile (follow suggestions under the header) has no IgLazyColumn: its rows hang
            // directly under the profile screen.
            AccessibilityNodeInfo list = find(profile, "IgLazyColumn");
            if (list == null) list = profile;
            if (list == null) { lastSeen = "no_profile_screen"; continue; }
            Post newest = null;
            Post byText = null;
            boolean ownSeen = false;
            List<Post> visible = visiblePosts(list, true);
            Post top = visible.isEmpty() ? null : visible.get(0);
            boolean topIsTail = top != null && top.author.isEmpty();
            // A reply with long text and three photos is taller than the screen: once its header (author, age) has
            // been seen and scrolled off, the rows at the top without a header are the rest of that reply.
            StringBuilder seen = new StringBuilder();
            for (Post post : visible) {
                seen.append(post.author.isEmpty() ? "·tail" : post.author).append('@').append(post.timeLabel.isEmpty() ? "?" : post.timeLabel)
                    .append(post.controls.get("share") != null ? "+share" : "").append(' ');
            }
            lastSeen = seen.toString().trim();
            if (continuing && topIsTail && top.controls.get("share") != null) return copyShareLink(automation, top, "replies_tail");
            if (!topIsTail) continuing = false;
            for (Post post : visible) {
                if (!post.author.equals(author)) continue;
                ownSeen = true;
                if (!postedWithin(post.timeLabel, maxAgeMinutes)) continue;
                if (newest == null) newest = post;
                if (byText == null && !snippet.isEmpty() && postText(post).contains(snippet)) byText = post;
            }
            Post mine = byText != null ? byText : newest;
            if (mine == null) {
                // A reply that failed to upload has no age and sits above the posted ones; an older failed reply
                // must not stand for this one, so its text has to end like the reply just sent.
                for (Post post : visible) {
                    if (post.author.equals(author) && post.uploadFailed && !snippet.isEmpty() && postText(post).contains(snippet)) return "upload_failed";
                }
            }
            if (mine != null && mine.uploadFailed) return "upload_failed";
            if (mine != null && mine.controls.get("share") != null) return copyShareLink(automation, mine, "replies");
            if (mine != null) continuing = true;
            // The header and our first reply sit low on the page: scroll until its Share button shows.
            if (attempt % 3 == 2 || mine != null || !ownSeen) swipe(automation, bounds(profile), true);
            if (attempt >= 12 && ownSeen && mine == null) break; // only older replies here
        }
        return "own_post_not_found [" + lastSeen + "]";
    }

    /** The View button next to "Posted" on Threads' notice, while it shows. */
    private static AccessibilityNodeInfo postedNoticeView(UiAutomation automation) {
        for (int attempt = 0; attempt < 12; attempt++) {
            try {
                for (AccessibilityWindowInfo window : automation.getWindows()) {
                    AccessibilityNodeInfo root = window.getRoot();
                    if (root == null || root.getPackageName() == null || !PACKAGE.contentEquals(root.getPackageName())) continue;
                    AccessibilityNodeInfo posted = findLabel(root, "Posted", "Đã đăng");
                    for (AccessibilityNodeInfo box = posted == null ? null : posted.getParent(); box != null; box = box.getParent()) {
                        AccessibilityNodeInfo view = findLabel(box, "View", "Xem");
                        if (view != null) return view;
                        if (box.getChildCount() > 6) break;
                    }
                }
            } catch (RuntimeException ignored) {
            }
            SystemClock.sleep(150);
        }
        return null;
    }

    private static void back(UiAutomation automation) {
        AccessibilitySession.requireProfile();
        automation.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK);
        SystemClock.sleep(400);
    }

    /**
     * Threads keeps what was typed for a post when a reply fails (text and photos). Reopening that post then shows
     * the old draft, which cannot be emptied like plain text once it holds photos. Closes the full reply screen and
     * answers "Don't save"; nothing is posted. A screen that is not the full reply screen is left alone.
     */
    private static JSONObject discardDraft(UiAutomation automation) throws Exception {
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (!fullReplyScreen(root)) return outcome("draft_not_open");
        AccessibilityNodeInfo close = find(root, "navigation_bar_back_button");
        if (close == null || !press(automation, close)) return outcome("control_unavailable");
        for (int attempt = 0; attempt < 16; attempt++) {
            SystemClock.sleep(250);
            root = threadsRoot(automation);
            AccessibilityNodeInfo discard = find(root, "igds_alert_dialog_secondary_button");
            if (discard == null) discard = findLabel(root, "Don't save", "Don\u2019t save", "Don't Save", "Không lưu", "Xóa bản nháp");
            if (discard != null) {
                if (!press(automation, discard)) return outcome("control_unavailable");
                SystemClock.sleep(700);
                return outcome("draft_discarded");
            }
            // An empty draft closes without asking.
            if (!fullReplyScreen(root)) return outcome("draft_discarded");
        }
        return outcome("control_unavailable");
    }

    /**
     * After a reply that could not be typed: closes a dialog (OK) and empties the post page's reply box, so
     * no half-typed draft stays behind. Only the box's text changes; nothing is posted.
     */
    private static JSONObject clearReply(UiAutomation automation) throws Exception {
        AccessibilityNodeInfo ok = findLabel(threadsRoot(automation), "OK");
        if (ok != null) {
            press(automation, ok);
            SystemClock.sleep(400);
        }
        AccessibilityNodeInfo detail = find(threadsRoot(automation), "PermalinkScreen");
        AccessibilityNodeInfo editor = replyEditor(threadsRoot(automation));
        if (editor == null) editor = findEditable(find(detail, "permalink_inline_composer"));
        if (editor == null) return outcome("composer_unavailable");
        if (!editorText(editor).isEmpty()) setText(editor, "");
        SystemClock.sleep(300);
        editor.refresh();
        return outcome(editorText(editor).isEmpty() ? "cleared" : "not_cleared");
    }

    /**
     * True on a post's own page whose reply box says "Reply to <author>". Before it is focused the box's
     * label can use a non-breaking space, so spaces are normalised; after focusing, replyContext checks it.
     */
    private static boolean replyBoxFor(UiAutomation automation, String author) {
        AccessibilityNodeInfo detail = find(threadsRoot(automation), "PermalinkScreen");
        if (detail == null || find(detail, "permalink_inline_composer") == null) return false;
        return hasLabel(detail, new String[] {"reply to " + author, "replying to @" + author, "trả lời " + author}, 0);
    }

    /**
     * Any node whose text or description contains one of `needles` (lower case, spaces normalised). The reply
     * box's placeholder reports itself as not visible, so visibility is not required (callers pass one screen).
     */
    private static boolean hasLabel(AccessibilityNodeInfo node, String[] needles, int depth) {
        if (node == null || depth > 60) return false;
        for (CharSequence value : new CharSequence[] {node.getText(), node.getContentDescription()}) {
            String label = string(value).replace('\u00a0', ' ').replace('\u202f', ' ').toLowerCase(Locale.ROOT);
            if (label.isEmpty() || label.length() > 120) continue;
            for (String needle : needles) if (label.contains(needle.toLowerCase(Locale.ROOT))) return true;
        }
        for (int index = 0; index < node.getChildCount(); index++) {
            if (hasLabel(node.getChild(index), needles, depth + 1)) return true;
        }
        return false;
    }

    /**
     * After Phone Farm opened a post link: finds the linked post by its author (the link names it; a reply
     * shows inside its thread), opens its own page so the reply goes to that post and not the thread's
     * first post, and prepares the reply box exactly like a feed reply.
     */
    private static JSONObject openLinkTarget(UiAutomation automation, JSONObject request) throws Exception {
        String author = request.getString("author");
        Post match = null;
        for (int attempt = 0; attempt < 48 && match == null; attempt++) {
            SystemClock.sleep(250);
            AccessibilityNodeInfo detail = find(threadsRoot(automation), "PermalinkScreen");
            AccessibilityNodeInfo list = detail != null ? find(detail, "IgLazyColumn") : getFeed(automation);
            if (list == null) continue;
            for (Post post : visiblePosts(list)) {
                if (post.author.equals(author) && post.isReadable()) {
                    match = post;
                    break;
                }
            }
            // Further down the opened thread, a few small swipes.
            if (match == null && attempt % 12 == 11) swipe(automation, bounds(list), true);
        }
        if (match == null) return outcome("not_found").put("screen", screenSummary(automation));
        // On the feed (or another post's page): open this post's own page first.
        if (!replyBoxFor(automation, author)) {
            if (match.body == null || !click(match.body)) return outcome("control_unavailable").put("screen", screenSummary(automation));
            boolean opened = false;
            for (int attempt = 0; attempt < 20 && !opened; attempt++) {
                SystemClock.sleep(250);
                opened = replyBoxFor(automation, author);
            }
            if (!opened) return outcome("target_changed").put("screen", screenSummary(automation));
        }
        // The page's own reply box says "Reply to <author>": reply there (the post's own Reply button can be
        // below the screen under its photos). The box is checked again before Post, as for feed replies.
        AccessibilityNodeInfo detail = find(threadsRoot(automation), "PermalinkScreen");
        AccessibilityNodeInfo editor = find(detail, "permalink_inline_composer");
        if (editor == null) return outcome("composer_unavailable");
        if (!editorText(editor).isEmpty()) return outcome("draft_exists");
        progress("opening_composer", 0, 0);
        if (!press(automation, editor)) return outcome("control_unavailable");
        for (int attempt = 0; attempt < 12; attempt++) {
            SystemClock.sleep(180);
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (fullReplyScreen(root)) return prepareFullReply(automation, match);
            detail = find(root, "PermalinkScreen");
            editor = find(detail, "permalink_inline_composer");
            if (editor == null) continue;
            if (!editorText(editor).isEmpty()) return outcome("draft_exists");
            String context = replyContext(detail, author);
            showKeyboard(automation, editor);
            return outcome("reply_ready").put("target", context != null ? context : author).put("author", author)
                .put("composer", "inline").put("postID", match.token(true));
        }
        return outcome("composer_unavailable");
    }

    /**
     * Follows Threads' "Posting…" / "✓ Posted" notice, and Android's own upload notification, from the
     * moment Post was tapped, for at most two minutes (three photos through a slow proxy can take over one).
     */
    private static final class UploadWatch {
        private final long started = SystemClock.uptimeMillis();
        private final long cap = started + 120_000;
        private boolean postingSeen;
        private boolean failedSeen;
        private boolean termsAccepted;
        private long postedAt = -1;
        private String state = "";
        /** Short texts about posting that were on screen, so a missed notice can be found in the log. */
        private final LinkedHashSet<String> notices = new LinkedHashSet<>();

        boolean posted() { return postedAt >= 0; }

        /**
         * Returns 2–4 s after Posted shows; otherwise once nothing is posting any more and `fallback` has
         * passed, or at the cap. False once Phone Farm cancelled the run.
         */
        boolean await(UiAutomation automation, long fallback, boolean returnOnPosted) throws JSONException {
            long settle = ThreadLocalRandom.current().nextLong(2_000, 4_001);
            while (true) {
                if (cancelled()) return false;
                // Threads posts the reply once the terms are accepted; it shows them only to a first-time user.
                if (acceptMetaAITerms(automation)) {
                    termsAccepted = true;
                    progress("meta_ai_terms", 0, 0);
                    SystemClock.sleep(800);
                }
                String current = uploadState(automation, notices);
                if (current.equals("failed")) {
                    failedSeen = true;
                    current = "";
                }
                // Android's notification only counts as done after this upload was seen in progress, so a
                // "posted" left over from an earlier comment cannot end the wait early.
                if (current.equals("posted_system")) current = postingSeen ? "posted" : "";
                if (current.equals("posting") && !state.equals("posting")) progress("post_uploading", 0, 0);
                if (current.equals("posted") && postedAt < 0) {
                    postedAt = SystemClock.uptimeMillis();
                    progress("post_done", 0, 0);
                }
                state = current;
                postingSeen |= state.equals("posting");
                long now = SystemClock.uptimeMillis();
                if (postedAt >= 0 && (returnOnPosted || now >= postedAt + settle)) return true;
                if (postedAt < 0 && !state.equals("posting") && now >= fallback) return true;
                if (now >= cap) return true;
                SystemClock.sleep(300);
            }
        }

        JSONObject json() throws JSONException {
            return new JSONObject().put("postingSeen", postingSeen).put("postedSeen", posted())
                .put("failedSeen", failedSeen && !posted()).put("termsAccepted", termsAccepted)
                .put("notices", new JSONArray(notices))
                .put("stillPosting", !posted() && state.equals("posting"))
                .put("waitMilliseconds", (posted() ? postedAt : SystemClock.uptimeMillis()) - started);
        }
    }

    /**
     * The first time an account tags Meta AI, Threads holds the reply behind "Agree to Meta AI terms"
     * with a Continue button. The account owner chose to accept it automatically. True when pressed.
     */
    private static boolean acceptMetaAITerms(UiAutomation automation) {
        AccessibilityNodeInfo root = threadsRoot(automation);
        if (findLabel(root, "Agree to Meta AI terms", "Đồng ý với điều khoản của Meta AI", "Đồng ý điều khoản Meta AI") == null) return false;
        AccessibilityNodeInfo button = findLabel(root, "Continue", "Tiếp tục");
        return button != null && press(automation, button);
    }

    /** "posting" while Threads shows its upload notice, "posted" once it says the post went out, else "". */
    private static String uploadState(UiAutomation automation, LinkedHashSet<String> notices) {
        String state = "";
        try {
            for (AccessibilityWindowInfo window : automation.getWindows()) {
                AccessibilityNodeInfo root = window.getRoot();
                if (root == null) continue;
                String found = uploadNotice(root, 0, notices, window.getType() + ":" + string(root.getPackageName()));
                if (found.equals("posting")) return found;
                if (found.equals("posted") || ((found.equals("posted_system") || found.equals("failed")) && (state.isEmpty() || state.equals("failed")))) state = found;
            }
        } catch (RuntimeException ignored) {
        }
        return state;
    }

    /** "Your thread failed to upload." and its kin: shown under a reply that Threads never managed to post. */
    private static boolean uploadFailedLabel(String text) {
        String label = text.toLowerCase(Locale.ROOT);
        if (label.isEmpty() || label.length() > 80) return false;
        return label.contains("failed to upload") || label.contains("upload failed") || label.contains("couldn't upload")
            || label.contains("couldn\u2019t upload") || label.contains("could not upload") || label.contains("không tải lên được")
            || label.contains("tải lên không thành công") || label.contains("chưa tải lên được");
    }

    /** Searches the whole tree: Compose nests the notice deeply, under containers that can report not visible. */
    private static String uploadNotice(AccessibilityNodeInfo node, int depth, LinkedHashSet<String> notices, String window) {
        if (node == null || depth > 120) return "";
        String state = "";
        for (CharSequence value : new CharSequence[] {node.getText(), node.getContentDescription()}) {
            String text = string(value);
            String label = text.toLowerCase(Locale.ROOT);
            if (label.isEmpty() || label.length() > 60) continue;
            boolean header = label.endsWith(" posted") || label.endsWith(" đã đăng");
            if (!header && (label.contains("post") || label.contains("đăng") || label.equals("view") || label.equals("xem")) && notices.size() < 20) {
                notices.add(window + (node.isVisibleToUser() ? " " : " (ẩn) ") + text.replace('\n', ' '));
            }
            if (!node.isVisibleToUser()) continue;
            // "Reply not posted" / "Couldn't post" contain "post(ed)" too: they mean the upload failed.
            boolean failed = label.contains("not posted") || label.contains("couldn't post") || label.contains("could not post")
                || label.contains("không đăng được") || label.contains("chưa đăng") || uploadFailedLabel(label);
            // Android's status bar: "Threads notification: Reply posting…", later "…: Reply posted!".
            if (label.startsWith("threads notification:") || label.startsWith("thông báo threads:")) {
                if (failed) { if (state.isEmpty()) state = "failed"; continue; }
                if (label.contains("posting") || label.contains("đang đăng")) return "posting";
                if (label.contains("posted") || label.contains("đã đăng")) state = state.equals("posted") ? state : "posted_system";
                continue;
            }
            if (failed && label.length() <= 40) { if (state.isEmpty()) state = "failed"; continue; }
            if (label.startsWith("posting") || label.startsWith("đang đăng") || label.startsWith("uploading")
                    || label.startsWith("đang tải lên")) return "posting";
            // Whole labels only: post headers read "<author> posted".
            if (label.matches("(posted|đã đăng)[.!…]*")) state = "posted";
        }
        for (int index = 0; index < node.getChildCount(); index++) {
            String found = uploadNotice(node.getChild(index), depth + 1, notices, window);
            if (found.equals("posting")) return found;
            if (found.equals("posted") || ((found.equals("posted_system") || found.equals("failed")) && (state.isEmpty() || state.equals("failed")))) state = found;
        }
        return state;
    }

    private static boolean cancelled() {
        String marker = System.getenv("CLASSPATH");
        return marker != null && !new File(marker).exists();
    }

    private static String viewport(AccessibilityNodeInfo feed) throws Exception {
        StringBuilder result = new StringBuilder();
        for (Post post : visiblePosts(feed)) {
            if (post.isReadable()) result.append(post.token(true)).append("\n");
            if (result.length() > 90) break;
        }
        return result.toString();
    }

    private static boolean isFeedAtTop(AccessibilityNodeInfo feed) {
        return findLabel(feed, "What’s new?", "What's new?", "Có gì mới?", "Bạn đang nghĩ gì?") != null;
    }

    private static AccessibilityNodeInfo headerHome(AccessibilityNodeInfo node, int feedTop) {
        if (node == null || !node.isVisibleToUser()) return null;
        // The Threads wordmark acts as Home when the bottom bar is collapsed.
        // Accessibility labels its artwork ProgressBar; the sibling button is
        // bounded to the same header area, above the feed.
        if (string(node.getClassName()).contains("ProgressBar") && bounds(node).bottom <= feedTop) {
            AccessibilityNodeInfo parent = node.getParent();
            if (parent != null) {
                for (int index = 0; index < parent.getChildCount(); index++) {
                    AccessibilityNodeInfo button = parent.getChild(index);
                    if (button != null && button.isVisibleToUser() && button.isEnabled()
                            && string(button.getClassName()).equals("android.widget.Button")
                            && bounds(button).bottom <= feedTop) return button;
                }
            }
        }
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo home = headerHome(node.getChild(index), feedTop);
            if (home != null) return home;
        }
        return null;
    }

    private static boolean loadingAtTop(AccessibilityNodeInfo node, Rect feed) {
        if (node == null || !node.isVisibleToUser()) return false;
        String label = string(node.getContentDescription()).toLowerCase(Locale.ROOT);
        Rect rect = bounds(node);
        // Threads exposes its static wordmark as a ProgressBar above the feed.
        // Only count a spinner inside the feed, or an explicit refresh label.
        boolean indicator = (string(node.getClassName()).contains("ProgressBar") && rect.bottom > feed.top)
            || label.equals("refreshing") || label.equals("đang làm mới");
        if (indicator && rect.top < feed.top + feed.height() / 4) return true;
        for (int index = 0; index < node.getChildCount(); index++) {
            if (loadingAtTop(node.getChild(index), feed)) return true;
        }
        return false;
    }

    private static JSONObject read(UiAutomation automation, int limit) throws Exception {
        Map<String, Post> posts = new LinkedHashMap<>();
        long deadline = SystemClock.uptimeMillis() + (limit == LIMIT ? 34_000 : limit * 5_000L);
        int maxSwipes = limit == LIMIT ? MAX_SWIPES : AUTO_MAX_SWIPES;
        String reason = "swipe_limit";
        int swipes = 0;
        int scansWithoutNewPosts = 0;
        progress("reading", 0, limit);
        while (true) {
            AccessibilityNodeInfo feed = getFeed(automation);
            if (feed == null) {
                AccessibilityNodeInfo editor = replyEditor(threadsRoot(automation));
                reason = editor != null && !editorText(editor).isEmpty() ? "draft_exists" : "feed_unavailable";
                break;
            }
            int previousCount = posts.size();
            List<Post> visible = visiblePosts(feed);
            for (Post post : visible) {
                if (!post.isReadable() || post.isReply) continue;
                String key = post.author + "\n" + (post.text.isEmpty() ? post.media : post.text);
                Post existing = posts.get(key);
                if (existing == null) posts.put(key, post);
                else existing.merge(post);
                if (posts.size() >= limit) break;
            }
            progress("reading", posts.size(), limit);
            if (posts.size() == limit) {
                reason = "limit_reached";
                break;
            }
            scansWithoutNewPosts = posts.size() > previousCount ? 0 : scansWithoutNewPosts + 1;
            if (scansWithoutNewPosts >= 5) {
                reason = "no_new_posts";
                break;
            }
            if (swipes == maxSwipes) break;
            pauseToRead(visible);
            if (SystemClock.uptimeMillis() >= deadline) {
                reason = "time_limit";
                break;
            }
            // Recheck the active window after the reading pause before injecting a gesture.
            feed = getFeed(automation);
            if (feed == null) {
                reason = "feed_unavailable";
                break;
            }
            if (!swipe(automation, bounds(feed))) {
                reason = "scroll_unavailable";
                break;
            }
            swipes++;
            progress("swiping", posts.size(), limit);
            SystemClock.sleep(ThreadLocalRandom.current().nextLong(220, 421));
        }
        JSONArray items = new JSONArray();
        for (Post post : posts.values()) items.put(post.json());
        return new JSONObject().put("requested", limit).put("count", posts.size())
            .put("swipes", swipes).put("stopReason", reason).put("posts", items);
    }

    private static AccessibilityNodeInfo getFeed(UiAutomation automation) {
        return find(find(threadsRoot(automation), "MainFeedScreen"), "IgLazyColumn");
    }

    private static boolean openFeed(UiAutomation automation) {
        int backs = 0;
        for (int attempt = 0; attempt < 25 && getFeed(automation) == null; attempt++) {
            AccessibilityNodeInfo root = threadsRoot(automation);
            if (root == null) {
                SystemClock.sleep(200);
                continue;
            }
            // Wait for a temporarily missing list instead of tapping Home and refreshing.
            if (find(root, "MainFeedScreen") != null) {
                waitFor(automation, "IgLazyColumn");
                return false;
            }
            AccessibilityNodeInfo editor = replyEditor(root);
            if (editor == null && fullReplyScreen(root)) {
                hideKeyboard(automation);
                waitFor(automation, "new_thread_screen_composer");
                continue;
            }
            if (editor != null) {
                if (!editorText(editor).isEmpty()) return false;
                AccessibilityNodeInfo back = find(root, "navigation_bar_back_button");
                if (back == null || !press(automation, back)) {
                    AccessibilitySession.requireProfile();
                    automation.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK);
                }
                // Wait for the transition so another Back cannot close the app.
                waitFor(automation, "MainFeedScreen");
                continue;
            }
            AccessibilityNodeInfo home = find(root, "barcelona_tab_main_feed");
            if (home != null && press(automation, home)) {
                waitFor(automation, "MainFeedScreen");
                return true;
            }
            // A page opened over the tabs (Edit profile, Edit bio left by a failed profile update, someone's
            // profile…) has no tab bar: go back, dropping unsaved edits, until the tabs show.
            if (home == null && attempt >= 2 && backs < 4) {
                AccessibilityNodeInfo discard = findLabel(root, "Discard", "Discard changes", "Don't save", "Don\u2019t save",
                    "Không lưu", "Bỏ thay đổi", "Hủy thay đổi");
                if (discard == null || !press(automation, discard)) {
                    AccessibilityNodeInfo back = find(root, "navigation_bar_back_button");
                    if (back == null || !press(automation, back)) {
                        AccessibilitySession.requireProfile();
                        automation.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK);
                    }
                }
                backs++;
                SystemClock.sleep(700);
                continue;
            }
            SystemClock.sleep(180);
        }
        return false;
    }

    private static AccessibilityNodeInfo threadsRoot(UiAutomation automation) {
        AccessibilityNodeInfo root = automation.getRootInActiveWindow();
        if (root != null && root.getPackageName() != null && PACKAGE.contentEquals(root.getPackageName())) return root;
        // After keys are tapped, Android 10 can make the keyboard the active window while Threads
        // stays on screen underneath; use Threads' application window in that case.
        for (AccessibilityWindowInfo window : automation.getWindows()) {
            if (window.getType() != AccessibilityWindowInfo.TYPE_APPLICATION) continue;
            AccessibilityNodeInfo candidate = window.getRoot();
            if (candidate != null && candidate.getPackageName() != null && PACKAGE.contentEquals(candidate.getPackageName())) {
                return candidate;
            }
        }
        return null;
    }

    private static List<Post> visiblePosts(AccessibilityNodeInfo feed) {
        return visiblePosts(feed, false);
    }

    /**
     * `keepHeaderless`: rows above the first header (the end of a post whose header has scrolled off) are returned as
     * a post with no author, so a post taller than the screen can still be read at its bottom.
     */
    private static List<Post> visiblePosts(AccessibilityNodeInfo feed, boolean keepHeaderless) {
        List<AccessibilityNodeInfo> rows = new ArrayList<>();
        collectRows(feed, rows);
        // Threads exposes header rows separately and not always in visual order.
        rows.sort(Comparator.comparingInt(row -> bounds(row).top));
        List<Post> posts = new ArrayList<>();
        Post post = null;
        for (AccessibilityNodeInfo row : rows) {
            AccessibilityNodeInfo header = find(row, "feed_post_header");
            if (header != null) {
                post = new Post();
                post.headerTop = bounds(header).top;
                readHeader(header, post);
                post.isReply = isReplyHeader(header, post.author, bounds(feed));
                posts.add(post);
            } else if (post != null) {
                readRow(row, post);
            } else if (keepHeaderless) {
                post = new Post();
                posts.add(post);
                readRow(row, post);
            }
        }
        return posts;
    }

    private static void collectRows(AccessibilityNodeInfo node, List<AccessibilityNodeInfo> rows) {
        if (node == null || !node.isVisibleToUser()) return;
        if (id(node).equals("FeedPostRow")) {
            rows.add(node);
            return;
        }
        for (int index = 0; index < node.getChildCount(); index++) collectRows(node.getChild(index), rows);
    }

    private static void readHeader(AccessibilityNodeInfo node, Post post) {
        if (node == null || !node.isVisibleToUser()) return;
        String label = string(node.getContentDescription());
        if (post.author.isEmpty()) {
            String author = label.endsWith(" posted") ? label.substring(0, label.length() - 7) : label;
            if (author.matches("[a-zA-Z0-9_.]+") && !author.equals("Verified")) post.author = author;
        }
        if (post.timeLabel.isEmpty() && label.matches("(?iu)\\d+\\s*(s|m|h|d|w|giây|phút|giờ|ngày|tuần)|now|just now|vừa xong")) {
            post.timeLabel = label;
        }
        for (int index = 0; index < node.getChildCount(); index++) readHeader(node.getChild(index), post);
    }

    private static boolean isReplyHeader(AccessibilityNodeInfo node, String author, Rect container) {
        if (node == null || !node.isVisibleToUser()) return false;
        String label = string(node.getContentDescription()).trim();
        String lower = label.toLowerCase(Locale.ROOT);
        if (lower.startsWith("replying to ") || lower.contains(" replied to ")
                || lower.startsWith("đang trả lời ") || lower.contains(" đã trả lời ")) return true;
        // Inline replies are separate FeedPostRows too, but their author/avatar
        // are indented one level. Do not confuse their text with another root post.
        if (string(node.getClassName()).equals("android.widget.Button") && label.equals(author)
                && bounds(node).left > container.left + container.width() / 5) return true;
        for (int index = 0; index < node.getChildCount(); index++) {
            if (isReplyHeader(node.getChild(index), author, container)) return true;
        }
        return false;
    }

    private static void readRow(AccessibilityNodeInfo node, Post post) {
        if (node == null || !node.isVisibleToUser()) return;
        String id = id(node);
        String label = string(node.getContentDescription());
        if (uploadFailedLabel(string(node.getText()))) post.uploadFailed = true;
        if (id.equals("feed_post_text")) {
            String text = postContent(firstText(node));
            if (!text.isEmpty()) post.text.add(text);
            if (node.isClickable()) post.body = node;
            else if (node.getParent() != null && node.getParent().isClickable()) post.body = node.getParent();
            return;
        }
        if (id.startsWith("feed_post_ufi_") && id.endsWith("_button") && !label.isEmpty()) {
            String type = id.substring("feed_post_ufi_".length(), id.length() - "_button".length());
            post.engagement.put(type, label);
            post.controls.put(type, node);
            // The count Threads shows next to the icon, in the label ("Like, 12") or as the button's text ("12").
            Integer count = displayedCount(label);
            if (count == null) count = displayedCount(firstText(node));
            if (count != null) post.counts.put(type, count);
        } else if (id.startsWith("feed_post_ufi_") && (id.endsWith("_count") || id.endsWith("_text"))) {
            String type = id.substring("feed_post_ufi_".length(), id.lastIndexOf('_'));
            Integer count = displayedCount(firstText(node));
            if (count == null) count = displayedCount(label);
            if (count != null && !post.counts.containsKey(type)) post.counts.put(type, count);
        }
        switch (label.toLowerCase(Locale.ROOT)) {
            case "photo preview":
            case "xem trước ảnh":
                post.media.add("photo");
                break;
            case "video preview":
            case "xem trước video":
                post.media.add("video");
                break;
        }
        for (int index = 0; index < node.getChildCount(); index++) readRow(node.getChild(index), post);
    }

    /** "12" → 12, "1,2K" / "1.2K" / "1,2 N" → 1200, "3 Tr" → 3000000, "1.234" → 1234; null when no number shows. */
    static Integer displayedCount(String value) {
        if (value == null) return null;
        java.util.regex.Matcher m = java.util.regex.Pattern
            .compile("(\\d+(?:[.,]\\d+)*)\\s*(nghìn|ngàn|triệu|tr|k|n|m|b)?(?![\\p{L}])", java.util.regex.Pattern.CASE_INSENSITIVE | java.util.regex.Pattern.UNICODE_CASE)
            .matcher(value);
        if (!m.find()) return null;
        String digits = m.group(1);
        String unit = m.group(2) == null ? "" : m.group(2).toLowerCase(Locale.ROOT);
        try {
            if (!unit.isEmpty()) {
                double base = Double.parseDouble(digits.replace(',', '.'));
                double mult = unit.equals("m") || unit.equals("tr") || unit.equals("triệu") ? 1e6 : unit.equals("b") ? 1e9 : 1e3;
                return (int) Math.min(Integer.MAX_VALUE, Math.round(base * mult));
            }
            if (digits.matches("\\d{1,3}([.,]\\d{3})+")) return Integer.parseInt(digits.replaceAll("[.,]", ""));
            return (int) Math.round(Double.parseDouble(digits.replace(',', '.')));
        } catch (NumberFormatException ignored) {
            return null;
        }
    }

    private static String firstText(AccessibilityNodeInfo node) {
        if (node == null || !node.isVisibleToUser()) return "";
        String text = string(node.getText());
        if (!text.isEmpty()) return text;
        for (int index = 0; index < node.getChildCount(); index++) {
            text = firstText(node.getChild(index));
            if (!text.isEmpty()) return text;
        }
        return "";
    }

    private static String postContent(String text) {
        // Threads appends U+FFFD for some rich-text decorations in the feed but
        // omits it in the quoted reply. It is not part of the post's identity.
        // Keep real Unicode characters, including Vietnamese and valid emoji.
        return text.replace("\uFFFD", "").trim();
    }

    private static AccessibilityNodeInfo find(AccessibilityNodeInfo node, String target) {
        if (node == null || !node.isVisibleToUser()) return null;
        if (id(node).equals(target)) return node;
        for (int index = 0; index < node.getChildCount(); index++) {
            AccessibilityNodeInfo match = find(node.getChild(index), target);
            if (match != null) return match;
        }
        return null;
    }

    private static String id(AccessibilityNodeInfo node) {
        String name = string(node.getViewIdResourceName());
        return name.substring(name.lastIndexOf('/') + 1);
    }

    private static String string(CharSequence value) {
        return value == null ? "" : value.toString().trim();
    }

    private static Rect bounds(AccessibilityNodeInfo node) {
        Rect bounds = new Rect();
        node.getBoundsInScreen(bounds);
        return bounds;
    }

    private static void pauseToRead(List<Post> posts) {
        int characters = 0;
        for (Post post : posts) {
            for (String text : post.text) characters += text.length();
        }
        ThreadLocalRandom random = ThreadLocalRandom.current();
        long pause = random.nextLong(500, 1_101) + Math.min(800, characters * 2L);
        if (random.nextDouble() < .12) pause += random.nextLong(600, 1_201);
        SystemClock.sleep(pause);
    }

    private static boolean swipe(UiAutomation automation, Rect feed) {
        return swipe(automation, feed, true);
    }

    private static boolean swipe(UiAutomation automation, Rect feed, boolean forward) {
        if (cancelled()) return false;
        if (feed.height() < 100 || feed.width() < 100) return false;
        ThreadLocalRandom random = ThreadLocalRandom.current();
        float startX = feed.left + feed.width() * (float) random.nextDouble(.48, .74);
        float startY = feed.top + feed.height() * (float) random.nextDouble(.72, .85);
        // Mix small adjustments with longer reading swipes while keeping screen overlap.
        float fraction = (float) (random.nextDouble() < .24
            ? random.nextDouble(.18, .29) : random.nextDouble(.34, .54));
        float travel = feed.height() * fraction;
        if (!forward) {
            startY -= travel;
            travel = -travel;
        }
        float curve = feed.width() * (float) random.nextDouble(-.035, .035);
        float drift = feed.width() * (float) random.nextDouble(-.045, .045);
        float acceleration = (float) random.nextDouble(.04, .18);
        float deceleration = (float) random.nextDouble(.78, .96);
        long duration = 160 + (long) (fraction * random.nextLong(500, 901));
        long hold = random.nextLong(30, 76);
        float pressure = (float) random.nextDouble(.45, .70);
        float contactSize = (float) random.nextDouble(.035, .055);

        MotionEvent.PointerProperties finger = new MotionEvent.PointerProperties();
        finger.id = 0;
        finger.toolType = MotionEvent.TOOL_TYPE_FINGER;
        MotionEvent.PointerProperties[] pointers = {finger};
        MotionEvent.PointerCoords position = new MotionEvent.PointerCoords();
        position.x = startX;
        position.y = startY;
        position.pressure = pressure;
        position.size = contactSize;
        MotionEvent.PointerCoords[] coordinates = {position};

        long downTime = SystemClock.uptimeMillis();
        if (!touch(automation, downTime, MotionEvent.ACTION_DOWN, pointers, coordinates)) return false;

        boolean lifted = false;
        try {
            SystemClock.sleep(hold);
            long movementStart = SystemClock.uptimeMillis();
            long endTime = movementStart + duration;
            long now = SystemClock.uptimeMillis();
            while (now < endTime) {
                SystemClock.sleep(Math.min(16, endTime - now));
                now = SystemClock.uptimeMillis();
                float t = Math.min(1f, (float) (now - movementStart) / duration);
                float remaining = 1f - t;
                float distance = 3f * remaining * remaining * t * acceleration
                    + 3f * remaining * t * t * deceleration + t * t * t;
                float contact = (float) Math.sin(Math.PI * t);
                position.x = startX + drift * distance + curve * (float) Math.sin(Math.PI * distance);
                position.y = startY - travel * distance;
                position.pressure = pressure + .12f * contact;
                position.size = contactSize + .008f * contact;
                if (!touch(automation, downTime, MotionEvent.ACTION_MOVE, pointers, coordinates)) return false;
            }
            position.pressure = 0;
            lifted = touch(automation, downTime, MotionEvent.ACTION_UP, pointers, coordinates);
            if (lifted) HumanTouch.moved(position.x, position.y);
            return lifted;
        } finally {
            if (!lifted) {
                position.pressure = 0;
                touch(automation, downTime, MotionEvent.ACTION_CANCEL, pointers, coordinates);
            }
        }
    }

    private static boolean touch(UiAutomation automation, long downTime, int action,
                                 MotionEvent.PointerProperties[] pointers, MotionEvent.PointerCoords[] coordinates) {
        MotionEvent event = MotionEvent.obtain(downTime, SystemClock.uptimeMillis(), action, 1,
            pointers, coordinates, 0, 0, 1, 1, 0, 0, InputDevice.SOURCE_TOUCHSCREEN, 0);
        try {
            AccessibilitySession.requireProfile();
            return automation.injectInputEvent(event, action != MotionEvent.ACTION_MOVE);
        } finally {
            event.recycle();
        }
    }

    private static final class Post {
        boolean isReply;
        String author = "";
        String timeLabel = "";
        final LinkedHashSet<String> text = new LinkedHashSet<>();
        final LinkedHashSet<String> media = new LinkedHashSet<>();
        final Map<String, String> engagement = new LinkedHashMap<>();
        /** Numbers shown beside like/reply/repost, when Threads shows them. */
        final Map<String, Integer> counts = new LinkedHashMap<>();
        final Map<String, AccessibilityNodeInfo> controls = new LinkedHashMap<>();
        AccessibilityNodeInfo body;
        /** Threads' "Your thread failed to upload." under this post: it never reached Threads' servers. */
        boolean uploadFailed;
        /** Top of the post's header on screen; -1 for the end of a post whose header has scrolled off. */
        int headerTop = -1;

        boolean isReadable() {
            return !author.isEmpty() && (!text.isEmpty() || !media.isEmpty());
        }

        String identity() {
            return author + "\n" + timeLabel + "\n" + (text.isEmpty() ? media : text);
        }

        String token(boolean stable) throws Exception {
            String value = stable ? author + "\n" + String.join("\n", text.isEmpty() ? media : text) : identity();
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(value.getBytes(StandardCharsets.UTF_8));
            return Base64.encodeToString(digest, Base64.NO_WRAP);
        }

        boolean sameContent(Post other) {
            return author.equals(other.author) && text.equals(other.text)
                && (!text.isEmpty() || media.equals(other.media));
        }

        void merge(Post other) {
            media.addAll(other.media);
            engagement.putAll(other.engagement);
            counts.putAll(other.counts);
        }

        JSONObject json() throws Exception {
            return new JSONObject().put("id", token(false)).put("stableID", token(true)).put("author", author).put("isReply", isReply)
                .put("timeLabel", timeLabel.isEmpty() ? JSONObject.NULL : timeLabel)
                .put("text", text.isEmpty() ? JSONObject.NULL : String.join("\n", text))
                .put("mediaTypes", new JSONArray(media))
                .put("engagement", new JSONObject(engagement))
                .put("counts", new JSONObject(counts));
        }
    }
}
