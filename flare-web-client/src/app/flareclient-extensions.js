import { registerClientTask } from "../flareclient/task/flare-client-task-registry.js";
import { registerNativePane } from "../flareclient/nativepane/flare-native-pane-registry.js";
import { PlaceholderPaneProvider } from "../flareclient-extensions-builtin/panes/placeholder-pane/placeholder-pane-provider.js";

// Builtin tasks
import { OpenBrowserTask } from "../flareclient-extensions-builtin/tasks/open-browser/open-browser-task.js";
import { ForceLogoutTask } from "../flareclient-extensions-builtin/tasks/force-logout/force-logout-task.js";
import { HapticTask } from "../flareclient-extensions-builtin/tasks/haptic/haptic-task.js";
import { ShowAlertTask } from "../flareclient-extensions-builtin/tasks/show-alert/show-alert-task.js";
import { ShowDockTask } from "../flareclient-extensions-builtin/tasks/show-dock/show-dock-task.js";
import { HideDockTask } from "../flareclient-extensions-builtin/tasks/hide-dock/hide-dock-task.js";
import { RetryConnectionTask } from "../flareclient-extensions-builtin/tasks/retry-connection/retry-connection-task.js";

function registerBuiltInTasks() {
  registerClientTask(OpenBrowserTask);
  registerClientTask(ForceLogoutTask);
  registerClientTask(HapticTask);
  registerClientTask(ShowAlertTask);
  registerClientTask(ShowDockTask);
  registerClientTask(HideDockTask);
  registerClientTask(RetryConnectionTask);
}

function registerBuiltInPlugins() { /* none yet */ }

function registerBuiltInPanes() {
  registerNativePane(PlaceholderPaneProvider);
}

function registerCommunityTasks() { /* none yet */ }
function registerCommunityPlugins() { /* none yet */ }
function registerCommunityPanes() { /* none yet */ }
function registerAppTasks() { /* none yet */ }
function registerAppPlugins() { /* none yet */ }
function registerAppPanes() { /* none yet */ }

export function registerAll() {
  registerBuiltInTasks();
  registerBuiltInPlugins();
  registerBuiltInPanes();
  registerCommunityTasks();
  registerCommunityPlugins();
  registerCommunityPanes();
  registerAppTasks();
  registerAppPlugins();
  registerAppPanes();
}