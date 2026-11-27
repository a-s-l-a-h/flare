# FLARE: Complete Code-Generation Specification

Stack: Elixir ≥ 1.14 · Phoenix ~> 1.8 · Flare 0.1.0 (path dependency) · DivKit 32.52.0 (Web `@divkitframework/divkit`, Android `com.yandex.div:*`).

This guide was derived from the source code, not from the READMEs. Several README sections are outdated (see §13). **When this guide and a README disagree, this guide wins.**

Evidence tags used below:
- **[T]**: proven by the shipped template or framework source.
- **[D]**: standard DivKit behavior, not exercised in the template. Follow DivKit docs.
- **[?]**: not verifiable from this codebase. Avoid it or test it first.

---

## 0. Ground rules for generating code

1. A Flare screen is **one Elixir module + `layout/<name>.json` + (almost always) `state/<name>.json` + one router line**. Nothing else: no HTML, HEEx, LiveView, REST endpoints for UI, JS or Kotlin for ordinary screens.
2. The server owns state and logic. Clients only render DivKit JSON, send taps, and apply patches.
3. Variable prefixes are a hard contract:
   - `flare_*` is server-owned.
   - `local_*` is client-owned.
   - `local_flare_pending_<action>` is SDK-managed.
4. Put dynamic action parameters in the **`action.url` query string** wrapped in `encodeUri(...)`. Never put them in `action.payload`.
5. Use **`Flare.Directives`** (auto-imported). Never use `Flare.Commands`, `store_token`, `clear_storage`, or `push_command_to_user`. They are dead or outdated (§13).
6. Only use APIs listed in §3 and §15. If a function is not listed, it does not exist.

---

## 1. Architecture and wire lifecycle

```
Host Phoenix app  <app>/lib/<app>/
  core/        Ecto schemas, contexts (NEVER reference Flare.*)
  http/        Endpoint, HttpRouter, AuthController, PageController, UserSocket
  flare_app/   FlareRouter, scaffold/, screens/
Flare library  flare/lib/
  Flare               public push/broadcast/sync API
  Flare.Application   starts ETS cache, Registry, UserSupervisor, PubSub, Presence, warms cache
  Flare.Channel       the Phoenix.Channel for topic "flare:<screen_name>"
  Flare.UserState     one GenServer per user_id (RAM cache of flare_* values)
  Flare.Layout        ETS layout cache + envelope builders
  Flare.Diff          flat-map diff (strips local_*)
  Flare.Presence      Phoenix.Presence for shared screens
  Flare.Serializer    JSON text frames or v1 gzip binary frames
Clients  flare-web-client/  flare-android-client/
  Mounts (content + persistent regions), one shared DivKit variable controller,
  action router (flare://action | clienttask | clientplugin), native panes
```

### Lifecycle (exact order)

1. **HTTP auth.** `POST /auth/login`, `/auth/register` or `/auth/guest` returns `{"token": "<jwt>"}`.
2. **WebSocket** `/socket?token=<jwt>`. The host `UserSocket.connect/3` verifies the token and does `assign(socket, :user_id, id)`. No valid token means the connection is rejected (`authentication_required`, `session_expired`, `invalid_token`).
3. **Join `flare:<screen_name>`** with optional params (always a string-keyed map). `Flare.Channel` then:
   1. Rejects if `user_id` is nil (`authentication_required`).
   2. Runs `Flare.UserState.ensure_started(user_id)`.
   3. Subscribes to `"user:#{user_id}"`, `"screen:#{user_id}:#{screen}"`, and `"broadcast:#{screen}"` (or `"broadcast:#{custom}"` from `topic/2`).
   4. Resolves the module via `router.screen_for!(screen)`.
   5. **Authorizes** (`authorize/2`, else router `roles:`, else open). Failure returns `{"reason":"unauthorized","detail":...}` and `mount` never runs.
   6. Restores saved assigns: `UserState.get_all |> Map.take(declared_names ++ global_keys)`.
   7. If `topic/2` returned a custom topic, runs `Flare.Presence.track(self(), "broadcast:<custom>", user_id, %{})`.
   8. Calls `mount(params, socket)`. `{:error, r}` rejects the join with `mount_rejected`.
   9. Joins OK, then pushes **`init`**.
4. **Tap.** The client pushes `event`. `Flare.Channel` calls `handle_event/3`, diffs old vs new assigns, splits global vs screen keys, and persists. It pushes **`patch`** (only if the diff or directives are non-empty) and replies `:ok`.
5. **Terminate.** The full assigns are saved to `UserState` (only `flare_*` keys are kept).

### Wire frames (Phoenix v2 array `[join_ref, ref, topic, event, payload]`)

| Event | Direction | Payload |
|---|---|---|
| `init` | S→C | `{"screen","state":{all assigns, stringified},"layout":{card…},"variables":[state-JSON entries],"scaffold":["bottom_bar"] (only if router declared scaffold:)}` |
| `patch` | S→C | `{"screen","state":{changed keys},"directives":[{"type","payload"}] (optional)}` |
| `layout_update` | S→C | `{"screen","layout","variables"}` (no `state`) |
| `event` | C→S | `{"screen","type":"<flare_action>","payload":{…}}` |
| join errors | S→C | `authentication_required`, `unauthorized` (+detail), `mount_rejected` (+detail) |

- With `config :flare, optimize: true`, `init`/`layout_update` for `use_cache true` screens go as **binary frames**: `[1B version=1][4B header_len BE][header JSON incl. join_ref/ref/topic/event/payload without layout/variables][4B layout_len][layout gzip][4B vars_len][vars gzip]`. Clients decode this automatically. Never hand-write it.
- The `init` `state` contains **every** assign, unfiltered. This is why you must never assign `local_*` on the server.

---

## 2. Project layout and workflow

```
<root>/
  flare/                    framework (don't put app code here)
  flare-android-client/     :app, :flareclient, :flareclient-extensions-builtin, :flareclient-extensions-community
  flare-web-client/         src/, dist/ (built output served by Phoenix)
  create_flare_project.py   generator (prompts for name+destination; renames flare_app_template)
  <app_name>/
    config/config.exs
    lib/<app_name>/
      application.ex  repo.ex
      core/                 Ecto domain (no Flare imports)
      http/                 endpoint.ex http_router.ex user_socket.ex controllers/
      flare_app/
        flare_router.ex
        scaffold/<region>/{<region>.ex, layout/<region>.json, state/<region>.json}
        screens/<screen>/{<screen>.ex, layout/<screen>.json, state/<screen>.json}
```

The sibling layout is load-bearing. `mix.exs` has `{:flare, path: "../flare"}`, and `endpoint.ex`/`page_controller.ex` use `Path.expand("../../../../flare-web-client/dist", __DIR__)`.

**Naming invariants**
- Router name `"x"` ⇄ `layout/x.json` ⇄ `state/x.json` (identical strings).
- Module: `<AppPascal>.FlareApp.Screens.<Name>` (screens), `<AppPascal>.FlareApp.Scaffold.<Name>` (regions).

**Run**
```
cd flare-web-client && npm install && npm run build     # rebuild after ANY src/ change
cd <app_name> && mix deps.get && mix ecto.create && mix ecto.migrate && mix phx.server
```
- The template sets `code_reloader: false` in dev, so **restart the server after editing `.ex` files**.
- JSON changes are picked up per `use_cache` (§3.1).
- Add your own migrations under `priv/repo/migrations/`.

---

## 3. Server API (exhaustive)

### 3.1 `use Flare.Screen`

Auto-imports `Flare.Socket.assign/2,3`, all of `Flare.Directives`, and `screen_dir/1`, `use_cache/1`.

```elixir
defmodule MyApp.FlareApp.Screens.Example do
  use Flare.Screen
  screen_dir __DIR__          # REQUIRED, directly under `use`
  use_cache false             # optional; default true

  @impl true
  def mount(params, socket), do: {:ok, assign(socket, flare_title: "Hi")}   # REQUIRED (no default)

  @impl true
  def handle_event("do_it", payload, socket), do: {:noreply, socket}        # optional

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}                     # optional

  @impl true
  def authorize(_user_id, _params), do: :ok                                 # optional

  @impl true
  def topic(_user_id, _params), do: :default                                # optional
end
```

| Callback | Returns | Default |
|---|---|---|
| `mount/2` | `{:ok, socket}` \| `{:error, term}` | **none, must define** |
| `handle_event/3` | `{:noreply, socket}` \| `{:error, reason}` | `{:noreply, socket}` |
| `handle_info/2` | **must** be `{:noreply, socket}` | `{:noreply, socket}` |
| `authorize/2` | `:ok` \| `{:error, reason}` | `:ok` |
| `topic/2` | `String.t()` \| `:default` | `:default` |

**Semantics you must respect**
- `params` and `payload` are **string-keyed** maps. Every URL query value is a **string**, even numbers and booleans. Trim and parse in Elixir.
- `socket.user_id` is always non-nil.
- `handle_event` payload **includes** `"flare_action" => "<name>"` plus all query params.
- If a callback raises, `Flare.Lifecycle` re-raises and the channel process crashes. The client rejoins. Pattern-match defensively and add catch-all clauses.
- A `handle_event` return that is neither `{:noreply,_}` nor `{:error,_}` crashes the channel. `handle_info` must return exactly `{:noreply, socket}`.
- **Directives added in `mount/2` are NOT sent.** `init` does not serialize `socket.directives`. Use directives from `handle_event`, `handle_info`, or `Flare.push_directive_to_client/4`.
- `mount` runs inside the channel process, so `Process.send_after(self(), :tick, 5000)` works. Use delays > 0. A message queued before `{:push_init}` would be processed before `init`.
- `topic/2` is called at join; returning a string enables shared-screen broadcast and Presence (§8).

**`use_cache`**
- `true` (default): layout and state JSON are read once at boot into ETS (pre-gzipped when `optimize: true`). Edits need a restart, `Flare.update_layout/2` (per connected user), or `Flare.Layout.invalidate/1`.
- `false`: read from disk on every join, no ETS, no compression. Use while iterating on JSON, and set `true` for production.
- A missing `layout/<name>.json` raises at boot (cached screens) or at first join (uncached). `state/<name>.json` is optional.
- Every registered screen, including scaffold regions, is loaded at boot when cached.

### 3.2 `Flare.Socket`

```elixir
%Flare.Socket{user_id, screen_module, screen_name, assigns: %{}, directives: []}
```
- `assign(socket, :flare_x, v)`: key **must be an atom**.
- `assign(socket, flare_x: 1, flare_y: "a")`: argument **must be a keyword list**. Passing a map raises `FunctionClauseError`. Use `Map.to_list/1` if you have a map.
- Both return a new socket. Chain with `|>`.

### 3.3 `Flare.Directives` (server→client instructions, chainable, return socket)

| Function | Client effect |
|---|---|
| `navigate(socket, screen, params \\ %{})` | Content mount leaves its channel and joins `flare:<screen>` with `params`. Always targets **content**, even when called from `bottom_bar`. |
| `show_alert(socket, title, message, button \\ "OK")` | Native dialog. Web `alert(title\n\nmessage)` ignores `button`. |
| `store_login_token(socket, token)` | Persists the token (`localStorage` / `SharedPreferences`). Android rebuilds the socket only if no token was stored before. |
| `clear_login_token(socket)` | Clears the token and returns to login (web reloads `/`, Android `finish()`). Logout. |
| `haptic(socket, style \\ :success)` | `:success :warning :error :light :medium :heavy`. The web directive vibrates 50ms regardless of style. |
| `hide_scaffold(socket, region)` / `show_scaffold(socket, region)` | Transient region toggle, e.g. `:bottom_bar`. See §12 caveat #1. |

Directives run **after** state is applied, in order, inside `patch`.

### 3.4 `Flare.Router`

```elixir
defmodule MyApp.FlareApp.FlareRouter do
  use Flare.Router

  screen "home",       MyApp.FlareApp.Screens.Home,       scaffold: [:bottom_bar]
  screen "onboarding", MyApp.FlareApp.Screens.Onboarding, scaffold: []
  screen "modalish",   MyApp.FlareApp.Screens.Modalish                      # nil → leave scaffold untouched
  screen "admin",      MyApp.FlareApp.Screens.Admin,      roles: ["admin"]

  screen "bottom_bar", MyApp.FlareApp.Scaffold.BottomBar, region: :bottom_bar
end
```
and in config: `config :flare, router: MyApp.FlareApp.FlareRouter`.

- `scaffold:` is sent in `init` as a string list, only for screens that declare it. `nil` = client leaves visibility alone; `[]` = hide all scaffold regions.
- `roles:` needs `config :flare, role_resolver: {Mod, :fun, 1}`. The check is `resolved_role in roles`, so match the resolver's return type exactly. The template's `User.get_role/1` returns **strings** (`"user"`, `"guest"`, `"admin"`). Missing resolver means access is denied (fail-closed).
- `region:` is just metadata. A region is "real" only if the **client** mounts it (§9).
- Joining an unregistered screen crashes the join. Register every screen.

### 3.5 `Flare` public API (callable from anywhere)

| Function | Scope / behavior |
|---|---|
| `cross_device_update(socket, changes_map, target \\ :same_screen)` → **socket** | Assigns `changes` on `socket` **and** pushes to this same user's *other* channels (excludes `self()`). `target`: `:same_screen`; `"screen"`; `["a","b"]`; `:auto` = every screen of this user that **declares the key in its own `state/<screen>.json`** (global_keys alone don't count). Call it before `{:noreply, socket}`. |
| `sync_user_state(user_id, map)` → diff map | Updates `UserState`, broadcasts to all of that user's open channels (including the caller's). |
| `sync_user_state(user_id, fun/1)` → diff map | `fun.(current_data) -> changes_map`, atomic in the GenServer. Keep it pure and fast (no DB). |
| `push_to_user(user_id, screen, changes_map)` | `patch` to that user's open `screen` (no-op if closed). |
| `push_directive_to_client(user_id, screen, type_str, payload \\ %{})` | One directive (`"navigate"`, `"show_alert"`, …) to that screen. |
| `update_layout(user_id, screen)` | Re-reads JSON from disk, refreshes ETS if cached, pushes `layout_update`. |
| `broadcast_to_screen(screen, changes_map)` | All users on the default topic `broadcast:<screen>`. |
| `broadcast_to_topic(topic, changes_map)` | All users whose `topic/2` returned `topic`. |

Return types matter: `cross_device_update` returns a socket; `sync_user_state`, `push_*` and `broadcast_*` do not.

### 3.6 Other modules

- `Flare.UserState`: `ensure_started/1`, `update/2`, `update_with/2`, `save/2` (keeps only `flare_*`, nil removes), `get_all/1`, `invalidate/2`, `stop/1` (call at logout if desired). Idle timeout default 300 000 ms (`config :flare, user_state_timeout:`).
- `Flare.Layout`: `init_cache/0`, `warm_cache/1`, `invalidate/1`, `declared_variable_names/2`.
- `Flare.Diff`: `compute/2`, `empty?/1`, `split/2`.
- `Flare.Presence`: standard `Phoenix.Presence` (`list/1`, …).

### 3.7 Config

```elixir
config :flare,
  router: MyApp.FlareApp.FlareRouter,                       # required
  global_keys: [:flare_active_tab, :flare_overlay_visible], # atoms
  role_resolver: {MyApp.Core.Accounts.User, :get_role, 1},
  enable_logging: true,                                     # errors always log
  user_state_timeout: 600_000,
  optimize: true                                            # binary gzip frames
```
Endpoint:
```elixir
socket "/socket", MyApp.Http.UserSocket,
  websocket: [compress: true, serializer: [{Flare.Serializer, "~> 2.0.0"}]],
  longpoll: false
```
UserSocket:
```elixir
channel "flare:*", Flare.Channel
def connect(%{"token" => t}, socket, _) do
  case MyApp.Core.Accounts.AuthToken.verify_token(t) do
    {:ok, user_id} -> {:ok, assign(socket, :user_id, user_id)}
    {:error, r}    -> {:error, %{reason: (if expired?(r), do: "session_expired", else: "invalid_token")}}
  end
end
def connect(_p, _s, _c), do: {:error, %{reason: "authentication_required"}}
def id(_), do: nil
```

---

## 4. Variables and state

### 4.1 Prefixes

| Prefix | Owner | Behavior |
|---|---|---|
| `flare_x` | Server | `assign` it. Diffed after every `handle_event`/`handle_info`. Cached in `UserState`. Restored on later joins **only if** declared in that screen's `state/*.json` or listed in `global_keys`. |
| `local_x` | Client | Declared in `state/*.json`. Never diffed or persisted. **Never `assign` on the server**: `Diff` strips it from patches, but `init.state` is unfiltered and would overwrite the client value. |
| `local_flare_pending_<action>` | SDK | `true` from tap until ACK/patch, then `false`. Use it for loading UI. |

**Client persistence of `local_*`.** The first declaration wins and the value survives navigation for the whole client session. Later screens' defaults for the same name are skipped. This includes typed input text. Reuse names deliberately, and use unique names per screen when you want a fresh default.

**Pre-registered by the client:**
- `local_dark_mode` (persisted).
- `local_drawer_open` and `local_end_drawer_open` (created on first open/close).
- `local_connection_lost_icon/title/message` and `local_screen_error_message` (built-in error screens).

You may use `local_dark_mode` in any layout without declaring it. Declaring it is harmless.

### 4.2 `state/<screen>.json`

```json
{
  "variables": [
    { "name": "flare_title",   "type": "string",  "value": "" },
    { "name": "flare_count",   "type": "integer", "value": 0 },
    { "name": "flare_price",   "type": "number",  "value": 0.0 },
    { "name": "flare_on",      "type": "boolean", "value": false },
    { "name": "flare_items",   "type": "array",   "value": [] },
    { "name": "flare_meta",    "type": "dict",    "value": {} },
    { "name": "local_text",    "type": "string",  "value": "" },
    { "name": "local_flare_pending_save", "type": "boolean", "value": false },
    { "name": "flare_lat",     "type": "number",  "value": 0.0, "exported": true }
  ]
}
```
Types are exactly `string | integer | number | boolean | array | dict`. Each entry needs `name`.

**Mandatory declarations**
1. Every `flare_*` the screen uses, so it is restored on revisit and the client knows its type. **Arrays and dicts are mandatory**: the Web client silently skips undeclared arrays/objects.
2. Every `local_*` bound by the layout (inputs' `text_variable`, toggles, plugin `result_var`).
3. Every `local_flare_pending_<action>` the layout *reads*, when actions use the URL form (`flare://action?flare_action=…`). Android auto-registers pending vars only by scanning for a JSON key named `"flare_action"`, not inside URL strings. Web scans both. Declaring is always safe.

Undeclared **primitive** `flare_*` values arrive in `init.state` and are type-inferred (the template's bottom bar relies on this). Still declare them.

### 4.3 Serialization rules for assigned values

- Values must be Jason-encodable: strings, numbers, booleans, lists, maps, atoms (become strings). **Never assign Ecto structs or tuples.** `DateTime`/`Date` encode, but format them to strings yourself (template: `Calendar.strftime`).
- Build list items as **string-keyed maps with non-nil primitives** (`nil → ""` / `0` / `false`).
- **Never assign `nil`** (also see the next rule). It is sent as `null` at `init`, which breaks on both clients.
- **Never delete a key or assign `nil` to "clear" UI.** Patches with `null` are ignored by both clients. Assign `""`, `0`, `false`, `[]`, or `%{}`.
- For `number` variables send floats (`5.0`). Android infers variable type from the JSON number and an integer could replace a double variable.
- Flare does flat-key diffing only. Changing one list element resends the whole list. Paginate large lists server-side (`flare_page`, `flare_has_more`).
- Global-key changes reach the originating screen via a second `patch` (the `{:state_update}` broadcast), not in the event's own patch.

### 4.4 `global_keys`

A key listed there is, when changed on any screen, saved via `UserState.update` and broadcast to **all** open channels of that user (other screens, scaffold regions). Template: `:flare_active_tab`, so the bottom bar highlight follows content screens. Everything not global is screen-local (saved with `save/2`, patched only to its own channel).

### 4.5 `"exported": true`

The variable's updates are mirrored one-way into the read-only `FlareExportedVariables` (Web: `window.FlareExportedVariables.get/subscribe/unsubscribe`; Android: `dev.flareframework.client.flare.export.FlareExportedVariables`) for native code outside DivKit. Native code cannot write back. The mirror updates on variable updates, not necessarily at first registration.

---

## 5. Layout JSON (DivKit 32.52.0)

### 5.1 Root

```json
{
  "card": {
    "log_id": "<screen>_screen",
    "states": [ { "state_id": 0, "div": { "type": "container", "orientation": "vertical",
      "width": { "type": "match_parent" }, "height": { "type": "match_parent" },
      "background": [{ "type": "solid", "color": "@{local_dark_mode ? '#0D0D12' : '#F9F9FB'}" }],
      "items": [] } } ]
  },
  "templates": {}
}
```

**Parsing is strict on Android.** `ParsingErrorLogger.ASSERT` means an invalid property or enum throws, and the user sees the screen-error fallback. Keep JSON valid.

**Do not use DivKit `templates`.** Android's factory parses only `card` and ignores `templates`. Keep `"templates": {}` and inline everything.

### 5.2 Conventions

- Expressions are `@{…}` and use **single quotes** inside (JSON owns the double quotes).
- `visibility`: `'visible' | 'invisible' | 'gone'`.
- Sizes: `{"type":"match_parent"}`, `{"type":"wrap_content"}`, `{"type":"fixed","value":N}`. Defaults (width match_parent, height wrap_content) are used throughout the template, so explicit sizes are optional [T]. Explicit sizes are recommended for `gallery`, `input`, and weighted children.
- `weight: 1` needs the child to be `match_parent` along the parent's orientation axis (template: `"width":{"type":"match_parent"},"weight":1` in horizontal rows).
- Colors: `#RRGGBB` or `#AARRGGBB`. `font_weight`: `regular|medium|bold` (template). Spacing: `paddings`/`margins` with `left/right/top/bottom`. `border`: `{"corner_radius":N,"stroke":{"color","width"}}`.
- Every `action` needs a `log_id` (static string; it is not an expression). Template log_ids like `btn_plus` are fine.
- Content that sits under the status bar or the Flare "island" needs top padding (~48–56). The template uses `"paddings":{"top":56,...}`. The template bottom bar is a fixed 64 high.
- Template-proven elements [T]: `container`, `text`, tap `action` on text/container, `visibility`/`text_color`/`background`/`alpha` expressions, nested ternaries. Standard DivKit [D]: `input`, `gallery`, `image`, `item_builder`, `pager`, `tabs`, `state`, `custom`, `slider`, `switch`.
- Text interpolation of non-strings works: `"Clicked @{flare_clicks} times"` [T].
- For empty states, have the server send a count or boolean (`flare_has_items`) and bind `visibility` to it. `len(array)` exists in DivKit but is not exercised here [?].

### 5.3 Inputs [D]

```json
{ "type": "input", "text_variable": "local_title", "hint_text": "Title",
  "hint_color": "#8A8A9E", "keyboard_type": "single_line_text", "font_size": 15,
  "text_color": "@{local_dark_mode ? '#FFFFFF' : '#1A1A24'}",
  "width": {"type":"match_parent"}, "height": {"type":"fixed","value":46},
  "paddings": {"left":12,"right":12},
  "background": [{"type":"solid","color":"@{local_dark_mode ? '#1C1C2E' : '#FFFFFF'}"}],
  "border": {"corner_radius":12} }
```
`local_title` must be declared (string). `keyboard_type` ∈ `single_line_text, multi_line_text, phone, number, email, uri, password`. Flare cannot reset a `local_` value from the server (§4.1). Clearing an input after submit needs a DivKit-side mechanism [?].

### 5.4 Actions: three families (routed by URL **host**)

| URL | What | Server? | Result |
|---|---|---|---|
| `flare://action?flare_action=NAME&k=v` | Server event | yes | next `patch` |
| `flare://clienttask?task=ID&k=v` | Sync on-device task | no | none |
| `flare://clientplugin?plugin=ID&result_var=VAR&…` | Async native capability | no (opt-in) | dict in `VAR` |

Unknown `flare://` hosts are ignored.

**A. `flare://action`**
```json
"action": { "log_id": "btn_save",
  "url": "flare://action?flare_action=save_profile&name=@{encodeUri(local_name)}&id=@{encodeUri(getStringFromDict(item,'id'))}" }
```
- DivKit resolves `@{…}` inside `url` (including functions and `item_builder` scope) before the SDK parses it. Query values are percent-decoded by the client. Always `encodeUri` free text.
- Server: `def handle_event("save_profile", %{"name" => name, "id" => id}, socket)`.
- Payload form (`"payload":{"flare_action":"x","k":"@{local_k}"}`) is legacy: only top-level string `@{var}` is resolved, with no functions or loop scope. Don't generate it.
- **Local-only intercepts** (never hit the server, no pending lock): `toggle_dark_mode`, `open_drawer`, `close_drawer`, `open_end_drawer`, `close_end_drawer`. They set `local_dark_mode` (persisted), `local_drawer_open`, `local_end_drawer_open`.
- A tap whose action is already in flight is ignored (double-tap guard).
- Prefer action names unique across regions. The Web guard reads the *global* pending variable, so the same name in two mounts blocks each other there.
- Missing `flare_action` means the tap is ignored with a warning.

**B. `flare://clienttask`**: built-in IDs (registered on both platforms):

| `task` | params |
|---|---|
| `open_browser` | `url` (http/https only) |
| `force_logout` | – |
| `haptic` | `style` |
| `show_alert` | `title`, `message`, `button` (Android) |
| `show_scaffold` / `hide_scaffold` | `region` |
| `retry_connection` | – |

```json
"action": {"log_id":"b","url":"flare://clienttask?task=open_browser&url=@{encodeUri('https://example.com')}"}
```
Unknown task shows an "Action unavailable" toast.

**C. `flare://clientplugin`**
```json
"action": {
  "log_id": "btn_pick",
  "url": "flare://clientplugin?plugin=file_pick&result_var=local_pick&on_success=picked&on_error=pick_failed&on_cancel=pick_cancelled&timeout_ms=30000&folder=@{encodeUri(local_folder)}",
  "payload": { "params": { "accept": "image/*" }, "expect_fields": ["file_url","name"] }
}
```
- `plugin` and `result_var` are required. `on_*` and `timeout_ms` (default 30000) are optional.
- **Input.** Dynamic values go in URL query params (every non-reserved key becomes a plugin param). `payload.params` is **static only** (never expression-resolved). Reserved URL keys: `plugin, result_var, on_success, on_error, on_cancel, timeout_ms`.
- **Output.** The result is written as a dict to `result_var`: `{"status":"ok|error|cancelled|unavailable","data":{…}|null,"error":{"code","message"}|null}`. `expect_fields` is a shallow key allowlist on `data` for `ok`.
- **Error codes (frozen):** `PERMISSION_DENIED, USER_CANCELLED, UNAVAILABLE, TIMEOUT, INVALID_INPUT, SESSION_EXPIRED, UNKNOWN`. Unregistered plugin means `unavailable`. Timeout means `error/TIMEOUT`.
- `on_success` etc. fire an ordinary `flare://action` with **only** `flare_action` in the payload. **The plugin data is not sent to the server.** To send it, bind the data into a separate tap URL.
- Declare `result_var` as `dict` with a full-shape default to avoid missing-key errors before the first result:
  `{"name":"local_pick","type":"dict","value":{"status":"idle","data":{"name":""},"error":{"code":"","message":""}}}`.
  Read with `getStringFromDict(local_pick,'status')` and `getStringFromDict(getDictFromDict(local_pick,'data'),'name')`. The Flare protocol doc also uses dot access (`local_pick.status`) [?], so prefer the getters.
- The result is dropped silently if the originating mount is gone.

### 5.5 Dynamic lists: `item_builder`

Never hardcode repeated rows. Use `item_builder` on a `container` (inline) or `gallery` (scrolls).

```json
{ "type": "gallery", "orientation": "vertical",
  "width": {"type":"match_parent"}, "height": {"type":"match_parent"}, "weight": 1, "item_spacing": 8,
  "item_builder": {
    "data": "@{flare_tasks}",
    "data_element_name": "task",
    "prototypes": [
      { "selector": "@{getBooleanFromDict(task, 'done')}",
        "div": { "type":"text", "text":"✅ @{getStringFromDict(task,'title')}" } },
      { "div": { "type":"container", "orientation":"horizontal",
          "paddings": {"left":14,"right":14,"top":12,"bottom":12},
          "background": [{"type":"solid","color":"@{local_dark_mode ? '#1C1C2E' : '#FFFFFF'}"}],
          "border": {"corner_radius":12},
          "items": [ { "type":"text", "text":"⬜ @{getStringFromDict(task,'title')}",
                       "width":{"type":"match_parent"}, "weight":1 } ],
          "action": { "log_id":"btn_toggle",
            "url":"flare://action?flare_action=toggle_task&id=@{encodeUri(getStringFromDict(task,'id'))}" } } }
    ]
  } }
```
1. Declare the array: `{"name":"flare_tasks","type":"array","value":[]}` (mandatory).
2. Assign a list of **string-keyed maps** with non-nil primitives.
3. Read fields with `getStringFromDict(el,'k')`, `getIntegerFromDict`, `getNumberFromDict`, `getBooleanFromDict`, `getDictFromDict`, `getArrayFromDict`. **No dot syntax** (`@{task.title}`) inside loops. Avoid `getOpt…` variants, whose argument order is unverified [?]. Guarantee keys server-side instead.
4. The element name defaults to `it` if `data_element_name` is omitted. Always set it. `@{index}` is the 0-based index [D].
5. Prototypes are tried in order. The first whose `selector` is true is used. Omit `selector` on the last as the fallback.
6. **Loop actions must carry data in `action.url`** with `encodeUri`. `payload` cannot see loop variables.
7. Pending vars are per action *name*, not per row. All rows with the same action dim together while one is in flight (also a double-tap guard).

### 5.6 Pending-state UI

```json
"alpha": "@{local_flare_pending_save ? 0.5 : 1.0}",
"text":  "@{local_flare_pending_save ? 'Saving...' : 'Save'}"
```
(+ declare `local_flare_pending_save` boolean in state JSON for Android).

### 5.7 Native panes: `custom`

```json
{ "type":"custom", "custom_type":"placeholder_pane", "id":"p1",
  "height":{"type":"fixed","value":160}, "custom_props":{"title":"Hello"} }
```
Built-in: `placeholder_pane` (`title`). Keep `custom_props` flat and primitive. On Web they become HTML attributes (strings: coerce yourself). Nested `items` inside `custom` are ignored on Android.

---

## 6. Authentication and authorization

- **Flare never issues tokens.** The host app does (template: `AuthController` + Joken JWT in `AuthToken`). Template details:
  - Login and register tokens last 86 400 s.
  - Guests get `"guest_" <> 16 hex` and a 2 592 000 s token. Guests have **no** `users` row, but they own data keyed by string (e.g. `counters.owner_id`).
  - `POST /auth/login {email,password}`; `/auth/register {email,password,first_name,last_name}`; `/auth/guest {}`. Errors return `{"error": msg}`.
- Tokens are signed, not encrypted, and not revocable. Clearing the client token does not invalidate a copy.
- **Authorization priority** (runs before `mount`):
  1. A screen-defined `authorize/2` (router `roles:` is then ignored).
  2. Router `roles:` via `role_resolver`.
  3. Open to any authenticated user, guests included.
- To block guests: `def authorize("guest_" <> _, _), do: {:error, :guests_not_allowed}` plus `def authorize(_, _), do: :ok`.

---

## 7. State flow patterns

**DB-backed event (template Counter pattern)**
```elixir
def mount(_p, socket) do
  {:ok, c} = CounterRecord.get_or_create_for_owner(socket.user_id)
  {:ok, load_counter(socket, c)}
end

def handle_event("increment", _payload, socket) do
  {:ok, c} = CounterRecord.get_or_create_for_owner(socket.user_id)
  {:ok, u} = CounterRecord.increment(c)
  {:noreply, load_counter(socket, u, :auto)}   # also updates this user's other devices
end

defp load_counter(socket, c) do
  socket |> assign(:flare_count, c.current_count)
         |> assign(:flare_last_updated, format_time(c.last_updated_at))
end
defp load_counter(socket, c, target),
  do: Flare.cross_device_update(socket, %{flare_count: c.current_count,
        flare_last_updated: format_time(c.last_updated_at)}, target)
```
Pattern: **mount reads DB, handle_event writes DB then assigns the result.** Keep all Ecto in `core/`.

**Reuse restored state in `mount`**: `Map.get(socket.assigns, :flare_x, default)`. Restored values are already in `socket.assigns` when `mount` starts.

**Timers**: `mount` → `Process.send_after(self(), :refresh, 5_000)`; `handle_info(:refresh, socket)` reschedules and assigns; keep a catch-all `handle_info`.

**Navigation**: `{:noreply, navigate(socket, "other", %{"id" => id})}`. The target receives `params` as a string-keyed map.

**Logout**: `{:noreply, clear_login_token(socket)}` (optionally `Flare.UserState.stop(socket.user_id)`).

---

## 8. Shared multi-user screens

```elixir
def topic(_uid, %{"code" => c}), do: "room:#{String.upcase(c)}"
def topic(_uid, _p), do: :default
```
- The channel subscribes to `"broadcast:room:<CODE>"` and tracks Presence (after authorization).
- Broadcast: `Flare.broadcast_to_topic("room:#{code}", %{flare_msg: m})`. Receivers patch their own assigns.
- React to joins/leaves:
```elixir
def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
  n = "broadcast:room:#{socket.assigns.flare_code}" |> Flare.Presence.list() |> map_size()
  {:noreply, assign(socket, :flare_online, n)}
end
def handle_info(_m, socket), do: {:noreply, socket}
```
- The Presence topic always has the `"broadcast:"` prefix.
- Join params reach `topic/2`, `authorize/2`, and `mount/2`. On Web the URL is `/<screen>?code=ABC`. On Android, the dev client URL path and query give the entry screen and params.

---

## 9. Scaffold and multi-mount

- The client keeps a **content mount** plus **persistent mounts**, each with its own channel, its own rendered view, and its own pending set. All mounts share **one** DivKit variable store. This is how `local_dark_mode` set anywhere affects every region.
- Persistent regions are joined once at socket open (with `{}` params) and never left. `navigate` only affects content.
- **Template configuration: only `content` + `bottom_bar`.**
  - Web `index.html`: `persistentScreens:[{screen:"bottom_bar",region:"bottom_bar"}]`, `scaffoldRegions:["bottom_bar"]`.
  - Android: `persistentMounts.put("bottom_bar", …)`, `SCAFFOLD_REGIONS = ["bottom_bar"]`, `fl_bottom_bar` in `activity_flare_client.xml`.
- To add `top_bar`, `drawer`, `end_drawer`, or `overlay`, change **all four** places:
  1. Router: add `screen "top_bar", …Scaffold.TopBar, region: :top_bar` and include the region in screens' `scaffold:` lists.
  2. Web `index.html` config.
  3. Android `FlareClientActivity` (add the `Mount`s; extend `SCAFFOLD_REGIONS`).
  4. Android `activity_flare_client.xml` (add `FrameLayout`s with ids `fl_top_bar`, `fl_drawer`, `fl_end_drawer`, `fl_overlay`; use the real class names `dev.flareframework.client.TransitionOverlayView` and `…island.AmbientIslandView`).
- Web `index.html` already contains containers for the extra regions.
- `overlay` is persistent but intentionally **not** a scaffold-toggle region. It governs its own visibility via a variable (e.g. `flare_overlay_visible`, which is a template global key).
- More regions means more channels and memory.
- Region screens are normal screens. **Template bottom bar:**

```elixir
defmodule MyApp.FlareApp.Scaffold.BottomBar do
  use Flare.Screen
  screen_dir __DIR__
  use_cache true
  @impl true
  def mount(_p, socket), do: {:ok, assign(socket, flare_bottom_bar_visible: true, flare_active_tab: "home")}
  @impl true
  def handle_event("tab_tap", %{"tab" => tab}, socket) do
    socket |> assign(:flare_active_tab, tab) |> navigate(tab) |> then(&{:noreply, &1})
  end
end
```
Layout: a horizontal container, height 64, children are weighted vertical containers (emoji text + label text) with
`"action":{"log_id":"btn_tab_home","url":"flare://action?flare_action=tab_tap&tab=home"}`.
Label color: `@{flare_active_tab == 'home' ? '#8e44ad' : (local_dark_mode ? '#9090a8' : '#888888')}`.

A tab-like screen that navigates by other means should itself `assign(:flare_active_tab, "<tab>")` so the bar highlight follows (the key is global).

---

## 10. Writing client extensions

**Rule:** extensions never live in core (`:flareclient` on Android, `src/flareclient/` on Web). They live in `:flareclient-extensions-builtin`, `:flareclient-extensions-community`, or the app, and are registered explicitly at startup. Later registrations override earlier ones with the same id (a warning is logged). Order: builtin → community → app.

### Android (Java)

Register in `app/src/main/java/dev/flareframework/app/FlareExtensions.java` (`registerAll()`, called from `MainApplication.onCreate()`, which the manifest declares).

```java
// Task: sync, main thread, no result
public class CopyTextTask implements FlareClientTask {
  public static final String ID = "copy_text";
  @Override public String id() { return ID; }
  @Override public void execute(Activity host, JSONObject params) {
    ClipboardManager cm = (ClipboardManager) host.getSystemService(Context.CLIPBOARD_SERVICE);
    cm.setPrimaryClip(ClipData.newPlainText("flare", params.optString("text", "")));
  }
}
// registerCommunityTasks(): new CopyTextTask().register();

// Plugin: async, MUST call callback.onResult exactly once on every path
public class DeviceInfoPlugin implements FlareClientPlugin {
  @Override public String id() { return "device_info"; }
  @Override public void launch(Activity host, JSONObject params,
                               FlareClientPluginContext ctx, FlareClientPluginCallback cb) {
    try {
      JSONObject d = new JSONObject();
      d.put("model", android.os.Build.MODEL);
      cb.onResult(FlareClientPluginResult.ok(d));
    } catch (Exception e) {
      cb.onResult(FlareClientPluginResult.error("UNKNOWN", String.valueOf(e.getMessage())));
    }
  }
}
// registerCommunityPlugins(): new DeviceInfoPlugin().register();
```
- Result factories: `ok(JSONObject)`, `error(code,msg)`, `cancelled()`, `unavailable(id)`, `timeout()`, `unknown(Throwable)`.
- Context: `getAuthToken()`, `getBaseHttpUrl()`, `getScreenName()`, `notifyAuthFailure()`. **Read live every time, never cache.** Call `notifyAuthFailure()` on your own HTTP 401.
- Permissions: `FlarePluginPermissions.request((AppCompatActivity) host, new String[]{…}, (allGranted, perMap) -> …)`. For other result-launching UI use `host.getActivityResultRegistry().register(UUID-key, contract, cb)`. Never `registerForActivityResult` inside `launch`.
- Panes implement `FlareNativePaneProvider`: `id()`, `createView(Context, JSONObject props, FlareNativePaneContext)`, `bindView(View, JSONObject, ctx)`, `release(View)`, then `.register()`. Pane context: `getScreenName/getAuthToken/getBaseHttpUrl/notifyAuthFailure/setVariable(name,Object)/fireAction(name,JSONObject)`. Exceptions inside panes are caught and replaced by a red placeholder.
- Extension modules depend only on `:flareclient`. Use package `dev.flareframework.extensions.community.<…>` (the dumped community directory path omits `dev/`; fix it when adding code).

### Web (JS), register in `src/app/flareclient-extensions.js` (`registerAll()`), then `npm run build`

```js
registerClientTask({ id: "copy_text", execute(params) { navigator.clipboard?.writeText(params.text || ""); } });

registerClientPlugin({
  id: "device_info",
  launch(params, context, callback) {
    callback(ClientPluginResult.ok({ ua: navigator.userAgent }));   // exactly once
  }
});

registerNativePane({
  id: "my_pane",                       // custom element tag: flare-pane-my-pane
  watchedVariables: ["flare_title"],   // optional; bindView receives {varName:newVal}
  createView(container, props, paneContext) { container.textContent = props.title || ""; return container; },
  bindView(view, props, paneContext) { /* … */ },
  release(view) {}
});
```
- Imports: `registerClientTask` from `../flareclient/task/flare-client-task-registry.js`, `registerNativePane` from `../flareclient/nativepane/flare-native-pane-registry.js`, `registerClientPlugin` from `../flareclient/plugin/flare-client-plugin-registry.js`, result helpers from `../flareclient/plugin/flare-client-plugin-result.js` (`ok, error, cancelled, unavailable, timeoutResult, unknownError`).
- Plugin context: `getAuthToken(), getBaseHttpUrl(), getScreenName(), notifyAuthFailure()`.
- `props` are always strings (HTML attributes). **`paneContext` is `null` on Web** (§12 #2). Use `window.__flareClient__` if you must reach the client.

---

## 11. Required output when asked to build a screen

Produce, in order:
1. (Optional) `core/` context/schema + migration. No Flare references.
2. `state/<name>.json`: all `flare_*`, all bound `local_*`, all read `local_flare_pending_*`, `dict` result vars.
3. `layout/<name>.json`: DivKit card, `templates:{}`, expression-driven dark mode, actions via URL query + `encodeUri`.
4. `<name>.ex`: `use Flare.Screen`, `screen_dir __DIR__`, `mount/2`, `handle_event/3` clauses plus a catch-all, `handle_info/2` catch-all if you implement it.
5. Router line (`screen "<name>", Module, scaffold: [...]`).
6. If you touched client code, remind the user to `npm run build` (web) / rebuild the Android app. Remind them to restart the Phoenix server (dev has `code_reloader: false`).

### Complete example: tasks screen

`state/tasks.json`
```json
{ "variables": [
  { "name": "flare_tasks", "type": "array",   "value": [] },
  { "name": "flare_error", "type": "string",  "value": "" },
  { "name": "local_new_title", "type": "string", "value": "" },
  { "name": "local_flare_pending_add_task", "type": "boolean", "value": false }
] }
```

`tasks.ex`
```elixir
defmodule MyApp.FlareApp.Screens.Tasks do
  use Flare.Screen
  alias MyApp.Core.Tasks          # your Ecto context: list_for_user/1, create_for_user/2, toggle_for_user/2

  screen_dir __DIR__
  use_cache false

  @impl true
  def authorize("guest_" <> _, _), do: {:error, :guests_not_allowed}
  def authorize(_, _), do: :ok

  @impl true
  def mount(_params, socket),
    do: {:ok, assign(socket, flare_tasks: items(socket.user_id), flare_error: "")}

  @impl true
  def handle_event("add_task", payload, socket) do
    title = payload |> Map.get("title", "") |> String.trim()

    if title == "" do
      {:noreply, socket |> assign(:flare_error, "Title cannot be empty.") |> haptic(:error)}
    else
      {:ok, _} = Tasks.create_for_user(socket.user_id, title)

      socket
      |> assign(:flare_error, "")
      |> Flare.cross_device_update(%{flare_tasks: items(socket.user_id)}, :auto)
      |> haptic(:success)
      |> then(&{:noreply, &1})
    end
  end

  def handle_event("toggle_task", %{"id" => id}, socket) do
    {:ok, _} = Tasks.toggle_for_user(socket.user_id, id)
    {:noreply, Flare.cross_device_update(socket, %{flare_tasks: items(socket.user_id)}, :auto)}
  end

  def handle_event("go_home", _payload, socket), do: {:noreply, navigate(socket, "home")}
  def handle_event(_ev, _payload, socket), do: {:noreply, socket}

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  defp items(user_id) do
    user_id |> Tasks.list_for_user()
    |> Enum.map(&%{"id" => to_string(&1.id), "title" => &1.title || "", "done" => &1.done == true})
  end
end
```

`layout/tasks.json`
```json
{
  "card": { "log_id": "tasks_screen", "states": [ { "state_id": 0, "div": {
    "type": "container", "orientation": "vertical",
    "width": {"type":"match_parent"}, "height": {"type":"match_parent"},
    "background": [{"type":"solid","color":"@{local_dark_mode ? '#0D0D12' : '#F9F9FB'}"}],
    "paddings": {"top":56,"left":20,"right":20,"bottom":16},
    "items": [
      { "type":"text", "text":"My Tasks", "font_size":24, "font_weight":"bold",
        "text_color":"@{local_dark_mode ? '#FFFFFF' : '#1A1A24'}", "margins":{"bottom":16} },
      { "type":"container", "orientation":"horizontal", "margins":{"bottom":12}, "items":[
        { "type":"input", "text_variable":"local_new_title", "hint_text":"New task...", "hint_color":"#8A8A9E",
          "text_color":"@{local_dark_mode ? '#FFFFFF' : '#1A1A24'}",
          "width":{"type":"match_parent"}, "height":{"type":"fixed","value":46}, "weight":1,
          "background":[{"type":"solid","color":"@{local_dark_mode ? '#1C1C2E' : '#FFFFFF'}"}],
          "border":{"corner_radius":12}, "paddings":{"left":12,"right":12}, "margins":{"right":8} },
        { "type":"text", "text":"@{local_flare_pending_add_task ? '...' : 'Add'}",
          "alpha":"@{local_flare_pending_add_task ? 0.5 : 1.0}", "font_weight":"bold", "text_color":"#FFFFFF",
          "text_alignment_horizontal":"center", "text_alignment_vertical":"center",
          "width":{"type":"wrap_content"}, "height":{"type":"fixed","value":46},
          "background":[{"type":"solid","color":"#8E44AD"}], "border":{"corner_radius":12},
          "paddings":{"left":18,"right":18},
          "action":{"log_id":"btn_add_task",
            "url":"flare://action?flare_action=add_task&title=@{encodeUri(local_new_title)}"} } ] },
      { "type":"text", "text":"@{flare_error}", "font_size":13, "text_color":"#FF453A",
        "visibility":"@{flare_error == '' ? 'gone' : 'visible'}", "margins":{"bottom":12} },
      { "type":"gallery", "orientation":"vertical",
        "width":{"type":"match_parent"}, "height":{"type":"match_parent"}, "weight":1, "item_spacing":8,
        "item_builder": { "data":"@{flare_tasks}", "data_element_name":"task", "prototypes":[
          { "div": { "type":"container", "orientation":"horizontal",
            "background":[{"type":"solid","color":"@{local_dark_mode ? '#1C1C2E' : '#FFFFFF'}"}],
            "border":{"corner_radius":12}, "paddings":{"left":14,"right":14,"top":12,"bottom":12},
            "items":[ { "type":"text",
              "text":"@{getBooleanFromDict(task,'done') ? '✅ ' : '⬜ '}@{getStringFromDict(task,'title')}",
              "font_size":15, "text_color":"@{local_dark_mode ? '#FFFFFF' : '#1A1A24'}",
              "width":{"type":"match_parent"}, "weight":1 } ],
            "action":{"log_id":"btn_toggle",
              "url":"flare://action?flare_action=toggle_task&id=@{encodeUri(getStringFromDict(task,'id'))}"} } } ] } }
    ]
  } } ] },
  "templates": {}
}
```
Router: `screen "tasks", MyApp.FlareApp.Screens.Tasks, scaffold: [:bottom_bar]`

---

## 12. Behaviors of the current clients (verified in the source)

1. **Bottom bar and `scaffold:`/`hide_scaffold` on navigation.** The transition overlay's `hide()` runs `showScaffold("bottom_bar")` on every content `init`, on Web and Android. So `scaffold: []` (or omitting `:bottom_bar`) and `hide_scaffold` issued in the same cycle as `navigate` are undone for `bottom_bar`. Treat `bottom_bar` visibility as always-on after a load. Hiding it reliably requires a later patch or a tap-time `flare://clienttask?task=hide_scaffold&region=bottom_bar`. The same overlay also hides the bar while the error card is showing, which is intended.
2. **Web native panes get `paneContext = null`**, because registration happens before `FlareClient` initializes the registry.
3. **Android ignores DivKit `templates`.**
4. **Android `layout_update` does not register new variables**, so it re-renders only. Web re-registers and keeps values.
5. **`null` in a patch is ignored** on both clients (Web: `value !== null`; Android: skips `JSONObject.NULL`).
6. **Pending-var auto-registration**: see §4.2 #3.
7. **Web double-tap guard is global per action name** (Android: per mount).
8. **Plugin `on_*` carries no data** (§5.4 C).
9. **`local_*` first declaration wins** for the whole client session (§4.1).
10. **Web `haptic` directive ignores `style`** (the `haptic` clienttask honors it).
11. **Web `store_login_token` uses `localStorage`.**
12. **Legacy `local_flare_native_action`** (`NativeFeatureBridge`) works on Android only (a QR *simulation* plus `open_browser`), leaves pending locks, and is unsupported on Web. Don't use it. Use clienttask/clientplugin.
13. **Failed first loads on Android**: two failed joins, including `unauthorized`, before any content has loaded show the blocking "connection/sign out" screen. After the first successful load, a failed screen shows the per-screen error fallback instead.
14. **Web/Android URL entry**: Web path `/<screen>` and `?k=v` become join params (`/` = entry screen `home`). Android's dev client builds the same from the URL typed in.

---

## 13. Outdated documentation: ignore these

- `Flare.Commands` (`commands.ex`) still exists but targets `socket.commands`, which `Flare.Socket` no longer has. Calling it raises `KeyError`. READMEs that mention `store_token`, `clear_storage`, `push_command_to_user`, `"commands"` envelopes, `Flare.push_command_to_user/4`, or `Phoenix.Token` signing are outdated. The real names are `Flare.Directives`, `store_login_token`, `clear_login_token`, `push_directive_to_client`, `"directives"`.
- The README claim that the template's demo credentials bypass the database is outdated. The template authenticates against the `users`/`identities` tables.
- `flare_demo`/`FlareDemo.AuthController` named in `UserState` docs: use the template's `AuthController`.
- `scaffold/README.md` Android XML uses `com.example.flare_android_client.TransitionOverlayView`. The real class is `dev.flareframework.client.TransitionOverlayView`.
- `config :flare, endpoint:` in the template config is unused by Flare.

---

## 14. Troubleshooting map

| Symptom | Cause |
|---|---|
| List never appears (Web) | `flare_*` array/dict not declared in `state/*.json` |
| Pending dim never works on Android | `local_flare_pending_<a>` not declared (URL-form actions) |
| Value doesn't come back after navigating away/back | Not declared in that screen's state JSON and not a `global_key` |
| `:auto` didn't update another screen | Key not declared in *that* screen's state JSON |
| Field won't clear | Assigned `nil`/removed key; assign `""`/`0`/`false`/`[]` instead |
| Join error `unauthorized` | `authorize/2` or `roles:` mismatch (strings vs atoms) or missing `role_resolver` |
| Android shows "Error rendering screen" | Invalid DivKit JSON/enum (strict parsing) or `templates` use |
| Web changes not visible | Forgot `npm run build` |
| `.ex` changes not visible | Server needs restart (template `code_reloader: false`) |
| JSON change not visible | Cached screen: set `use_cache false`, restart, or `Flare.update_layout/2` |
| Event ignored | Missing `flare_action` in URL, or the same action already in flight |
| Channel crashes on tap | `handle_event` raised or returned a non-`{:noreply,_}`/`{:error,_}` value |
| Item row action has empty params | Loop variable used in `payload` instead of `url` |

---

## 15. API cheat sheet (complete list: anything else doesn't exist)

```
Screen:      use Flare.Screen · screen_dir/1 · use_cache/1 · mount/2 handle_event/3 handle_info/2 authorize/2 topic/2
Socket:      assign/2 (keyword list) · assign/3 (atom key) · fields user_id screen_module screen_name assigns directives
Directives:  navigate/2,3 · show_alert/3,4 · store_login_token/2 · clear_login_token/1 · haptic/1,2 · hide_scaffold/2 · show_scaffold/2
Router:      use Flare.Router · screen/2,3 (opts: roles, scaffold, region) · registered_screens/0
Flare:       push_to_user/3 · push_directive_to_client/3,4 · update_layout/2 · broadcast_to_screen/2 · broadcast_to_topic/2
             cross_device_update/2,3 (returns socket) · sync_user_state/2 (map | fun/1)
UserState:   ensure_started/1 · update/2 · update_with/2 · save/2 · get_all/1 · invalidate/2 · stop/1
Layout:      init_cache/0 · warm_cache/1 · invalidate/1 · declared_variable_names/2
Diff:        compute/2 · empty?/1 · split/2
Presence:    Phoenix.Presence API (Flare.Presence.list/1 …)
Client URLs: flare://action?flare_action=… | flare://clienttask?task=… | flare://clientplugin?plugin=…&result_var=…
Built-in local actions: toggle_dark_mode open_drawer close_drawer open_end_drawer close_end_drawer
Built-in tasks: open_browser force_logout haptic show_alert show_scaffold hide_scaffold retry_connection
Built-in pane: placeholder_pane
Reserved client vars: local_dark_mode local_drawer_open local_end_drawer_open local_flare_pending_<action>
                      local_connection_lost_{icon,title,message} local_screen_error_message
```

---

## 16. Final pre-flight checklist (run it on every generated screen)

- [ ] `use Flare.Screen` followed immediately by `screen_dir __DIR__`; `mount/2` defined.
- [ ] Router name = JSON file names; screen registered; `scaffold:` set deliberately.
- [ ] Every `assign` key is an atom, and `assign/2` receives a keyword list, never a map.
- [ ] No `local_*` assigns, no `nil` assigns, no structs/tuples, no directives in `mount`.
- [ ] Every `flare_*`, bound `local_*`, read `local_flare_pending_*`, and plugin `result_var` is declared with the right type; arrays/dicts are declared.
- [ ] Actions use `flare://action?flare_action=…&k=@{encodeUri(…)}`; loop data only in `url`; unique action names.
- [ ] `handle_event` has a catch-all clause; query values are parsed as strings; every clause returns `{:noreply, socket}` (or `{:error, _}`); `handle_info` returns `{:noreply, socket}`.
- [ ] List rows are string-keyed maps; `item_builder` uses `getXFromDict`, no dot syntax, and a declared array.
- [ ] DivKit JSON: `card.log_id`, `state_id`, `"templates": {}`, `log_id` on each action, single quotes in expressions, valid enums, top padding ~56.
- [ ] Real-time sync chosen deliberately: `cross_device_update` (same user, `:auto` needs declarations in each screen), `global_keys`, `broadcast_to_topic` (multi-user).
- [ ] Reminders given: rebuild web client / restart server / rebuild Android when relevant.