# FLARE: Complete Code-Generation Specification

Stack: Elixir ≥ 1.14 · Phoenix ~> 1.8 · Flare 0.1.0 (path dependency) · DivKit 32.52.0 (Web `@divkitframework/divkit`, Android `com.yandex.div:*`, iOS `divkit-ios` exact 32.52.0).

This guide was derived from the source code, not from the READMEs. Several README sections are outdated (see §13). **When this guide and a README disagree, this guide wins.** For wire/protocol details read `FLARE_PROTOCOL_GUIDE.md` (companion file).

Evidence tags:
- **[T]** proven by the shipped template or framework source.
- **[D]** standard DivKit behavior, not exercised in the template. Follow DivKit docs.
- **[?]** not verifiable from this codebase. Avoid it or test it first.

---

## 0. Ground rules for generating code

1. A Flare screen is **one Elixir module + `layout/<name>.json` + (almost always) `state/<name>.json` + one router line**. Nothing else: no HTML, HEEx, LiveView, REST endpoints for UI, JS/Kotlin/Swift for ordinary screens.
2. The server owns state and logic. Clients only render DivKit JSON, send taps, and apply patches.
3. Variable prefixes are a hard contract: `flare_*` server-owned · `local_*` client-owned · `local_flare_pending_<action>` SDK-managed.
4. Put dynamic action parameters in the **`action.url` query string** wrapped in `encodeUri(...)`. Never in `action.payload`.
5. Use **`Flare.Directives`** (auto-imported). Never use `Flare.Commands`, `store_token`, `clear_storage`, `push_command_to_user` (dead, §13).
6. Only use APIs listed in §3 and §15. If a function is not listed, it does not exist.
7. **Output format (the user copy-pastes everything and tests manually; you cannot run code):**
   - Always give **complete files**, never fragments, never "…rest unchanged".
   - Put the file path as a heading above every code block (e.g. `lib/my_app/flare_app/screens/tasks/tasks.ex`).
   - For edits to an existing file, give the full updated file (or, for a huge file, exact find/replace blocks with enough context to be unambiguous).
   - End with a short "After pasting" list: what to rebuild/restart (§11).
   - Do not invent modules, Ecto fields, or config keys. If you need a table that doesn't exist, include the migration + schema.
8. **Layouts are identical for every user.** The layout file is static per screen name and is cached by hash (§1.1). Personalize with state variables (`flare_*`), never by generating different layout JSON per user.
9. **Reserved join param: `_layout_hash`.** Never use that key in `navigate/3` params or in your own params. The server strips it before `topic/2`, `authorize/2`, `mount/2`.
10. **State is explicit.** A plain `assign` is screen-local and dies with the screen. The database is the source of truth: read it in `mount/2`. Use `put_user_state`/`get_user_state` only for cheap navigation memory (§4.6), and `global_keys` only for values that must stay in sync across all of a user's open screens.
11. **Paginate lists.** Every list rendered with `item_builder` should be paginated on the server whenever it can grow beyond a few dozen rows (§5.5). Diffing is flat-key, so one changed row resends the whole array on every patch. Only send the full table when it is known to be small.
---

## 1. Architecture and wire lifecycle

```
Host Phoenix app  <app>/lib/<app>/
  core/        Ecto schemas, contexts (NEVER reference Flare.*)
  http/        Endpoint, HttpRouter, AuthController, PageController, UserSocket
  flare_app/   FlareRouter, dock/, screens/
Flare library  flare/lib/
  Flare                 public push/broadcast/sync API
  Flare.Application     ETS cache, Registry, UserSupervisor, PubSub, Presence, warms cache
  Flare.Channel         Phoenix.Channel for topic "flare:<screen_name>"
  Flare.UserStateStore  per-user in-memory store of flare_* values (lazy GenServer per user_id) + screen API
  Flare.Janitor         only when config distributed: true
  Flare.Layout          ETS layout cache + layout hash + envelope builders
  Flare.Diff            flat-map diff (strips local_*)
  Flare.Presence        Phoenix.Presence for shared screens
  Flare.Serializer      JSON text frames or v1 gzip binary frames
Clients  flare-web-client/  flare-android-client/  flare-ios-client/
  Mounts (content + persistent dock), one shared DivKit variable store,
  FlareScreenCache (hash cache), action router (flare://action | clienttask | clientplugin),
  native panes, responsive dock (bottom bar on compact/mobile, 96-wide left sidebar on wide/tablet/desktop)
```

### Lifecycle (exact order)

1. **HTTP auth.** `POST /auth/login`, `/auth/register`, `/auth/guest` → `{"token": "<jwt>"}`.
2. **WebSocket** `/socket?token=<jwt>`. Host `UserSocket.connect/3` verifies and does `assign(socket, :user_id, id)`. No/invalid token → connection rejected (`authentication_required`, `session_expired`, `invalid_token`). A token-less connect is rejected by the template (older client comments claiming the server issues a guest token are outdated).
3. **Join `flare:<screen_name>`** with optional params (string-keyed map; clients add `_layout_hash` when they hold a cached layout). `Flare.Channel` then:
   1. Rejects if `user_id` nil (`authentication_required`).
   2. Pops `_layout_hash` out of params.
   3. Subscribes to `"user:#{user_id}"`, `"screen:#{user_id}:#{screen}"`, `"broadcast:#{screen}"` (or `"broadcast:#{custom}"` from `topic/2`). **No per-user process is started at join**; the store is created lazily on the first write.
   4. Resolves module via `router.screen_for!(screen)`.
   5. **Authorizes** (`authorize/2`, else router `roles:`, else open). Failure → `{"reason":"unauthorized","detail":...}`; `mount` never runs.
   6. Restores **only `global_keys`** from the user store into `socket.assigns` (skipped entirely if no `global_keys` are configured). Everything else starts clean; `mount/2` reads remembered values explicitly with `get_user_state/3`.
   7. If `topic/2` returned a custom topic: `Flare.Presence.track(self(), "broadcast:<custom>", user_id, %{})`.
   8. Calls `mount(params, socket)`. `{:error, r}` → `mount_rejected`.
   9. Join OK, then pushes **`init`** (full, or "layout cached" variant, §1.1).
4. **Tap.** Client pushes `event`. Server runs `handle_event/3`, diffs old vs new assigns, splits global vs screen keys, saves+broadcasts global keys, pushes **`patch`** (only if diff or directives non-empty) and replies `:ok`. Screen-local keys are patched to the client but **not** stored.
5. **Terminate.** Only `global_keys` are flushed to the store. Plain assigns die with the screen unless saved with `put_user_state/2,3`.

### Wire frames (Phoenix v2 array `[join_ref, ref, topic, event, payload]`)

| Event | Dir | Payload |
|---|---|---|
| `init` (full) | S→C | `{"screen","state":{ALL assigns},"layout_hash"?,"layout":{card…},"variables":[…],"dock"?:true|false}` |
| `init` (cache hit) | S→C | `{"screen","state":{ALL assigns},"layout_cached":true,"layout_hash","dock"?:true|false}` (**no** `layout`, **no** `variables`) |
| `patch` | S→C | `{"screen","state":{changed},"directives"?:[{"type","payload"}]}` |
| `layout_update` | S→C | `{"screen","layout","variables","layout_hash"?}` (no `state`) |
| `event` | C→S | `{"screen","type":"<flare_action>","payload":{…}}` |
| join errors | S→C | `authentication_required`, `unauthorized`(+detail), `mount_rejected`(+detail) |

- `layout_hash` appears **only** for `use_cache true` screens. `use_cache false` screens never send a hash and always send the full payload.
- With `optimize: true`, a *full* `init`/`layout_update` for a cached screen is a **binary gzip frame**; a cache-hit `init` is a tiny **text** frame (it has no layout to compress). Clients decode both automatically. Never hand-write frames.
- `init.state` contains **every** assign after `mount/2`, unfiltered, and is **never cached** by clients. This is why you never assign `local_*` on the server.

### 1.1 Layout hash cache

- On every layout load into RAM (boot, `Flare.update_layout/2`, ETS-miss recovery) the server computes one SHA-256 over the **raw file bytes**: `sha256("v1:" <> screen <> 0 <> layout_bytes <> 0 <> state_bytes)` (state bytes `""` if no state file). Hex lowercase. Opaque to clients.
- Clients send the hash they hold as join param `_layout_hash`. Auth, `authorize/2`, `mount/2` **always run first**. Then:
  - hash equals server hash **and** screen is `use_cache true` → **HIT**: server omits `layout`/`variables`; client renders its cached copy + fresh `state`.
  - otherwise → **MISS**: full payload + `layout_hash`; client stores `{hash, layout, variables}` by screen name.
  - `use_cache false` → no hash sent, client invalidates that screen's entry on every init.
- Client self-heal: if told `layout_cached` but its local copy is missing/mismatched, it drops the entry and **rejoins once without the hash**.
- Client cache = RAM + disk (Web `localStorage`, Android `cacheDir/flare_screen_cache`, iOS `Caches/flare_screen_cache`). It stores **only layout + variables skeleton**, never state. Any storage failure = plain miss.
- **What this means for you when generating code:**
  - No code change is needed for the cache. Do not add hash logic to screens.
  - Editing `layout/*.json` or `state/*.json` automatically changes the hash (any byte change) → clients refetch. After editing a cached screen's JSON you still need a server restart (or `Flare.update_layout/2` / `Flare.Layout.invalidate/1`) for the **server** to see the new file.
  - Changing only Elixir code never changes the hash (correct: logic isn't cached).
  - While iterating on a screen's JSON set `use_cache false` (no ETS, no client cache). Set `true` for production.
  - Persistent dock regions are cached the same way.
  - Cache entries survive logout (layout is not user-specific and a hit never bypasses authorization), so no cleanup is needed.

---

## 2. Project layout and workflow

```
<root>/
  flare/                    framework (don't put app code here)
  flare-android-client/     :app, :flareclient, :flareclient-extensions-builtin, :flareclient-extensions-community
  flare-ios-client/         FlareApp/ (host app), FlareClient/ (SDK), FlareClientExtensionsBuiltin/, Package.swift, project.yml (XcodeGen)
  flare-web-client/         src/, dist/ (built output served by Phoenix)
  create_flare_project.py   generator
  <app_name>/
    config/config.exs
    lib/<app_name>/
      application.ex  repo.ex
      core/                 Ecto domain (no Flare imports)
      http/                 endpoint.ex http_router.ex user_socket.ex controllers/
      flare_app/
        flare_router.ex
        dock/{dock.ex, layout/dock.json, state/dock.json}
        screens/<screen>/{<screen>.ex, layout/<screen>.json, state/<screen>.json}
```

The sibling layout is load-bearing: `mix.exs` has `{:flare, path: "../flare"}`; `endpoint.ex`/`page_controller.ex` use `Path.expand("../../../../flare-web-client/dist", __DIR__)`.

**Generator gap:** `create_flare_project.py` `STATIC_COPY_ITEMS` does **not** include `flare-ios-client`. Add `"flare-ios-client"` (and optionally `"Flare_Client_Local_Engine_Protocol.md"`, `"FLARE_LLM_GUIDE.md"`, `"FLARE_PROTOCOL_GUIDE.md"`) to that list if you want generated projects to contain them. (The `flare` CLI `flare add ios` does not have this gap.)

**Naming invariants**
- Router name `"x"` ⇄ `layout/x.json` ⇄ `state/x.json` (identical strings).
- Module: `<AppPascal>.FlareApp.Screens.<Name>` (screens), `<AppPascal>.FlareApp.Dock` (dock).

**Run**
```
cd flare-web-client && npm install && npm run build     # rebuild after ANY src/ change
cd <app_name> && mix deps.get && mix ecto.create && mix ecto.migrate && mix phx.server
```
- Template sets `code_reloader: false` in dev → **restart the server after editing `.ex` files**.
- JSON changes: per `use_cache` (§3.1).
- iOS: SwiftPM + XcodeGen (`xcodegen generate`), built in CI by `.github/workflows/build-ios.yml` (macOS runner, simulator build, artifact `FlareApp.zip`). Local builds need a Mac.

---

## 3. Server API (exhaustive)

### 3.1 `use Flare.Screen`

Auto-imports `Flare.Socket.assign/2,3`, all of `Flare.Directives`, `screen_dir/1`, `use_cache/1`, and the user-state API from `Flare.UserStateStore`: `put_user_state/2,3`, `get_user_state/2,3`, `delete_user_state/2`, `clear_user_state/1`, `user_state_keys/1` (§4.6).

```elixir
defmodule MyApp.FlareApp.Screens.Example do
  use Flare.Screen
  screen_dir __DIR__          # REQUIRED, directly under `use`
  use_cache false             # optional; default true

  @impl true
  def mount(params, socket), do: {:ok, assign(socket, flare_title: "Hi")}   # REQUIRED

  @impl true
  def handle_event("do_it", payload, socket), do: {:noreply, socket}

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  @impl true
  def authorize(_user_id, _params), do: :ok

  @impl true
  def topic(_user_id, _params), do: :default
end
```

| Callback | Returns | Default |
|---|---|---|
| `mount/2` | `{:ok, socket}` \| `{:error, term}` | **none, must define** |
| `handle_event/3` | `{:noreply, socket}` \| `{:error, reason}` | `{:noreply, socket}` |
| `handle_info/2` | **must** be `{:noreply, socket}` | `{:noreply, socket}` |
| `authorize/2` | `:ok` \| `{:error, reason}` | `:ok` |
| `topic/2` | `String.t()` \| `:default` | `:default` |

**Semantics**
- `params`/`payload` are **string-keyed** maps. Every URL query value is a **string**. Trim and parse in Elixir.
- `socket.user_id` is always non-nil.
- `socket.assigns` at the start of `mount/2` is **clean**: it contains only `global_keys` values (if any were stored).
- `handle_event` payload **includes** `"flare_action" => "<name>"` plus all query params.
- A raising callback crashes the channel (client rejoins). Add catch-all clauses.
- A `handle_event` return other than `{:noreply,_}`/`{:error,_}` crashes the channel. `handle_info` must return exactly `{:noreply, socket}`.
- **Directives added in `mount/2` are NOT sent** (`init` doesn't serialize them). Use `handle_event`, `handle_info`, or `Flare.push_directive_to_client/4`.
- `mount` runs inside the channel process: `Process.send_after(self(), :tick, 5000)` works (use delay > 0).
- A malformed `event` payload (missing screen/type/payload) is logged and gets **no reply** → client lock releases only after the push timeout (10 s).

**`use_cache`**
- `true` (default): JSON read once at boot into ETS (pre-gzipped when `optimize: true`), hash computed. Edits need restart / `Flare.update_layout/2` / `Flare.Layout.invalidate/1`.
- `false`: read from disk each join, no ETS, no compression, no hash.
- Missing `layout/<name>.json` raises at boot (cached) or first join (uncached). `state/<name>.json` optional.
- All cached screens incl. persistent dock load at boot.

### 3.2 `Flare.Socket`

```elixir
%Flare.Socket{user_id, screen_module, screen_name, assigns: %{}, directives: []}
```
- `assign(socket, :flare_x, v)`: key **must be an atom**.
- `assign(socket, flare_x: 1, flare_y: "a")`: **keyword list only**; a map raises `FunctionClauseError` (use `Map.to_list/1`).
- Both return a new socket.

### 3.3 `Flare.Directives` (server→client, chainable)

| Function | Client effect |
|---|---|
| `navigate(socket, screen, params \\ %{})` | Content mount leaves its channel, joins `flare:<screen>` with `params`. Always targets **content**, even from `dock`. |
| `show_alert(socket, title, message, button \\ "OK")` | Native dialog. Web `alert()` ignores `button`. |
| `store_login_token(socket, token)` | Persists token. Android/iOS rebuild the socket only if no token was stored before. |
| `clear_login_token(socket)` | Clears token, returns to login (Web reload `/`, Android `finish()`, iOS dismiss). Logout. |
| `haptic(socket, style \\ :success)` | `:success :warning :error :light :medium :heavy`. Web directive vibrates 50 ms regardless of style. |
| `hide_dock(socket)` / `show_dock(socket)` | Runtime override of dock visibility (does not change the router default). |

Directives run **after** state is applied, in order, inside `patch`.

### 3.4 `Flare.Router`

```elixir
defmodule MyApp.FlareApp.FlareRouter do
  use Flare.Router

  screen "home",       MyApp.FlareApp.Screens.Home,       dock: true
  screen "onboarding", MyApp.FlareApp.Screens.Onboarding, dock: false
  screen "modalish",   MyApp.FlareApp.Screens.Modalish                      # nil → untouched
  screen "admin",      MyApp.FlareApp.Screens.Admin,      roles: ["admin"]

  screen "dock", MyApp.FlareApp.Dock
end
```
`config :flare, router: MyApp.FlareApp.FlareRouter`.

- `dock:` visibility resolution (`Flare.Channel`): `dock: true` sends `"dock": true` in `init` (show dock). `dock: false` sends `"dock": false` (hide dock, content uses full screen). Omitted sends nothing (client leaves dock visibility untouched).
- `roles:` needs `config :flare, role_resolver: {Mod, :fun, 1}`; check is `resolved_role in roles` → match types exactly (template `User.get_role/1` returns **strings**). Missing resolver → denied (fail-closed).
- Joining an unregistered screen crashes the join. Register every screen.

### 3.5 `Flare` public API

| Function | Behavior |
|---|---|
| `cross_device_update(socket, changes_map, target \\ :same_screen)` → **socket** | Assigns on `socket` and pushes to this user's *other* channels (excludes `self()`). `target`: `:same_screen`; `"screen"`; `["a","b"]`; `:auto` = every screen of this user that **declares the key in its own `state/<screen>.json`** (global_keys alone don't count). Call before `{:noreply, socket}`. Does **not** store anything. |
| `sync_user_state(user_id, map)` → diff | Updates the user store, broadcasts to all of that user's open channels (incl. caller's). |
| `sync_user_state(user_id, fun/1)` → diff | `fun.(current_data) -> changes_map`, atomic inside the user's store process. Pure, fast, no DB. |
| `push_to_user(user_id, screen, changes_map)` | `patch` to that user's open `screen` (no-op if closed). |
| `push_directive_to_client(user_id, screen, type_str, payload \\ %{})` | One directive to that screen. |
| `update_layout(user_id, screen)` | Re-reads JSON from disk, refreshes ETS (+new hash) if cached, pushes `layout_update`. |
| `broadcast_to_screen(screen, changes_map)` | All users on default topic `broadcast:<screen>`. |
| `broadcast_to_topic(topic, changes_map)` | All users whose `topic/2` returned `topic`. |

Return types: `cross_device_update` returns a socket; the rest don't.

### 3.6 Other modules
- `Flare.UserStateStore` raw API (take a `user_id`): `update/2`, `update_with/2`, `save/2` (keeps only `flare_*`, nil removes, empty map is a no-op), `get_all/1` (never starts a process), `invalidate/2`, `stop/1`, `owner_node/1`. The per-user process is created **lazily on the first write** and stops after `user_state_timeout` (default 300 000 ms) of inactivity. Screen-facing API: §4.6.
- `Flare.Layout`: `init_cache/0`, `warm_cache/1`, `invalidate/1`, `declared_variable_names/2`.
- `Flare.Diff`: `compute/2`, `empty?/1`, `split/2`.
- `Flare.Presence`: standard `Phoenix.Presence`.

### 3.7 Config

```elixir
config :flare,
  router: MyApp.FlareApp.FlareRouter,                       # required
  global_keys: [:flare_active_tab],                         # atoms
  role_resolver: {MyApp.Core.Accounts.User, :get_role, 1},
  enable_logging: true,
  user_state_timeout: 600_000,
  optimize: true,
  distributed: false     # true = one owner node per user store (set via FLARE_DISTRIBUTED in runtime.exs)
```
There is no `auto_persist` option anymore; it was removed. Remove it from any config.

Endpoint:
```elixir
socket "/socket", MyApp.Http.UserSocket,
  websocket: [compress: true, serializer: [{Flare.Serializer, "~> 2.0.0"}]],
  longpoll: false
```
`flare/mix.exs` needs `extra_applications: [:logger, :crypto]` (hash uses `:crypto`) — already set.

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
| `flare_x` | Server | `assign` it. Diffed after every `handle_event`/`handle_info` and patched to the client. **Screen-local: dies when the screen closes.** To remember it across navigation use `put_user_state(socket, :flare_x, v)` and read it back in `mount/2` with `get_user_state(socket, :flare_x, default)`. Keys listed in `global_keys` are the exception: auto-saved, auto-restored, broadcast to all of the user's open screens. |
| `local_x` | Client | Declared in `state/*.json`. Never diffed/persisted. **Never `assign` on the server** (`Diff` strips it from patches, but `init.state` is unfiltered and would overwrite the client value). |
| `local_flare_pending_<action>` | SDK | `true` from tap until ACK/patch, then `false`. Use for loading UI. |

**`local_*` persistence:** first declaration wins for the whole client session; later screens' defaults for the same name are skipped (incl. typed input text). Use unique names per screen when you want a fresh default.

**Pre-registered by clients:** `local_dark_mode` (persisted), `local_wide_screen` (responsive breakpoint: `true` at Web `min-width: 768px`, Android `R.bool.flare_wide_dock` / `sw600dp`, iOS `traitCollection.horizontalSizeClass == .regular`), `local_connection_lost_icon/title/message`, `local_screen_error_message`. Using `local_dark_mode` or `local_wide_screen` without declaring is fine.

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
Types: `string | integer | number | boolean | array | dict`.

**Mandatory declarations**
1. Every `flare_*` the screen uses (client type registration; also required for `Flare.cross_device_update(..., :auto)` to reach the screen). **Arrays/dicts are mandatory** (Web silently skips undeclared arrays/objects). Declaration no longer causes any automatic restore on join.
2. Every `local_*` bound by the layout (input `text_variable`, toggles, plugin `result_var`).
3. Every `local_flare_pending_<action>` the layout *reads*, when actions use the URL form. Android auto-registers pending vars only by scanning for a JSON key named `"flare_action"`, not inside URL strings. Web and iOS scan both. Declaring is always safe.

This file is part of the layout hash: changing it refreshes client caches (§1.1).

### 4.3 Serialization rules for assigned values
- Jason-encodable only: strings, numbers, booleans, lists, maps, atoms. **No Ecto structs, no tuples.** Format dates to strings yourself.
- List items: **string-keyed maps with non-nil primitives** (`nil → ""`/`0`/`false`).
- **Never assign `nil`**, and never "clear" by deleting a key. `null` patches are ignored by all clients. Assign `""`, `0`, `false`, `[]`, `%{}`.
- `number` variables: send floats (`5.0`) (Android infers type from JSON number).
- Flat-key diffing only: changing one list element resends the whole list. Paginate big lists server-side.
- Global-key changes reach the originating screen via a second `patch` (the `{:state_update}` broadcast).

### 4.4 `global_keys`
A key listed there is saved via `UserStateStore.update` and broadcast to **all** open channels of that user. It is also the **only** kind of value restored automatically into `socket.assigns` on join. Template: `:flare_active_tab`. Everything else is screen-local (patched only to its own channel, not stored).

**Use it sparingly.** Tiny values that must stay identical everywhere only (active tab, theme, unread badge count). Never lists, large maps, or real DB data. Reasons: it is automatic and implicit (an `assign` anywhere silently stores and broadcasts), it is the only thing restored on join without the developer asking, and every change fans out to all of the user's open channels. Prefer `put_user_state`/`get_user_state` (§4.6) for everything else, and keep the `global_keys` list short. When generating code, do **not** add keys to `global_keys` unless the user asks for live cross-screen sync.

Caveat: if a screen's `mount/2` assigns a global key unconditionally (template `Dock` assigns `flare_active_tab: "home"`), it overrides the restored value. To keep the restored value use `Map.get(socket.assigns, :flare_active_tab, "home")`.

### 4.5 `"exported": true`
One-way, read-only mirror to `FlareExportedVariables` (Web `window.FlareExportedVariables`; Android `dev.flareframework.client.flare.export.FlareExportedVariables`; iOS `FlareExportedVariables`) for native code outside DivKit. Updates on variable updates, not necessarily at first registration.

### 4.6 Explicit user state (navigation memory)

The user store is a **cache**, never the source of truth. Anything that must survive restarts or be shared across devices lives in the DB and is re-read in `mount/2`.

```elixir
def mount(_params, socket) do
  user = Accounts.get_user!(socket.user_id)                  # DB = fresh truth
  tab  = get_user_state(socket, :flare_tab, "overview")      # cache = navigation memory
  {:ok, assign(socket, flare_username: user.name, flare_tab: tab)}
end

def handle_event("pick_tab", %{"tab" => tab}, socket) do
  {:noreply, put_user_state(socket, :flare_tab, tab)}        # assigns AND stores
end
```

| Function | Behavior |
|---|---|
| `put_user_state(socket, key, value)` / `put_user_state(socket, map)` | Validates, stores, **and assigns** on the socket. Returns the socket. |
| `get_user_state(socket_or_id, key, default \\ nil)` | Reads one stored value. Never starts a process. |
| `delete_user_state(socket_or_id, key_or_keys)` | Removes keys. Returns what you passed in. |
| `clear_user_state(socket_or_id)` | Wipes the user's whole store (use on logout). Returns what you passed in. |
| `user_state_keys(socket_or_id)` | Lists stored keys. |

Argument rule: `put_user_state` requires the **socket** (it also assigns; passing a user_id raises a clear error, outside a screen use `Flare.sync_user_state/2`). The other four accept the socket **or** `socket.user_id`. Your own `core/` DB functions always take a plain `user_id`, never the socket.

Rules (violations raise `ArgumentError`):
- keys are atoms starting with `flare_`
- values are JSON-encodable and **never `nil`** (use `delete_user_state/2` to remove)
- after `put_user_state`, a plain `assign` of the same key does **not** update the stored copy; call `put_user_state` again.

The store only serves **one user** (their own screens and devices). It never shares values between different users; use `topic/2` + `broadcast_to_topic` (§8) for that.

### 4.7 DB-only mode (the store is optional)

The store can be avoided entirely with **zero framework edits**:

- Don't call `put_user_state`, `sync_user_state` or `get_user_state`.
- Leave `global_keys` as `[]` (or remove it).

Then `do_mount` skips the store lookup, `terminate` saves an empty map (a no-op), and no per-user process is ever created. Each screen reads the DB in `mount/2` and writes the DB in `handle_event/3`.

Trade-off: values like "active tab" must either go to the DB (a write per tap) or be dropped. The template dock uses `flare_active_tab` as a global key, so for DB-only: remove it from `config :flare, global_keys` in `config.exs` and from the dock, and derive the active tab from something else (a DB value or the join params).

What touches the store: `put_user_state`, `sync_user_state`, `global_keys`. What is pure PubSub and does **not** touch it: `cross_device_update`, `push_to_user`, `broadcast_to_screen`, `broadcast_to_topic`.

### 4.8 Back button and where `mount/2` gets its values

Back leaves the content channel and rejoins the previous screen with its saved join params; `mount/2` runs again. Flare restores nothing on its own except `global_keys`. The developer chooses the source in `mount/2`:

```elixir
def mount(_params, socket) do
  # Option A: DB only (store never touched)
  tab = Settings.get_tab(socket.user_id)

  # Option B: store first, DB as fallback
  tab = get_user_state(socket, :flare_tab) || Settings.get_tab(socket.user_id) || "overview"

  # Option C: store with a plain default
  # tab = get_user_state(socket, :flare_tab, "overview")

  {:ok, assign(socket, flare_tab: tab)}
end
```

`get_user_state` returns `nil` (or the default) when nothing is stored or the idle timeout cleared the store, so falling back to the DB with `||` is the safe pattern. Default to Option A for real data and Option B/C only for ephemeral UI memory.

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
- **Strict parsing on Android** (`ParsingErrorLogger.ASSERT`): invalid property/enum throws → screen-error fallback.
- **Do not use DivKit `templates`** (Android factory ignores them). Keep `"templates": {}` and inline everything.

### 5.2 Conventions
- Expressions `@{…}` use **single quotes** inside.
- `visibility`: `'visible' | 'invisible' | 'gone'`.
- Sizes: `{"type":"match_parent"}`, `{"type":"wrap_content"}`, `{"type":"fixed","value":N}`. Explicit sizes recommended for `gallery`, `input`, weighted children.
- `weight: 1` needs the child `match_parent` along the parent's axis.
- Colors `#RRGGBB`/`#AARRGGBB`. `font_weight`: `regular|medium|bold`. `border`: `{"corner_radius":N,"stroke":{"color","width"}}`.
- Every `action` needs a static `log_id`.
- Top padding ~56 for content under the status bar / island. Template dock is 64 high at the bottom when `!local_wide_screen`, and a 96-wide left sidebar when `local_wide_screen`.
- Template-proven [T]: `container`, `text`, tap `action`, `visibility`/`text_color`/`background`/`alpha` expressions, nested ternaries. Standard DivKit [D]: `input`, `gallery`, `image`, `item_builder`, `pager`, `tabs`, `state`, `custom`, `slider`, `switch`.
- `"Clicked @{flare_clicks} times"` interpolation works [T].
- Empty states: server sends a count/boolean (`flare_has_items`), bind `visibility` to it.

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
`local_title` must be declared. Flare can't reset a `local_` value from the server.

### 5.4 Actions: three families (routed by URL **host**)

| URL | What | Server? | Result |
|---|---|---|---|
| `flare://action?flare_action=NAME&k=v` | Server event | yes | next `patch` |
| `flare://clienttask?task=ID&k=v` | Sync on-device task | no | none |
| `flare://clientplugin?plugin=ID&result_var=VAR&…` | Async native capability | no (opt-in) | dict in `VAR` |

Unknown `flare://` hosts ignored.

**A. `flare://action`**
```json
"action": { "log_id": "btn_save",
  "url": "flare://action?flare_action=save_profile&name=@{encodeUri(local_name)}&id=@{encodeUri(getStringFromDict(item,'id'))}" }
```
- DivKit resolves `@{…}` in `url` (incl. functions and `item_builder` scope) before the SDK parses it; query values are percent-decoded. Always `encodeUri` free text.
- `handle_event("save_profile", %{"name" => name, "id" => id}, socket)`.
- Payload form is legacy (not supported at all on iOS). Don't generate it.
- **Local-only intercepts** (no server, no pending lock): `toggle_dark_mode`.
- A tap whose action is in flight is ignored (double-tap guard).
- Use action names unique across regions (Web guard is global per action name).
- Missing `flare_action` → tap ignored.

**B. `flare://clienttask`** built-ins (all three platforms):

| `task` | params |
|---|---|
| `open_browser` | `url` (http/https only) |
| `force_logout` | – |
| `haptic` | `style` |
| `show_alert` | `title`, `message`, `button` (Android/iOS) |
| `show_dock` / `hide_dock` | – |
| `retry_connection` | – |

```json
"action": {"log_id":"b","url":"flare://clienttask?task=open_browser&url=@{encodeUri('https://example.com')}"}
```
Unknown task → "Action unavailable" toast/alert.

**C. `flare://clientplugin`**
```json
"action": {
  "log_id": "btn_pick",
  "url": "flare://clientplugin?plugin=file_pick&result_var=local_pick&on_success=picked&on_error=pick_failed&on_cancel=pick_cancelled&timeout_ms=30000&folder=@{encodeUri(local_folder)}&expect_fields=file_url,name",
  "payload": { "params": {}, "expect_fields": ["file_url","name"] }
}
```
- `plugin`, `result_var` required. `on_*`, `timeout_ms` (default 30000) optional.
- **Cross-platform input rule (derived from the three action handlers):**
  - **Plugin params: put every param in URL query params.** Android/Web merge `payload.params` too, but **iOS ignores `payload` entirely**. `payload.params` is static-only anyway.
  - **`expect_fields`:** Android and Web read it **only from `payload.expect_fields` (array)**; iOS reads it **only from the URL `expect_fields=a,b` (comma list)**. To work everywhere, supply **both** (as above). On Android/Web the URL copy is harmlessly passed to the plugin as an ordinary param.
- Reserved URL keys (not passed to the plugin as params): `plugin, result_var, on_success, on_error, on_cancel, timeout_ms` (iOS additionally reserves `expect_fields`).
- **Output:** dict written to `result_var`: `{"status":"ok|error|cancelled|unavailable","data":{…}|null,"error":{"code","message"}|null}`. `expect_fields` = shallow key allowlist on `data` for `ok`.
- Error codes (frozen): `PERMISSION_DENIED, USER_CANCELLED, UNAVAILABLE, TIMEOUT, INVALID_INPUT, SESSION_EXPIRED, UNKNOWN`.
- `on_success` etc. fire an ordinary `flare://action` carrying **only** `flare_action`. **Plugin data is not sent to the server.** To send it, bind it into a separate tap URL.
- Declare `result_var` as `dict` with a full-shape default:
  `{"name":"local_pick","type":"dict","value":{"status":"idle","data":{"name":""},"error":{"code":"","message":""}}}`
  Read with `getStringFromDict(local_pick,'status')`, `getStringFromDict(getDictFromDict(local_pick,'data'),'name')`.
- Result dropped silently if the originating mount is gone.

### 5.5 Dynamic lists: `item_builder`

`item_builder` renders one UI element per entry of an array variable. It is the only way
to build server-driven lists. Never generate N copies of a div by hand, and never build
list layout JSON per user (layouts are static, §0 #8).

**Always paginate (§0 #11).** Flat-key diffing resends the **whole** array whenever any
row changes, and `init.state` carries the whole array on every join. Assign only the
current page from the DB (about 20 rows) plus `flare_page` and `flare_has_more`, and give
the user Previous / Next (or Load more) actions. Send everything only if the table is known
to stay small (a few dozen rows). When in doubt, paginate.

**Where it can be used [D]:** `container`, `gallery`, `pager`. Inside any of these use
**either** `items` **or** `item_builder`, never both. Prefer `gallery` for long lists
(rows are recycled); `container` renders every row.

**Fields**

| Field | Required | Meaning |
|---|---|---|
| `data` | yes | Expression returning the array, e.g. `"@{flare_tasks}"` |
| `data_element_name` | yes (always set it) | Name of the loop variable inside prototypes (`task`, `item`, …). Must differ between nested loops. |
| `prototypes` | yes | List of `{ "div": {...}, "selector"?: "<bool expr>", "id"?: "<string>" }` |

**Prototype selection:** prototypes are tried in order; the first whose `selector` is true
is used. Omit `selector` on the last one so it acts as the default. Use this for row
variants (done/not done, header/row/footer, different `type` per item).

**Reading the loop variable:** no dot syntax. Use
`getStringFromDict(task,'title')`, `getIntegerFromDict`, `getNumberFromDict`,
`getBooleanFromDict`, `getDictFromDict`, `getArrayFromDict`.

**Rules**
1. Declare the array in `state/<screen>.json` (`"type":"array"`). Mandatory (§4.2).
2. Assign a list of string-keyed maps with non-nil primitive values (§4.3). Every row of
   the same variant should have the same keys. Send `nil` as `""`/`0`/`false`.
3. Include in each item everything the row needs, including its `id` and any display
   index (`"n" => i + 1`). Do not rely on a built-in loop index.
4. Actions inside rows carry row data in **`action.url`** with `encodeUri(...)`, never in
   `payload`: `flare://action?flare_action=toggle_task&id=@{encodeUri(getStringFromDict(task,'id'))}`.
5. Pending variables are per action name, not per row. Tapping one row dims every row that
   binds the same `local_flare_pending_<action>`.
6. Empty list: nothing renders. Assign a boolean `flare_has_items` and bind an
   "empty state" element's `visibility` to it.
7. Paginate on the server (see the pattern below). Fetch `page_size + 1` rows to compute
   `flare_has_more` without a count query.
8. Give vertical `gallery` an explicit size (`match_parent` + `weight: 1` inside a column).
9. Android parses strictly: unknown properties/enums inside prototypes fail the whole screen.
10. Declare `flare_page` (integer), `flare_has_more` (boolean) and `flare_has_items` (boolean) in `state/*.json` too.

**Pagination pattern (server)**

```elixir
@page_size 20

@impl true
def mount(_params, socket), do: {:ok, load_page(socket, 1)}

@impl true
def handle_event("next_page", _p, socket),
  do: {:noreply, load_page(socket, socket.assigns.flare_page + 1)}

def handle_event("prev_page", _p, socket),
  do: {:noreply, load_page(socket, max(socket.assigns.flare_page - 1, 1))}

def handle_event(_e, _p, socket), do: {:noreply, socket}

defp load_page(socket, page) do
  rows = Tasks.list_for_user(socket.user_id, limit: @page_size + 1, offset: (page - 1) * @page_size)

  assign(socket,
    flare_page: page,
    flare_has_more: length(rows) > @page_size,
    flare_has_items: rows != [],
    flare_tasks: rows |> Enum.take(@page_size) |> Enum.map(&row/1)
  )
end

defp row(t), do: %{"id" => to_string(t.id), "title" => t.title || "", "done" => t.done == true}
```

If the same data is changed from another device, reload the **current page**, not the whole
table: `load_page(socket, socket.assigns.flare_page)`. Prefer the DB (offset/limit or
keyset) over keeping big lists in `put_user_state` or `global_keys`.

**Pagination controls (layout)**

```json
{ "type":"container", "orientation":"horizontal", "margins":{"top":8}, "items":[
  { "type":"text", "text":"← Prev", "width":{"type":"match_parent"}, "weight":1,
    "text_alignment_horizontal":"center",
    "alpha":"@{flare_page > 1 ? 1.0 : 0.3}",
    "action":{"log_id":"btn_prev","url":"flare://action?flare_action=prev_page"} },
  { "type":"text", "text":"Page @{flare_page}", "width":{"type":"match_parent"}, "weight":1,
    "text_alignment_horizontal":"center" },
  { "type":"text", "text":"Next →", "width":{"type":"match_parent"}, "weight":1,
    "text_alignment_horizontal":"center",
    "alpha":"@{flare_has_more ? 1.0 : 0.3}",
    "action":{"log_id":"btn_next","url":"flare://action?flare_action=next_page"} } ] }
```

(The server must ignore `prev_page` on page 1 and `next_page` when there is no next page;
`load_page` above already clamps the lower bound, and `Enum.take` plus `flare_has_more`
handle the upper one.)

**Example: two row variants (selector), vertical gallery**

```json
{ "type": "gallery", "orientation": "vertical",
  "width": {"type":"match_parent"}, "height": {"type":"match_parent"}, "weight": 1, "item_spacing": 8,
  "item_builder": {
    "data": "@{flare_tasks}",
    "data_element_name": "task",
    "prototypes": [
      { "selector": "@{getBooleanFromDict(task,'done')}",
        "div": { "type":"text", "text":"✅ @{getStringFromDict(task,'title')}",
                 "text_color":"#8A8A9E",
                 "action": { "log_id":"btn_untoggle",
                   "url":"flare://action?flare_action=toggle_task&id=@{encodeUri(getStringFromDict(task,'id'))}" } } },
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

**Example: horizontal card carousel**

```json
{ "type": "gallery", "orientation": "horizontal",
  "width": {"type":"match_parent"}, "height": {"type":"wrap_content"}, "item_spacing": 12,
  "paddings": {"left":20,"right":20},
  "item_builder": { "data":"@{flare_products}", "data_element_name":"p", "prototypes":[
    { "div": { "type":"container", "orientation":"vertical",
        "width":{"type":"fixed","value":160},
        "background":[{"type":"solid","color":"@{local_dark_mode ? '#1C1C2E' : '#FFFFFF'}"}],
        "border":{"corner_radius":14}, "paddings":{"top":12,"bottom":12,"left":12,"right":12},
        "items":[
          { "type":"text", "text":"@{getStringFromDict(p,'name')}", "font_weight":"bold" },
          { "type":"text", "text":"$@{getNumberFromDict(p,'price')}", "font_size":13 } ],
        "action":{"log_id":"btn_open_product",
          "url":"flare://action?flare_action=open_product&id=@{encodeUri(getStringFromDict(p,'id'))}"} } } ] } }
```

**Example: nested loops (different `data_element_name`)**

```json
"item_builder": { "data":"@{flare_sections}", "data_element_name":"sec", "prototypes":[
  { "div": { "type":"container", "orientation":"vertical", "items":[
      { "type":"text", "text":"@{getStringFromDict(sec,'title')}", "font_weight":"bold" } ],
    "item_builder": { "data":"@{getArrayFromDict(sec,'rows')}", "data_element_name":"row", "prototypes":[
      { "div": { "type":"text", "text":"@{getStringFromDict(row,'label')}" } } ] } } } ] }
```
(Nested `item_builder` and `getArrayFromDict` as a `data` source are standard DivKit **[D]**, not exercised in the template. Test on Android first (strict parsing). If it fails, flatten the data on the server into one list with a `kind` field and use `selector` to pick the prototype. Paginate the flattened list too.)

### 5.6 Pending-state UI
```json
"alpha": "@{local_flare_pending_save ? 0.5 : 1.0}",
"text":  "@{local_flare_pending_save ? 'Saving...' : 'Save'}"
```
(+ declare `local_flare_pending_save` boolean.)

### 5.7 Native panes: `custom`
```json
{ "type":"custom", "custom_type":"placeholder_pane", "id":"p1",
  "height":{"type":"fixed","value":160}, "custom_props":{"title":"Hello"} }
```
Built-in: `placeholder_pane` (`title`). Keep `custom_props` flat and primitive (Web: HTML attributes → strings). Nested `items` ignored on Android.

---

## 6. Authentication and authorization
- **Flare never issues tokens.** Template: `AuthController` + Joken HS256 JWT (`AuthToken`; claims `sub`, `exp` + Joken defaults). Login/register 86 400 s; guests `"guest_" <> 16 hex`, 2 592 000 s, **no** `users` row (but can own data keyed by string).
- `POST /auth/login {email,password}`; `/auth/register {email,password,first_name,last_name}`; `/auth/guest {}`. Errors `{"error": msg}`.
- Tokens are signed, not encrypted, not revocable.
- **Authorization priority** (before `mount`): 1) screen `authorize/2` (router `roles:` ignored) 2) router `roles:` via `role_resolver` 3) open to any authenticated user (guests included).
- Block guests: `def authorize("guest_" <> _, _), do: {:error, :guests_not_allowed}` + `def authorize(_, _), do: :ok`.

---

## 7. State flow patterns

**DB-backed event (template Counter)**
```elixir
def mount(_p, socket) do
  {:ok, c} = CounterRecord.get_or_create_for_owner(socket.user_id)
  {:ok, load_counter(socket, c)}
end

def handle_event("increment", _payload, socket) do
  {:ok, c} = CounterRecord.get_or_create_for_owner(socket.user_id)
  {:ok, u} = CounterRecord.increment(c)
  {:noreply, load_counter(socket, u, :auto)}
end

defp load_counter(socket, c) do
  socket |> assign(:flare_count, c.current_count)
         |> assign(:flare_last_updated, format_time(c.last_updated_at))
end
defp load_counter(socket, c, target),
  do: Flare.cross_device_update(socket, %{flare_count: c.current_count,
        flare_last_updated: format_time(c.last_updated_at)}, target)
```
Pattern: **mount reads DB, handle_event writes DB then assigns the result.** Ecto lives in `core/`. Nothing here touches the user store.

Remembering a UI value across navigation (not DB data): `put_user_state` in the handler, `get_user_state(socket, :flare_x, default)` in `mount/2` (§4.6).
Timers: `Process.send_after(self(), :refresh, 5_000)` + `handle_info` reschedule + catch-all.
Navigation: `{:noreply, navigate(socket, "other", %{"id" => id})}`.
Logout: `{:noreply, socket |> clear_user_state() |> clear_login_token()}`.

---

## 8. Shared multi-user screens
```elixir
def topic(_uid, %{"code" => c}), do: "room:#{String.upcase(c)}"
def topic(_uid, _p), do: :default
```
- Channel subscribes to `"broadcast:room:<CODE>"` and tracks Presence (post-authorization).
- `Flare.broadcast_to_topic("room:#{code}", %{flare_msg: m})`.
- Presence reaction:
```elixir
def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
  n = "broadcast:room:#{socket.assigns.flare_code}" |> Flare.Presence.list() |> map_size()
  {:noreply, assign(socket, :flare_online, n)}
end
def handle_info(_m, socket), do: {:noreply, socket}
```
- Presence topic always has the `"broadcast:"` prefix.
- Join params reach `topic/2`, `authorize/2`, `mount/2`. Web URL `/<screen>?code=ABC`; Android/iOS dev client: typed URL path = screen, query = params.

---

## 9. Dock and multi-mount
- Clients keep a **content mount** + the persistent **`dock` mount** (own channel, view, pending set each), sharing **one** DivKit variable store.
- Persistent regions are joined once at socket open (params `{}`) and never left. `navigate` only affects content.
- **Responsive `content` + `dock` layout (all three platforms):**
  - **Web (`index.html` + `flare-client.js`):** `#flare-root` + `#flare-dock` inside `#flare-app`; `dockScreen: "dock"`. At `@media (min-width: 768px)`, `#flare-app` switches from `column` to `row` and `#flare-dock` becomes a `96px`-wide, `100%`-tall left sidebar (`order: 0`). `window.matchMedia("(min-width: 768px)")` drives `local_wide_screen`.
  - **Android (`FlareClientActivity.java` + `activity_flare_client.xml`):** `dockMount = new Mount("dock", flDock)`. `wideDock` reads `R.bool.flare_wide_dock` (`layout/activity_flare_client.xml` for bottom dock; `layout-sw600dp/` + `values-sw600dp/` for 96dp left sidebar) and sets `local_wide_screen`. System-bar insets adapt automatically (phone: `flDock` owns bottom inset; tablet: `flContent` owns bottom inset, `flDock` owns left/top/bottom).
  - **iOS (`FlareClientViewController.swift`):** `flContent` + `flDock` in `mainStack`, `dockMount`. `isWideScreen` (`traitCollection.horizontalSizeClass == .regular`) toggles `updateResponsiveDockLayout()` between bottom dock (`height >= 64`, `.defaultHigh`) and left sidebar (`width == 96`, `.defaultHigh`), updates `local_wide_screen` on `traitCollectionDidChange`, and hides `bottomSafeAreaFill` when wide or hidden.
- All three clients paint the dock container background (`#ffffff` light / `#1c1c2e` dark, synced both at startup and on `toggle_dark_mode`) so the sidebar fills full height even though `dock.json` root uses `wrap_content` height.
- The framework has exactly two mounts, content and dock; there is no region abstraction.
- **Ambient Island & Transition Overlay (built into all three clients):**
  - All three clients draw a small neon spinner "island" on a full-screen, non-interactive layer (Web: `<canvas id="flare-ambient-island">`, Android: `AmbientIslandView`, iOS: `AmbientIslandView`). Idle: hidden. Loading: it slides out flush from the **top-right** screen edge (just below the status bar) and spins. Boot: it starts as a **centered pill**; when the first content screen is ready (`flyToTop()`) it moves to the right edge, up to the top, and tucks away.
  - API: Android/iOS `setupInitialHeroState()`, `flyToTop()`, `setLoading(boolean)`; Web `AmbientIsland.setupInitialHeroState()`, `.flyToTop()`, `.setLoading(bool)`. While the boot pill is still centered, `setLoading()` is only remembered (applied after the fly-away), so any code path that shows an error screen during boot must call `flyToTop()` first. The clients already do this (Web's `TransitionOverlay.showError()` included).
  - `TransitionOverlay` tracks `errorVisible` on all three clients so the dock (restoring the screen's own `dock:` value, not blindly showing it) is only restored on hide if an error or connection-lost state actually hid it.
- **Template dock:**
```elixir
defmodule MyApp.FlareApp.Dock do
  use Flare.Screen
  screen_dir __DIR__
  use_cache true

  @impl true
  def mount(_p, socket),
    do: {:ok, assign(socket, flare_dock_visible: true, flare_active_tab: "home")}

  @impl true
  def handle_event("tab_tap", %{"tab" => tab}, socket) do
    socket |> assign(:flare_active_tab, tab) |> navigate(tab) |> then(&{:noreply, &1})
  end
end
```
Layout (`dock/layout/dock.json`): root vertical container (`height: wrap_content`, `visibility: @{flare_dock_visible ? 'visible' : 'gone'}`) switches between a 64-high horizontal bar (`!local_wide_screen`) and a vertical sidebar (`local_wide_screen`) with weighted/stacked tab items (`"action":{"log_id":"btn_tab_home","url":"flare://action?flare_action=tab_tap&tab=home"}`); label color `@{flare_active_tab == 'home' ? '#8e44ad' : (local_dark_mode ? '#9090a8' : '#888888')}`.
A screen reached by other means should `assign(:flare_active_tab, "<tab>")` itself (key is global). Note the `mount` above overrides a restored `flare_active_tab` with `"home"` (§4.4 caveat).

---

## 10. Writing client extensions

**Rule:** never in core (`:flareclient` / `src/flareclient/` / `FlareClient/`). Put in builtin/community modules or the app, registered explicitly at startup. Later registration overrides earlier with the same id (warning logged). Order: builtin → community → app.

### Android (Java) — register in `app/.../dev/flareframework/app/FlareExtensions.java`
```java
public class CopyTextTask implements FlareClientTask {
  public static final String ID = "copy_text";
  @Override public String id() { return ID; }
  @Override public void execute(Activity host, JSONObject params) {
    ClipboardManager cm = (ClipboardManager) host.getSystemService(Context.CLIPBOARD_SERVICE);
    cm.setPrimaryClip(ClipData.newPlainText("flare", params.optString("text", "")));
  }
}
// registerCommunityTasks(): new CopyTextTask().register();

public class DeviceInfoPlugin implements FlareClientPlugin {
  @Override public String id() { return "device_info"; }
  @Override public void launch(Activity host, JSONObject params,
                               FlareClientPluginContext ctx, FlareClientPluginCallback cb) {
    try { JSONObject d = new JSONObject(); d.put("model", android.os.Build.MODEL);
          cb.onResult(FlareClientPluginResult.ok(d)); }
    catch (Exception e) { cb.onResult(FlareClientPluginResult.error("UNKNOWN", String.valueOf(e.getMessage()))); }
  }
}
// registerCommunityPlugins(): new DeviceInfoPlugin().register();
```
- Results: `ok(JSONObject)`, `error(code,msg)`, `cancelled()`, `unavailable(id)`, `timeout()`, `unknown(Throwable)`. Callback **exactly once** on every path.
- Context (read live, never cache): `getAuthToken()`, `getBaseHttpUrl()`, `getScreenName()`, `notifyAuthFailure()`.
- Permissions: `FlarePluginPermissions.request((AppCompatActivity) host, new String[]{…}, (allGranted, perMap) -> …)`; other result UI via `host.getActivityResultRegistry().register(UUID-key, contract, cb)`. Never `registerForActivityResult` inside `launch`.
- Panes: `FlareNativePaneProvider` (`id`, `createView(Context, JSONObject, ctx)`, `bindView`, `release`) + `.register()`. Exceptions in panes are caught.
- Community package: `dev.flareframework.extensions.community.<…>` (dumped community dir path omits `dev/`; fix when adding code).

### iOS (Swift) — register in `FlareApp/FlareExtensions.swift` (add calls inside `registerAll()`)
```swift
import UIKit
import FlareClient

public final class CopyTextTask: FlareClientTask {
    public var id: String { "copy_text" }
    public init() {}
    public func execute(host: UIViewController?, params: [String: Any]) {
        UIPasteboard.general.string = params["text"] as? String ?? ""
    }
}

public final class DeviceInfoPlugin: FlareClientPlugin {
    public var id: String { "device_info" }
    public init() {}
    public func launch(host: UIViewController, params: [String: Any],
                       context: FlareClientPluginContext, callback: FlareClientPluginCallback) {
        callback.onResult(.ok(["model": UIDevice.current.model]))
    }
}
// in registerAll(): CopyTextTask().register(); DeviceInfoPlugin().register()
```
- Results: `.ok(_)`, `.error(code:message:)`, `.cancelled()`, `.unavailable(_)`, `.timeout()`, `.unknown(_)`. Callback exactly once.
- Permissions: `FlarePluginPermissions.request(.camera|.photoLibrary|.location|.microphone) { granted in … }` (usage strings already in `Info.plist`).
- Panes: `FlareNativePaneProvider` (`id`, `createView(initialProps:paneContext:)`, `bindView(_:props:paneContext:)`, `releaseView(_:)`) + `.register()`.
- iOS `FlareExtensions` currently registers tasks + panes only; add a plugin registration line yourself.

### Web (JS) — register in `src/app/flareclient-extensions.js`, then `npm run build`
```js
registerClientTask({ id: "copy_text", execute(params) { navigator.clipboard?.writeText(params.text || ""); } });
registerClientPlugin({ id: "device_info", launch(params, context, callback) {
  callback(ClientPluginResult.ok({ ua: navigator.userAgent })); } });
registerNativePane({ id: "my_pane", watchedVariables: ["flare_title"],
  createView(container, props, paneContext) { container.textContent = props.title || ""; return container; },
  bindView(view, props, paneContext) {}, release(view) {} });
```
- Imports: `../flareclient/task/flare-client-task-registry.js`, `../flareclient/nativepane/flare-native-pane-registry.js`, `../flareclient/plugin/flare-client-plugin-registry.js`, result helpers `../flareclient/plugin/flare-client-plugin-result.js` (`ok, error, cancelled, unavailable, timeoutResult, unknownError`).
- `props` are strings; **`paneContext` is `null` on Web** (§12 #2).

**Cross-platform extension rule:** if a feature must work on all three clients, you must implement it three times (same id, same params, same result shape).

---

## 11. Required output when asked to build a screen

Produce, in order (complete files, with paths):
1. (Optional) `core/` context/schema + migration. No Flare references.
2. `state/<name>.json`.
3. `layout/<name>.json`.
4. `<name>.ex`.
5. Router line.
6. "After pasting": restart Phoenix (dev `code_reloader: false`); `npm run build` if web client code changed; rebuild Android/iOS if native code changed; for cached screens either set `use_cache false` while iterating or restart.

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
  alias MyApp.Core.Tasks   # list_for_user/1, create_for_user/2, toggle_for_user/2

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
Router: `screen "tasks", MyApp.FlareApp.Screens.Tasks, dock: true`

---

## 12. Behaviors of the current clients (verified in source)

1. **Dock visibility (`dock:` / `hide_dock`).** `TransitionOverlay` tracks `errorVisible` on Web, Android, and iOS so `hide()` / `_doHide()` only restores the dock to the screen's wanted state if an error card or connection-lost fallback actually hid it. `dock: false` in the router and `hide_dock(socket)` work cleanly across navigations.
2. **Web native panes get `paneContext = null`** (registered before `FlareClient` initializes the registry).
3. **Android ignores DivKit `templates`.**
4. **Android `layout_update` doesn't register new variables** (re-render only). Web and iOS keep values and register only brand-new variables.
5. **`null` in a patch is ignored** on all clients.
6. **Pending-var auto-registration:** Web & iOS scan JSON keys and `url` strings; Android only the `"flare_action"` JSON key (§4.2 #3).
7. **Double-tap guard:** Web global per action name; Android/iOS per mount.
8. **Plugin `on_*` carries no data.**
9. **`local_*` first declaration wins** for the client session.
10. **Web `haptic` directive ignores `style`** (clienttask honors it); Android/iOS honor it.
11. **Token storage:** Web `localStorage` `flare_token`; Android `SharedPreferences` `flare_auth_token`; iOS `UserDefaults` `flare_auth_token`.
12. **Legacy `local_flare_native_action`:** Android only (simulated QR + `open_browser`), leaves pending locks; unsupported on Web/iOS. Don't use.
13. **Android failed first loads:** two failed joins/connections before any content → blocking "connection" fallback. iOS: same threshold logic (2). After first success, a failed screen shows the per-screen error fallback.
14. **URL entry:** Web path `/<screen>` + `?k=v` → join params (`/` = `home`). Android/iOS dev client: typed URL path/query → entry screen/params.
15. **iOS action handler reads the URL only:** no `payload` support at all; plugin params and `expect_fields` come from URL query (`expect_fields` comma list). Action name falls back through `flare_action`, `action`, `type`, `name`, then URL path — still always write `flare_action`.
16. **iOS back navigation:** left-edge swipe = back; empty back stack closes (dismisses) the Flare screen.
17. **iOS:** only the `dock` mount exists (§9).
18. **Layout cache:** identical semantics on all three clients (§1.1). Web persists in `localStorage` (quota failures silently fall back to RAM).
19. **iOS min target iOS 14, ATS allows arbitrary loads** (HTTP dev servers OK); Android `usesCleartextTraffic="true"`. Tighten both for production.
20. **Android emulator host** is `10.0.2.2`; iOS simulator uses `localhost`.
21. **Responsive `local_wide_screen` & dock container colors:** All three clients initialize and update `local_wide_screen` automatically (`min-width: 768px` on Web, `R.bool.flare_wide_dock` on Android, `horizontalSizeClass == .regular` on iOS) and paint the dock container `#ffffff` / `#1c1c2e` on startup and on `toggle_dark_mode`.
22. **No drawer local intercepts:** `open_drawer`, `close_drawer`, `open_end_drawer`, `close_end_drawer` were removed from all three clients; only `toggle_dark_mode` is handled as a local-only `flare://action` intercept.
23. **Dock join failure:** if `flare:dock` fails to join (e.g. `"dock"` is not registered in the router), the dock stays hidden on all three clients, even on `dock: true` screens (Web `_dockBroken`, Android/iOS `dockBroken`). It is shown again if a later rejoin succeeds. Always register `screen "dock", ...` in the router.
24. **Boot-time errors and the island:** if the first screen never loads, the centered boot island is sent to the top by the error paths (`flyToTop()`), on Web also from `TransitionOverlay.showError()`. Android/iOS suppress the overlay's own 8 s timeout error card before the first successful load and escalate through the connection-lost fallback instead.

---

## 13. Outdated documentation: ignore these
- `Flare.Commands` (`commands.ex`) was **removed** from the framework. Anything mentioning it, `store_token`, `clear_storage`, `push_command_to_user`, `"commands"` envelopes, or `Phoenix.Token` signing is outdated. Real names: `Flare.Directives`, `store_login_token`, `clear_login_token`, `push_directive_to_client`, `"directives"`.
- `Flare.UserState` is now **`Flare.UserStateStore`** (it also holds the screen API). Docs/READMEs that say "UserState GenServer started at join", "cached flare_ values are already in socket.assigns", or "restored from state JSON declarations" are outdated.
- `config :flare, auto_persist: ...` was removed. Any doc mentioning it is outdated.
- README claim that demo credentials bypass the DB: outdated (template uses `users`/`identities`).
- `flare_demo`/`FlareDemo.AuthController` in older docs: use the template's `AuthController`.
- Main README "iOS client not yet implemented": outdated — `flare-ios-client/` exists.
- Any older doc mentioning `bottom_bar`, `top_bar`, `drawer`, `end_drawer`, `overlay`, `flare_overlay_visible`, `open_drawer`/`close_drawer`/`open_end_drawer`/`close_end_drawer`, `local_drawer_open`/`local_end_drawer_open`, `hide_scaffold`, `show_scaffold`, `scaffold:`, `persistentScreens`/`scaffoldRegions`, or `com.example.flare_android_client.TransitionOverlayView` (real: `dev.flareframework.client.TransitionOverlayView`) is outdated — those regions, drawer intercepts, and names were replaced by `dock`, `hide_dock`, `show_dock`, and `dock:`.
- `Flare_Client_Local_Engine_Protocol.md` file-layout section (§16) lists old paths (`flare/plugin/…`, `src/js/…`) and `FlareCommandHandler`; real: `dev/flareframework/client/flare/{plugin,task,export,nativepane,channel,cache}/…`, `src/flareclient/…`, `FlareServerDirectiveHandler`. Its `expect_fields` description predates the iOS URL variant (§5.4 C).
- `config :flare, endpoint:` in template config is unused.
- Client comments saying "server issues a guest token on first connect" are outdated; token-less connects are rejected.

---

## 14. Troubleshooting map

| Symptom | Cause |
|---|---|
| List never appears (Web) | `flare_*` array/dict not declared in `state/*.json` |
| Pending dim never works on Android | `local_flare_pending_<a>` not declared |
| Value gone after navigating away/back | It was a plain `assign` (screen-local). Use `put_user_state` + `get_user_state` in `mount/2`, or add the key to `global_keys` |
| `get_user_state` returns the default | Value was only `assign`ed, never `put_user_state`d; or the idle timeout expired the store (cache only, reload from DB) |
| Value resets after Back although it was `put_user_state`d | Idle timeout (`user_state_timeout`) cleared the store; use `get_user_state(...) \|\| db_value` in `mount/2` |
| List screen is slow / large patches | Whole array resent on every change; paginate on the server (§5.5) |
| `put_user_state` raises `ArgumentError` | Key not an atom starting with `flare_`, or value is `nil` (use `delete_user_state`) |
| Stored value doesn't change after `assign` | After `put_user_state`, call `put_user_state` again to update the stored copy |
| Restored global key overwritten on join | `mount/2` assigns it unconditionally; use `Map.get(socket.assigns, :key, default)` |
| `:auto` didn't update another screen | Key not declared in *that* screen's state JSON |
| Field won't clear | Assigned `nil`/removed key; assign `""`/`0`/`false`/`[]` |
| Join `unauthorized` | `authorize/2`/`roles:` mismatch (strings vs atoms) or missing `role_resolver` |
| Android "Error rendering screen" | Invalid DivKit JSON/enum or `templates` use |
| Web changes not visible | Forgot `npm run build` |
| `.ex` changes not visible | Restart server |
| JSON edit not visible on client | Server cached it: `use_cache false`, restart, or `Flare.update_layout/2`. (Client cache refreshes by itself once the server hash changes.) |
| Old layout keeps showing after you edited JSON | Server not restarted (ETS has old copy & old hash, so clients get a HIT on the old layout) |
| Cached screen log: "layout_cached but local copy missing" | Normal self-heal (client rejoins without hash); not an error |
| Event ignored | Missing `flare_action`, or same action in flight |
| Channel crashes on tap | `handle_event` raised/returned bad shape |
| Loop row action has empty params | Loop variable used in `payload` instead of `url` |
| Plugin works on Android/Web, not iOS | Params/`expect_fields` only in `payload` (iOS needs URL form) |
| Tap does nothing, button stays dim ~10 s | Server sent no reply (malformed event) → push timeout |
| Dock never appears | `screen "dock", ...` missing from the router (join failed, dock hidden, §12 #23) |
| Dock disappears/stays wrong size across tablet/desktop resize | Layout ignored `local_wide_screen` or used fixed height in sidebar mode instead of `wrap_content` |
| `open_drawer` / `close_drawer` tap spins or hits server | Drawer intercepts were removed; use `dock` + `local_wide_screen` or server-driven UI |

---

## 15. API cheat sheet (anything else doesn't exist)

```
Screen:      use Flare.Screen · screen_dir/1 · use_cache/1 · mount/2 handle_event/3 handle_info/2 authorize/2 topic/2
Socket:      assign/2 (keyword list) · assign/3 (atom key) · fields user_id screen_module screen_name assigns directives
UserState (screen API, auto-imported):
             put_user_state/2,3 · get_user_state/2,3 · delete_user_state/2 · clear_user_state/1 · user_state_keys/1
Directives:  navigate/2,3 · show_alert/3,4 · store_login_token/2 · clear_login_token/1 · haptic/1,2 · hide_dock/1 · show_dock/1
Router:      use Flare.Router · screen/2,3 (opts: roles, dock) · registered_screens/0
Flare:       push_to_user/3 · push_directive_to_client/3,4 · update_layout/2 · broadcast_to_screen/2 · broadcast_to_topic/2
             cross_device_update/2,3 (returns socket) · sync_user_state/2 (map | fun/1)
UserStateStore (raw, takes user_id): update/2 · update_with/2 · save/2 · get_all/1 · invalidate/2 · stop/1 · owner_node/1
Layout:      init_cache/0 · warm_cache/1 · invalidate/1 · declared_variable_names/2
Diff:        compute/2 · empty?/1 · split/2
Presence:    Phoenix.Presence API (Flare.Presence.list/1 …)
Client URLs: flare://action?flare_action=… | flare://clienttask?task=… | flare://clientplugin?plugin=…&result_var=…
Built-in local actions: toggle_dark_mode
Built-in tasks: open_browser force_logout haptic show_alert show_dock hide_dock retry_connection
Built-in pane: placeholder_pane
Reserved client vars: local_dark_mode local_wide_screen local_flare_pending_<action>
                      local_connection_lost_{icon,title,message} local_screen_error_message
Reserved join param: _layout_hash
Reserved envelope fields: layout_hash layout_cached dock directives
```

---

## 16. Final pre-flight checklist (every generated screen)

- [ ] Complete files with paths; "After pasting" list included.
- [ ] `use Flare.Screen` then `screen_dir __DIR__`; `mount/2` defined.
- [ ] Router name = JSON file names; screen registered; `dock: true | false | omitted` deliberate.
- [ ] `assign` keys atoms; `assign/2` gets a keyword list, never a map.
- [ ] No `local_*` assigns, no `nil` assigns, no structs/tuples, no directives in `mount`.
- [ ] No per-user layouts; no `_layout_hash` param use.
- [ ] Every `flare_*`, bound `local_*`, read `local_flare_pending_*`, plugin `result_var` declared with correct type; arrays/dicts declared.
- [ ] Actions: `flare://action?flare_action=…&k=@{encodeUri(…)}`; loop data only in `url`; unique action names.
- [ ] Plugin invocations: params in URL; `expect_fields` in both payload and URL.
- [ ] `handle_event` has a catch-all; query values parsed as strings; returns `{:noreply, socket}`/`{:error,_}`; `handle_info` returns `{:noreply, socket}`.
- [ ] List rows string-keyed maps; `item_builder` uses `getXFromDict` and a declared array.
- [ ] Lists that can grow are paginated on the server (`flare_page`, `flare_has_more`, prev/next actions); no full-table assigns.
- [ ] `global_keys` untouched unless live cross-screen sync was requested; `mount/2` chooses its source explicitly (DB first, `get_user_state` only for ephemeral UI memory).
- [ ] DivKit JSON: `card.log_id`, `state_id`, `"templates": {}`, `log_id` on each action, single quotes in expressions, valid enums, top padding ~56.
- [ ] State is explicit: real data read from the DB in `mount/2`; navigation memory only via `put_user_state`/`get_user_state` (atom `flare_` keys, never nil); no reliance on automatic restore except `global_keys`.
- [ ] Sync strategy chosen deliberately: `cross_device_update` (same user; `:auto` needs declarations), `global_keys`, `broadcast_to_topic` (multi-user).
- [ ] Reminders given (restart server / `npm run build` / rebuild native clients / `use_cache false` while iterating).