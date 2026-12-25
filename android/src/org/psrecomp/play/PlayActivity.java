package org.psrecomp.play;

import android.app.AlertDialog;
import android.content.ActivityNotFoundException;
import android.content.ClipData;
import android.content.Intent;
import android.content.pm.ApplicationInfo;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Environment;
import android.os.PowerManager;
import android.os.StatFs;
import android.os.storage.StorageManager;
import android.os.storage.StorageVolume;
import android.provider.Settings;
import android.system.ErrnoException;
import android.system.Os;
import android.util.Log;
import android.view.KeyEvent;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.WindowInsets;
import android.widget.CheckBox;
import android.widget.LinearLayout;
import android.widget.ProgressBar;
import android.widget.ScrollView;
import android.widget.TextView;

import org.libsdl.app.SDLActivity;

import java.io.File;
import java.io.IOException;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;

/**
 * SDL's activity, loading libSDL2.so and libmain.so (play/main_android.odin).
 *
 * The launcher asks for the system picker with the message PICK
 * (SDL_AndroidSendMessage). The discs picked are kept as documents
 * (Documents.java), each read where it is, or, if the player asks, from a copy
 * on the phone, and dropped on the launcher by URI, as a file dropped on its
 * window on a desktop is. Or the app looks for discs itself (find, Scan.java),
 * each dropped by its path.
 *
 * A debuggable build (a dev build) takes the play environment from the
 * launching intent's string extras: each extra named PS_* is set as that
 * variable before the game starts, and the extra "disc" is the disc image to
 * play in place of the launcher, as `play <disc image>`. For example:
 * adb shell am start -n org.psrecomp.play/.PlayActivity --es disc /path --es PS_FRAMES 600
 * The extra "copy_size" (bytes) stands in for the size of a copy, to test the
 * free-space refusal, and "open_delay" (milliseconds) holds the worker that
 * opens picked documents, to see the opening state. A release build ignores
 * all four.
 */
public class PlayActivity extends SDLActivity {
    private static final String TAG = "ps-recomp";
    // The launcher's message for the picker (play/main_android.odin ANDROID_PICK).
    static final int PICK = COMMAND_USER;
    // The launcher's message to let go of documents (ANDROID_FORGET).
    static final int FORGET = COMMAND_USER + 1;
    // The console's message, once it quit after Back's library, to start
    // the app again when this process ends (ANDROID_RELAUNCH).
    static final int RELAUNCH = COMMAND_USER + 2;
    // The touch pad's MENU button (ANDROID_MENU): what Back does in a game.
    static final int MENU = COMMAND_USER + 16;
    // What the game asks of the window (core/perf_android.odin
    // ANDROID_WINDOW): bit 0 a clock the phone can hold, bit 1 its rate,
    // bit 2 the screen on through the phone check, whose scenes convert
    // before SDL's window keeps it on.
    static final int WINDOW = COMMAND_USER + 3;
    // Show the phone check's result (play/check_android.odin ANDROID_RESULT).
    static final int RESULT = COMMAND_USER + 4;
    // Show the last game's report (play/main_android.odin ANDROID_REPORT).
    static final int REPORT = COMMAND_USER + 5;
    // Back's codes for the console (core/back.odin Back): hold, then the
    // player's answer.
    private static final int BACK_HOLD = 0;
    private static final int BACK_KEEP = 1;
    private static final int BACK_LIBRARY = 2;
    // The launcher's: close what is open over the list.
    private static final int BACK_CLOSE = 3;
    // The phone check's: go on with its next scene.
    private static final int BACK_SKIP = 4;
    // The launcher's: go on with a check that was stopped.
    static final int BACK_CHECK = 5;
    // Fast-forward from now on, or no longer.
    private static final int BACK_FAST = 6;
    // The hint for whether the game is fast-forwarded (core.FAST_HINT).
    private static final String FAST_HINT = "PS_FAST";
    // The hint the game sets as it starts (core.BACK_HINT): Back asks the
    // player rather than closing the app.
    private static final String BACK_HINT = "PS_BACK_HOLDS";
    // The hint the launcher sets while something is open over its list
    // (core.BACK_CLOSE_HINT): Back closes it rather than the app.
    private static final String BACK_CLOSE_HINT = "PS_BACK_CLOSES";

    // The hint set while a scene of the phone check plays
    // (core.BACK_CHECK_HINT): Back's question is the check's.
    private static final String BACK_CHECK_HINT = "PS_BACK_CHECK";

    // Push Back's code to the console (play/main_android.odin native_back).
    static native void nativeBack(int code);
    // The screen's pixels under a cutout, for the touch pad (native_cutout).
    static native void nativeCutout(int top, int right, int bottom, int left);
    // The relaunch is on its way (native_relaunch_started).
    static native void nativeRelaunchStarted();
    // Write the report on the game under way (native_report); false without one.
    static native boolean nativeReport();
    // The report of a game that stopped was closed (native_report_closed).
    static native void nativeReportClosed();

    // Back's question while it is up, else null.
    private AlertDialog backDialog;
    private static final int PICK_REQUEST = 1;
    private static final int ACCESS_REQUEST = 2;

    private Documents documents;

    private boolean debuggable() {
        return (getApplicationInfo().flags & ApplicationInfo.FLAG_DEBUGGABLE) != 0;
    }

    @Override
    protected void onCreate(Bundle state) {
        documents = new Documents(this);
        if (debuggable()) {
            Bundle extras = getIntent().getExtras();
            if (extras != null) {
                for (String key : extras.keySet()) {
                    if (!key.startsWith("PS_")) {
                        continue;
                    }
                    String value = extras.getString(key);
                    if (value == null) {
                        Log.w(TAG, "extra " + key + " is not a string, ignored");
                        continue;
                    }
                    try {
                        Os.setenv(key, value, true);
                    } catch (ErrnoException e) {
                        Log.e(TAG, "setenv " + key + " failed", e);
                    }
                }
            }
        }
        PhoneCheck.facts(this);
        super.onCreate(state);
        // targetSdk 35 draws the app edge to edge whatever its theme: the
        // launcher's picture is kept clear of the status and navigation bars
        // and a cutout, or its header is drawn under the status bar. A game's
        // fullscreen window hides the bars and takes the whole screen, the
        // cutout's strip too: sideways its picture is centred on the screen,
        // not on what the cutout leaves, and the pad keeps clear of it.
        if (mLayout != null) {
            mLayout.setOnApplyWindowInsetsListener((v, insets) -> {
                int l, t, r, b;
                if (Build.VERSION.SDK_INT >= 30 && !insets.isVisible(WindowInsets.Type.statusBars())) {
                    l = t = r = b = 0;
                    Insets c = insets.getInsets(WindowInsets.Type.displayCutout());
                    nativeCutout(c.top, c.right, c.bottom, c.left);
                } else if (Build.VERSION.SDK_INT >= 30) {
                    Insets i = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                    l = i.left;
                    t = i.top;
                    r = i.right;
                    b = i.bottom;
                } else {
                    l = insets.getSystemWindowInsetLeft();
                    t = insets.getSystemWindowInsetTop();
                    r = insets.getSystemWindowInsetRight();
                    b = insets.getSystemWindowInsetBottom();
                }
                v.setPadding(l, t, r, b);
                return insets;
            });
        }
    }

    // On SDL's thread, before the game's code starts: the documents are
    // opened here, where a slow provider holds no screen up.
    @Override
    protected String[] getArguments() {
        documents.refresh();
        if (debuggable()) {
            String disc = getIntent().getStringExtra("disc");
            if (disc != null) {
                return new String[] {disc};
            }
        }
        return new String[0];
    }

    // In a game, Back holds the console and asks what the player wants: the
    // library, a report, fast-forward; in the launcher it closes what is open over the list, else
    // the app, as SDL's does. targetSdk 35
    // keeps the system calling onBackPressed (predictive back is the default
    // only from targetSdk 36), on SDK 37 too. A back key reaching the
    // activity's window is turned into the same call, so the console never
    // reads it as a key.
    @Override
    public void onBackPressed() {
        if (!SDLActivity.nativeGetHintBoolean(BACK_HINT, false)) {
            if (SDLActivity.nativeGetHintBoolean(BACK_CLOSE_HINT, false)) {
                nativeBack(BACK_CLOSE);
                return;
            }
            super.onBackPressed();
            return;
        }
        if (backDialog != null) {
            return;
        }
        nativeBack(BACK_HOLD);
        if (SDLActivity.nativeGetHintBoolean(BACK_CHECK_HINT, false)) {
            backDialog = Look.show(Look.builder(this)
                    .setTitle("Stop the check?")
                    .setMessage("What it has so far is shown, and it can go on later where it stopped.")
                    .setNegativeButton("Keep going", (d, w) -> backAnswer(BACK_KEEP))
                    .setNeutralButton("Skip this scene", (d, w) -> backAnswer(BACK_SKIP))
                    .setPositiveButton("Stop", (d, w) -> backAnswer(BACK_LIBRARY))
                    .setOnCancelListener(d -> backAnswer(BACK_KEEP)));
            return;
        }
        backDialog = Look.show(Look.builder(this)
                .setTitle("Paused")
                .setMessage("Going to the library ends the game: play since your last save is lost.")
                .setView(Look.choice(this,
                        SDLActivity.nativeGetHintBoolean(FAST_HINT, false) ? "Normal speed" : "Fast forward",
                        () -> {
                            AlertDialog asked = backDialog;
                            backAnswer(BACK_FAST);
                            asked.dismiss();
                        }))
                .setNegativeButton("Keep playing", (d, w) -> backAnswer(BACK_KEEP))
                // The game is held until the report is closed.
                .setNeutralButton("Save a report", (d, w) -> {
                    if (nativeReport()) {
                        PhoneCheck.report(this, () -> backAnswer(BACK_KEEP));
                    } else {
                        backAnswer(BACK_KEEP);
                    }
                })
                .setPositiveButton("Library", (d, w) -> backAnswer(BACK_LIBRARY))
                .setOnCancelListener(d -> backAnswer(BACK_KEEP)));
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        if (event.getKeyCode() == KeyEvent.KEYCODE_BACK && (SDLActivity.nativeGetHintBoolean(BACK_HINT, false)
                || SDLActivity.nativeGetHintBoolean(BACK_CLOSE_HINT, false))) {
            if (event.getAction() == KeyEvent.ACTION_UP && !event.isCanceled()) {
                onBackPressed();
            }
            return true;
        }
        return super.dispatchKeyEvent(event);
    }

    // The player's answer to Back's question (Back on the question keeps
    // playing).
    private void backAnswer(int code) {
        backDialog = null;
        Log.i(TAG, code == BACK_LIBRARY ? "back: to the library"
                : code == BACK_SKIP ? "back: next scene"
                : code == BACK_FAST ? "back: another speed" : "back: keep playing");
        nativeBack(code);
    }

    @Override
    protected boolean onUnhandledMessage(int command, Object param) {
        if (command == FORGET) {
            forget(param instanceof Integer && (Integer) param != 0);
            return true;
        }
        if (command == MENU) {
            onBackPressed();
            return true;
        }
        if (command == RELAUNCH) {
            startActivity(new Intent(this, Relaunch.class).putExtra(Relaunch.PID, android.os.Process.myPid()));
            nativeRelaunchStarted();
            return true;
        }
        if (command == WINDOW) {
            window(param instanceof Integer ? (Integer) param : 0);
            return true;
        }
        if (command == RESULT) {
            PhoneCheck.show(this, param instanceof Integer && (Integer) param != 0);
            return true;
        }
        if (command == REPORT) {
            boolean stopped = param instanceof Integer && (Integer) param != 0;
            PhoneCheck.report(this, stopped ? PlayActivity::nativeReportClosed : null);
            return true;
        }
        if (command != PICK) {
            return super.onUnhandledMessage(command, param);
        }
        if (Build.VERSION.SDK_INT < 30) {
            pick();
            return true;
        }
        Look.show(Look.builder(this)
                .setTitle("Insert a disc")
                .setMessage("The app can look through this phone for PS1 and PS2 games, or you can pick a game's files yourself.")
                .setPositiveButton("Find my games", (d, w) -> find())
                .setNegativeButton("Pick files", (d, w) -> pick()));
        return true;
    }

    private void pick() {
        Intent pick = new Intent(Intent.ACTION_OPEN_DOCUMENT);
        pick.addCategory(Intent.CATEGORY_OPENABLE);
        pick.setType("*/*");
        pick.putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true);
        startActivityForResult(pick, PICK_REQUEST);
    }

    // Look through the phone's storage for discs. Other apps' files, a
    // download among them, are only shown to an app the player gave "All
    // files access" in the settings; it is asked for here and nowhere else.
    private void find() {
        if (Environment.isExternalStorageManager()) {
            scan();
            return;
        }
        Look.show(Look.builder(this)
                .setTitle("Allow the app to look")
                .setMessage("Android asks you to switch on \"Allow access to manage all files\" for ps-recomp. "
                        + "The app only reads your files: it changes, deletes and sends none of them. "
                        + "Come back here once it is on. You can switch it off again, but games played from where they are need it.")
                .setPositiveButton("Open the setting", (d, w) -> {
                    try {
                        startActivityForResult(new Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                                Uri.fromParts("package", getPackageName(), null)), ACCESS_REQUEST);
                    } catch (ActivityNotFoundException e) {
                        startActivityForResult(new Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION), ACCESS_REQUEST);
                    }
                })
                .setNegativeButton("Cancel", null));
    }

    private void scan() {
        List<File> roots = new ArrayList<>();
        for (StorageVolume v : getSystemService(StorageManager.class).getStorageVolumes()) {
            if (v.getDirectory() != null) {
                roots.add(v.getDirectory());
            }
        }
        Scan scan = new Scan();
        TextView count = new TextView(this);
        count.setTextColor(Look.TEXT);
        int pad = Math.round(20 * getResources().getDisplayMetrics().density);
        count.setPadding(pad, pad / 2, pad, pad / 2);
        AlertDialog dialog = Look.show(Look.builder(this)
                .setTitle("Looking for games…")
                .setView(count)
                .setNegativeButton("Stop", null)
                .setOnDismissListener(d -> scan.stop = true));
        Runnable tick = new Runnable() {
            @Override
            public void run() {
                if (dialog.isShowing()) {
                    count.setText(scan.looked + " files looked at");
                    count.postDelayed(this, 200);
                }
            }
        };
        tick.run();
        new Thread(() -> {
            scan.run(roots);
            Log.i(TAG, "scan: " + scan.looked + " files, " + scan.discs.size() + " discs, " + scan.packed.size() + " packed");
            runOnUiThread(() -> {
                boolean stopped = scan.stop;
                dialog.dismiss();
                if (!stopped && !isFinishing()) {
                    found(scan);
                }
            });
        }, "ps-recomp scan").start();
    }

    // What the scan found: each disc with a tick to add it, then the files
    // that cannot be opened and why.
    private void found(Scan scan) {
        int pad = Math.round(16 * getResources().getDisplayMetrics().density);
        LinearLayout list = new LinearLayout(this);
        list.setOrientation(LinearLayout.VERTICAL);
        list.setPadding(pad, pad / 2, pad, pad / 2);
        StringBuilder text = new StringBuilder("ps-recomp: games found on this phone\n");
        List<CheckBox> ticks = new ArrayList<>();
        for (Scan.Found f : scan.discs) {
            String line = f.system + "  " + f.file.getName() + "  (" + megabytes(f.bytes) + ")";
            CheckBox tick = new CheckBox(this);
            tick.setText(line);
            tick.setTextColor(Look.TEXT);
            tick.setChecked(true);
            list.addView(tick);
            ticks.add(tick);
            text.append(line).append('\n');
        }
        if (!scan.packed.isEmpty()) {
            StringBuilder rest = new StringBuilder("Not ready to play:\n");
            for (Scan.Found f : scan.packed) {
                rest.append(f.file.getName()).append(": ").append(f.why).append('\n');
            }
            TextView view = new TextView(this);
            view.setText(rest);
            view.setTextColor(Look.TEXT);
            view.setPadding(0, pad, 0, 0);
            list.addView(view);
            text.append(rest);
        }
        if (scan.discs.isEmpty() && scan.packed.isEmpty()) {
            tell("No PS1 or PS2 games were found. " + scan.looked + " files were looked at.");
            return;
        }
        ScrollView scroll = new ScrollView(this);
        scroll.addView(list);
        int n = scan.discs.size();
        AlertDialog.Builder b = Look.builder(this)
                .setTitle(n == 0 ? "No game is ready to play" : n == 1 ? "1 game found" : n + " games found")
                .setView(scroll)
                .setNeutralButton("Share the list", (d, w) -> startActivity(Intent.createChooser(
                        new Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text.toString()),
                        "Share the list")))
                .setNegativeButton("Close", null);
        if (n > 0) {
            b.setPositiveButton("Add to my games", (d, w) -> {
                for (int i = 0; i < n; i++) {
                    if (ticks.get(i).isChecked()) {
                        SDLActivity.onNativeDropFile(scan.discs.get(i).file.getPath());
                    }
                }
            });
        }
        Look.show(b);
    }

    // The helps the game asked for. The rate goes with the surface, which is
    // a new one each time the app comes back.
    private void window(int helps) {
        if ((helps & 1) != 0) {
            PowerManager power = getSystemService(PowerManager.class);
            if (power.isSustainedPerformanceModeSupported()) {
                getWindow().setSustainedPerformanceMode(true);
            } else {
                Log.i(TAG, "perf: this phone has no sustained mode");
            }
        }
        if ((helps & 4) != 0 && mLayout != null) {
            mLayout.setKeepScreenOn(true);
        }
        if ((helps & 2) == 0 || Build.VERSION.SDK_INT < 30 || mSurface == null || rateAsked) {
            return;
        }
        rateAsked = true;
        mSurface.getHolder().addCallback(new SurfaceHolder.Callback() {
            @Override
            public void surfaceCreated(SurfaceHolder holder) {
                rate(holder);
            }

            @Override
            public void surfaceChanged(SurfaceHolder holder, int format, int w, int h) {
            }

            @Override
            public void surfaceDestroyed(SurfaceHolder holder) {
            }
        });
        rate(mSurface.getHolder());
    }

    private boolean rateAsked;

    private static void rate(SurfaceHolder holder) {
        if (Build.VERSION.SDK_INT < 30 || !holder.getSurface().isValid()) {
            return;
        }
        try {
            holder.getSurface().setFrameRate(60f, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
        } catch (IllegalStateException e) {
            Log.w(TAG, "perf: setFrameRate", e);
        }
    }

    @Override
    protected void onActivityResult(int request, int result, Intent data) {
        super.onActivityResult(request, result, data);
        if (request == ACCESS_REQUEST) {
            if (Environment.isExternalStorageManager()) {
                scan();
            } else {
                tell("The access is still off, so the app cannot look for games. You can pick a game's files yourself.");
            }
            return;
        }
        if (request != PICK_REQUEST || result != RESULT_OK || data == null) {
            return;
        }
        // The grants are taken now, while the picker's are good; reading the
        // documents may block on the network, so that is done on a worker.
        List<Uri> uris = new ArrayList<>();
        ClipData clip = data.getClipData();
        int n = clip != null ? clip.getItemCount() : (data.getData() != null ? 1 : 0);
        for (int i = 0; i < n; i++) {
            Uri uri = clip != null ? clip.getItemAt(i).getUri() : data.getData();
            try {
                getContentResolver().takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION);
            } catch (SecurityException e) {
                Log.w(TAG, "no lasting grant for " + uri, e);
            }
            uris.add(uri);
        }
        if (uris.isEmpty()) {
            return;
        }
        AlertDialog dialog = opening(uris.size() + " file" + (uris.size() == 1 ? "" : "s"));
        new Thread(() -> {
            hold();
            List<String> keys = new ArrayList<>();
            List<String> names = new ArrayList<>();
            for (Uri uri : uris) {
                keys.add(uri.toString());
                names.add(documents.displayName(uri));
            }
            List<Documents.Disc> discs = null;
            String error = null;
            long need = 0;
            try {
                discs = documents.group(keys, names);
                need = need(discs);
            } catch (IOException | RuntimeException e) {
                Log.w(TAG, "cannot open the picked files", e);
                error = e.getMessage();
            }
            List<Documents.Disc> found = discs;
            String failed = error;
            long size = need;
            runOnUiThread(() -> {
                dialog.dismiss();
                if (failed != null) {
                    releaseUris(keys);
                    tell("Cannot open the picked files: " + failed);
                    return;
                }
                if (found.isEmpty()) {
                    return;
                }
                Log.i(TAG, "picked " + found.size() + " disc(s)");
                Look.show(Look.builder(this)
                        .setTitle("Keep a copy on this phone?")
                        .setMessage("The disc can play from where it is, or from a copy on this phone ("
                                + megabytes(size) + "), which plays without the storage it came from.")
                        .setPositiveButton("Keep a copy", (d, w) -> copy(found, size))
                        .setNegativeButton("Play from where it is", (d, w) -> add(found))
                        .setOnCancelListener(d -> releaseUris(keys)));
            });
        }, "ps-recomp open").start();
    }

    // Keep the discs and drop each on the launcher: opened on a worker (a
    // provider may read the network), the player told of each that fails.
    private void add(List<Documents.Disc> discs) {
        AlertDialog dialog = opening(discs.get(0).name + (discs.size() > 1 ? " and " + (discs.size() - 1) + " more" : ""));
        new Thread(() -> {
            hold();
            List<String> failed = new ArrayList<>();
            List<Documents.Disc> opened = new ArrayList<>();
            String error = null;
            try {
                opened = documents.add(discs, failed);
            } catch (IOException e) {
                error = e.getMessage();
            }
            List<Documents.Disc> ok = opened;
            String lost = error;
            runOnUiThread(() -> {
                dialog.dismiss();
                if (lost != null) {
                    tell("Cannot write the library's list of documents: " + lost);
                    return;
                }
                for (Documents.Disc d : ok) {
                    Log.i(TAG, "document " + d.name + " read by " + d.path);
                    SDLActivity.onNativeDropFile(d.uri);
                }
                if (!failed.isEmpty()) {
                    tell("Cannot open " + String.join("; ", failed));
                }
            });
        }, "ps-recomp add").start();
    }

    // Let go of the documents library.tsv no longer names (Documents.forget),
    // on a worker; a removed disc's copy is deleted only if the player says so.
    private void forget(boolean removed) {
        new Thread(() -> {
            List<File> copies = documents.forget(removed);
            runOnUiThread(() -> {
                for (File dir : copies) {
                    String[] names = dir.list();
                    String name = names != null && names.length > 0 ? names[0] : dir.getName();
                    Look.show(Look.builder(this)
                            .setTitle("Delete the copy?")
                            .setMessage("This phone keeps a copy of " + name + " ("
                                    + megabytes(Documents.treeSize(dir)) + "). Keep it to play the disc from the copy "
                                    + "if it is picked again.")
                            .setPositiveButton("Delete", (d, w) -> new Thread(() -> {
                                Documents.deleteTree(dir);
                                Log.i(TAG, "copy deleted: " + dir);
                            }, "ps-recomp delete").start())
                            .setNegativeButton("Keep", (d, w) -> Log.i(TAG, "copy kept: " + dir)));
                }
            });
        }, "ps-recomp forget").start();
    }

    // Let go of the grants taken for discs that were not kept.
    private void release(List<Documents.Disc> discs) {
        List<String> uris = new ArrayList<>();
        for (Documents.Disc d : discs) {
            uris.addAll(Documents.uris(d));
        }
        releaseUris(uris);
    }

    // Let go of grants taken for documents that were not kept.
    private void releaseUris(List<String> uris) {
        new Thread(() -> documents.release(uris), "ps-recomp release").start();
    }

    // A dialog with a spinner, shown while documents open on a worker.
    private AlertDialog opening(String what) {
        ProgressBar spin = new ProgressBar(this);
        spin.setIndeterminate(true);
        spin.setPadding(48, 24, 48, 24);
        Log.i(TAG, "opening " + what);
        return Look.show(Look.builder(this)
                .setTitle("Opening " + what + "…")
                .setView(spin)
                .setCancelable(false));
    }

    // A debuggable build's extra "open_delay" (milliseconds) holds a worker
    // before it opens documents, so the opening state can be seen.
    private void hold() {
        String delay = debuggable() ? getIntent().getStringExtra("open_delay") : null;
        if (delay == null) {
            return;
        }
        try {
            Thread.sleep(Long.parseLong(delay));
        } catch (NumberFormatException | InterruptedException e) {
            Log.w(TAG, "open_delay " + delay + " ignored");
        }
    }

    // Copy the discs (need bytes) to the app's storage, with a progress bar,
    // then add them; refused before it starts when the copy does not fit.
    private void copy(List<Documents.Disc> discs, long need) {
        String fake = debuggable() ? getIntent().getStringExtra("copy_size") : null;
        if (fake != null) {
            try {
                need = Long.parseLong(fake);
            } catch (NumberFormatException e) {
                Log.w(TAG, "copy_size " + fake + " is not a number, ignored");
            }
        }
        long free = new StatFs(getFilesDir().getPath()).getAvailableBytes();
        Log.i(TAG, "copy needs " + need + " bytes, " + free + " free");
        if (need < 0 || need > free) {
            Look.show(Look.builder(this)
                    .setTitle("Not enough space")
                    .setMessage(need < 0 ? "The storage does not say how large the disc is."
                            : "The copy needs " + megabytes(need) + ", and this phone has "
                            + megabytes(free) + " free.")
                    .setPositiveButton("Play from where it is", (d, w) -> add(discs))
                    .setNegativeButton("Cancel", (d, w) -> release(discs)));
            return;
        }
        ProgressBar bar = new ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        bar.setMax(1000);
        bar.setPadding(48, 24, 48, 24);
        AlertDialog dialog = Look.show(Look.builder(this)
                .setTitle("Copying " + discs.get(0).name)
                .setView(bar)
                .setCancelable(false));
        long total = Math.max(need, 1);
        new Thread(() -> {
            long[] done = {0};
            int[] shown = {-1};
            String error = null;
            try {
                for (Documents.Disc d : discs) {
                    copyDisc(d, done, () -> {
                        int at = (int) Math.min(done[0] * 1000 / total, 1000);
                        if (at != shown[0]) {
                            shown[0] = at;
                            runOnUiThread(() -> bar.setProgress(at));
                        }
                    });
                }
            } catch (IOException e) {
                Log.e(TAG, "copy failed", e);
                error = e.getMessage();
            }
            String failed = error;
            runOnUiThread(() -> {
                dialog.dismiss();
                if (failed != null) {
                    release(discs);
                    tell("The copy failed: " + failed);
                } else {
                    add(discs);
                }
            });
        }, "ps-recomp copy").start();
    }

    // Copy one disc (a cue sheet with its .bin files) into a fresh directory,
    // renamed to its copy's place once whole, so a part copy is never read.
    private void copyDisc(Documents.Disc d, long[] done, Runnable progress) throws IOException {
        File dir = documents.copyDir(d);
        File part = new File(dir.getPath() + ".part");
        Documents.deleteTree(part);
        if (!part.mkdirs()) {
            throw new IOException("cannot make " + part);
        }
        List<String[]> files = new ArrayList<>(d.bins);
        files.add(new String[] {d.name, d.uri});
        for (String[] f : files) {
            if (f[0].isEmpty() || f[0].contains("/") || f[0].equals(".") || f[0].equals("..")) {
                throw new IOException("cannot copy a file named " + f[0]);
            }
            documents.copy(f[1], new File(part, f[0]), done, progress);
        }
        Documents.deleteTree(dir);
        if (!part.renameTo(dir)) {
            throw new IOException("cannot rename " + part);
        }
    }

    // The bytes the discs' documents hold, -1 when one's size is unknown.
    private long need(List<Documents.Disc> discs) {
        long sum = 0;
        for (Documents.Disc d : discs) {
            for (String u : Documents.uris(d)) {
                long s = documents.size(u);
                if (s < 0) {
                    return -1;
                }
                sum += s;
            }
        }
        return sum;
    }

    private static String megabytes(long bytes) {
        return bytes < 0 ? "size unknown" : String.format(Locale.ROOT, "%.1f MB", bytes / 1e6);
    }

    private void tell(String message) {
        Log.w(TAG, message);
        Look.show(Look.builder(this).setMessage(message).setPositiveButton("OK", null));
    }
}
