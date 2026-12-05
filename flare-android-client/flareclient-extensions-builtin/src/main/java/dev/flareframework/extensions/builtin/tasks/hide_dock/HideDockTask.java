package dev.flareframework.extensions.builtin.tasks.hide_dock;

import android.app.Activity;
import dev.flareframework.client.FlareClientActivity;
import dev.flareframework.client.flare.task.FlareClientTask;
import org.json.JSONObject;

/** Delegates to FlareClientActivity.hideDock() — the one place dock visibility lives. */
public class HideDockTask implements FlareClientTask {
    public static final String ID = "hide_dock";

    @Override
    public String id() { return ID; }

    @Override
    public void execute(Activity host, JSONObject params) {
        if (host instanceof FlareClientActivity) {
            ((FlareClientActivity) host).hideDock();
        }
    }
}