package org.psrecomp.play;

import android.app.AlertDialog;
import android.content.Context;
import android.graphics.Color;
import android.graphics.drawable.ColorDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.InsetDrawable;
import android.graphics.drawable.LayerDrawable;
import android.graphics.drawable.StateListDrawable;
import android.util.TypedValue;
import android.view.Gravity;
import android.view.View;
import android.view.ViewGroup;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;

/**
 * The activity's questions in the launcher's look (docs/look.md, Panels): a
 * dark panel with a yellow heading, and buttons of matte plastic, the chosen
 * one with a yellow bar at its left. They are the system's own dialogs, so
 * Back, a controller and a screen reader work as in any.
 */
final class Look {
    static final int TEXT = 0xffe8e8e8;
    private static final int TITLE = 0xfff0d048;

    private Look() {
    }

    static AlertDialog.Builder builder(Context c) {
        return new AlertDialog.Builder(c, android.R.style.Theme_DeviceDefault_Dialog_Alert);
    }

    // Show b, in the look.
    static AlertDialog show(AlertDialog.Builder b) {
        AlertDialog d = b.show();
        Context c = d.getContext();
        GradientDrawable panel = new GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
                new int[] {0xf219191b, 0xf2151517});
        panel.setCornerRadius(points(c, 3));
        panel.setStroke(Math.max(points(c, 1), 1), 0x2effffff);
        d.getWindow().setBackgroundDrawable(new InsetDrawable(panel, points(c, 20)));
        d.getWindow().setDimAmount(0.65f);
        // The heading's id is the system's own; without it the heading is the
        // system's colour.
        TextView title = d.findViewById(c.getResources().getIdentifier("alertTitle", "id", "android"));
        if (title != null) {
            title.setTextColor(TITLE);
        }
        TextView message = d.findViewById(android.R.id.message);
        if (message != null) {
            message.setTextColor(TEXT);
        }
        Button safe = d.getButton(AlertDialog.BUTTON_NEGATIVE);
        for (int which : new int[] {AlertDialog.BUTTON_NEGATIVE, AlertDialog.BUTTON_NEUTRAL, AlertDialog.BUTTON_POSITIVE}) {
            Button button = d.getButton(which);
            if (button == null || button.getVisibility() != View.VISIBLE) {
                continue;
            }
            plastic(c, button);
            ViewGroup.LayoutParams at = button.getLayoutParams();
            if (at instanceof LinearLayout.LayoutParams) {
                ((LinearLayout.LayoutParams) at).setMargins(points(c, 5), points(c, 5), points(c, 5), points(c, 5));
                button.setLayoutParams(at);
            }
        }
        // A controller starts on the answer that does least.
        if (safe != null && safe.getVisibility() == View.VISIBLE) {
            safe.requestFocus();
        }
        return d;
    }

    // A button of its own above a question's answers, for its setView.
    static View choice(Context c, String text, Runnable then) {
        Button button = new Button(c);
        plastic(c, button);
        button.setText(text);
        button.setOnClickListener(v -> then.run());
        LinearLayout row = new LinearLayout(c);
        row.setPadding(points(c, 20), points(c, 12), points(c, 20), 0);
        row.addView(button, new LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT));
        return row;
    }

    private static void plastic(Context c, Button button) {
        button.setTextColor(TEXT);
        button.setAllCaps(false);
        button.setBackground(states(c));
        button.setMinHeight(points(c, 48));
        button.setPadding(points(c, 16), 0, points(c, 16), 0);
    }

    private static Drawable states(Context c) {
        StateListDrawable s = new StateListDrawable();
        s.addState(new int[] {android.R.attr.state_pressed}, body(c, 0xff141416, false));
        s.addState(new int[] {android.R.attr.state_focused}, body(c, 0xff3a3b3f, true));
        s.addState(new int[] {}, body(c, 0xff26272a, false));
        return s;
    }

    private static Drawable body(Context c, int color, boolean chosen) {
        GradientDrawable flat = new GradientDrawable();
        flat.setColor(color);
        flat.setCornerRadius(points(c, 3));
        flat.setStroke(Math.max(points(c, 1), 1), 0x80000000);
        LayerDrawable both = new LayerDrawable(new Drawable[] {flat, new ColorDrawable(chosen ? TITLE : Color.TRANSPARENT)});
        both.setLayerWidth(1, points(c, 3));
        both.setLayerGravity(1, Gravity.START | Gravity.FILL_VERTICAL);
        return both;
    }

    private static int points(Context c, float n) {
        return Math.round(TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, n, c.getResources().getDisplayMetrics()));
    }
}
