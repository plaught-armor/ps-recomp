package org.psrecomp.play;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.AlertDialog;
import android.app.ApplicationExitInfo;
import android.app.GameManager;
import android.content.Intent;
import android.graphics.Typeface;
import android.os.Build;
import android.util.Log;
import android.view.Display;
import android.widget.ScrollView;
import android.widget.TextView;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.List;

/**
 * Java's part of "Check this phone" (play/check_android.odin): what only the
 * platform can say, written to files/check before the game's code starts, and
 * the result shown, to share as plain text. Nothing is sent by the app: the
 * share sheet hands the text to what the player picks.
 */
final class PhoneCheck {
    private static final String TAG = "ps-recomp";
    // How many of the app's last ends the result names.
    private static final int EXITS = 5;

    private PhoneCheck() {}

    // Write device.tsv, NAME<TAB>value rows, and exits.tsv, one line.
    static void facts(Activity a) {
        File dir = new File(a.getFilesDir(), "check");
        if (!dir.isDirectory() && !dir.mkdirs()) {
            Log.e(TAG, "cannot make " + dir);
            return;
        }
        StringBuilder b = new StringBuilder();
        String app = "?";
        try {
            app = a.getPackageManager().getPackageInfo(a.getPackageName(), 0).versionName;
        } catch (android.content.pm.PackageManager.NameNotFoundException e) {
            Log.e(TAG, "no package of our own", e);
        }
        b.append("app\t").append(app).append('\n');
        b.append("model\t").append(Build.MANUFACTURER).append(' ').append(Build.MODEL).append('\n');
        b.append("chip\t").append(Build.VERSION.SDK_INT >= 31 ? Build.SOC_MODEL : Build.HARDWARE).append('\n');
        b.append("android\t").append(Build.VERSION.RELEASE).append(" (").append(Build.VERSION.SDK_INT).append(")\n");
        Display.Mode mode = a.getWindowManager().getDefaultDisplay().getMode();
        b.append("screen\t").append(mode.getPhysicalWidth()).append(" x ").append(mode.getPhysicalHeight())
                .append(" at ").append(Math.round(mode.getRefreshRate())).append(" Hz\n");
        b.append("gamemode\t").append(gameMode(a)).append('\n');
        write(new File(dir, "device.tsv"), b.toString());
        write(new File(dir, "exits.tsv"), exits(a));
    }

    private static String gameMode(Activity a) {
        if (Build.VERSION.SDK_INT < 31) {
            return "none";
        }
        switch (a.getSystemService(GameManager.class).getGameMode()) {
            case GameManager.GAME_MODE_STANDARD:
                return "standard";
            case GameManager.GAME_MODE_PERFORMANCE:
                return "performance";
            case GameManager.GAME_MODE_BATTERY:
                return "battery";
            default:
                return "none";
        }
    }

    // The app's last ends that were not its own doing, newest first: why,
    // and how long ago. The system's description is left out: it can name
    // what else ran.
    private static String exits(Activity a) {
        if (Build.VERSION.SDK_INT < 30) {
            return "";
        }
        ActivityManager am = a.getSystemService(ActivityManager.class);
        List<ApplicationExitInfo> infos = am.getHistoricalProcessExitReasons(null, 0, 20);
        StringBuilder b = new StringBuilder();
        int n = 0;
        for (ApplicationExitInfo i : infos) {
            String why;
            switch (i.getReason()) {
                case ApplicationExitInfo.REASON_CRASH:
                    why = "crash in Java";
                    break;
                case ApplicationExitInfo.REASON_CRASH_NATIVE:
                    why = "crash, signal " + i.getStatus();
                    break;
                case ApplicationExitInfo.REASON_ANR:
                    why = "did not answer";
                    break;
                case ApplicationExitInfo.REASON_LOW_MEMORY:
                    why = "phone out of memory at " + i.getRss() / 1024 + " MB";
                    break;
                case ApplicationExitInfo.REASON_SIGNALED:
                    why = "ended by signal " + i.getStatus();
                    break;
                case ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE:
                    why = "too much use";
                    break;
                case ApplicationExitInfo.REASON_INITIALIZATION_FAILURE:
                    why = "did not start";
                    break;
                default:
                    continue;
            }
            if (n++ == EXITS) {
                break;
            }
            long min = Math.max(0, System.currentTimeMillis() - i.getTimestamp()) / 60000;
            b.append(b.length() > 0 ? "; " : "").append(why).append(' ').append(min).append(" min ago");
        }
        return b.toString();
    }

    private static void write(File f, String text) {
        try (OutputStream out = new FileOutputStream(f)) {
            out.write(text.getBytes(StandardCharsets.UTF_8));
        } catch (IOException e) {
            Log.e(TAG, "cannot write " + f, e);
        }
    }

    // Show result.txt, with a button that shares it, and for a check that was
    // stopped one that goes on with it.
    static void show(final Activity a, boolean stopped) {
        String text = read(a, "check/result.txt");
        if (text == null) {
            return;
        }
        AlertDialog.Builder dialog = page(a, "This phone", text, "Share result");
        if (stopped) {
            dialog.setNeutralButton("Go on with the check", (d, w) -> PlayActivity.nativeBack(PlayActivity.BACK_CHECK));
        }
        Look.show(dialog);
    }

    // Show the report on the last game (play/report.odin), the same way, and
    // why the app last stopped; then runs closed, if any, once it is gone.
    static void report(final Activity a, final Runnable closed) {
        String text = read(a, "report/last.txt");
        if (text == null) {
            if (closed != null) {
                closed.run();
            }
            return;
        }
        String stops = read(a, "check/exits.tsv");
        if (stops != null && !stops.isEmpty()) {
            text += "\nLast stops when the app started: " + stops + "\n";
        }
        AlertDialog.Builder dialog = page(a, "Report", text, "Share report");
        if (closed != null) {
            dialog.setOnDismissListener(d -> closed.run());
        }
        Look.show(dialog);
    }

    private static String read(Activity a, String name) {
        try {
            return new String(Files.readAllBytes(new File(a.getFilesDir(), name).toPath()), StandardCharsets.UTF_8);
        } catch (IOException e) {
            Log.e(TAG, "cannot read " + name, e);
            return null;
        }
    }

    // A page of text with a button that shares it.
    private static AlertDialog.Builder page(final Activity a, String title, final String text, final String share) {
        TextView view = new TextView(a);
        view.setText(text);
        view.setTypeface(Typeface.MONOSPACE);
        view.setTextSize(12);
        view.setTextColor(Look.TEXT);
        view.setTextIsSelectable(true);
        int pad = Math.round(16 * a.getResources().getDisplayMetrics().density);
        view.setPadding(pad, pad, pad, pad);
        ScrollView scroll = new ScrollView(a);
        scroll.addView(view);
        return Look.builder(a)
                .setTitle(title)
                .setView(scroll)
                .setPositiveButton(share, (d, w) -> a.startActivity(Intent.createChooser(
                        new Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text), share)))
                .setNegativeButton("Close", null);
    }
}
