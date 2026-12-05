package dev.flareframework.extensions.builtin.tasks.show_dock;

import android.app.Activity;
import dev.flareframework.client.FlareClientActivity;
import dev.flareframework.client.flare.task.FlareClientTask;
import org.json.JSONObject;

/** Delegates to FlareClientActivity.showDock() — the one place dock visibility lives. */
public class ShowDockTask implements FlareClientTask {
    public static final String ID = "show_dock";

    @Override
    public String id() { return ID; }

    @Override
    public void execute(Activity host, JSONObject params) {
        if (host instanceof FlareClientActivity) {
            ((FlareClientActivity) host).showDock();
        }
    }
}