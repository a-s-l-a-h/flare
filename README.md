# 🔥 Flare

**Server-Driven UI for Elixir + Phoenix & DivKit.** Build native Android, iOS and Web
apps from one Elixir codebase. Your screens are Elixir modules, your UI is
JSON, and updates ship instantly (no app store review for UI changes).

This document is the developer reference for the Flare framework (the `flare/`
library) and its clients. It explains the architecture, every public API, the
screen lifecycle, state management, caching, authentication, the three client
SDKs, and how to build a new project on top of it.

> ⚠️ **This is a proof of concept (version 0.1), not production ready.**
> It demonstrates the SDUI architecture and core ideas. APIs will change. Use it to
> understand the pattern, run the demo, and build on these concepts.

> ⚠️ Documentation may occasionally lag behind code changes. When the README and the
> source disagree, the source wins. `FLARE_LLM_GUIDE.md` is the most exact,
> code-derived reference for generating screens.

---

## Why Flare Is Built on Processes (and What `UserStateStore` Is For)

### Every screen is its own process

Each open screen is one Phoenix Channel process (`flare:<screen>`), and the dock is
another. A user with Home open and the dock showing has two small, isolated processes.

```text
 Phone socket ─┬─ channel flare:home     (your assigns live here)
               └─ channel flare:dock     (your assigns live here)

 Flare.UserSupervisor ── UserStateStore("user_123")   <- lives OUTSIDE the channels
```

What this gives you:

- **A bug in one screen cannot take down anything else.** If `handle_event/3` crashes,
  only that channel dies. Phoenix tells that one client, the client rejoins, and
  `mount/2` runs again. Other screens, tabs and users never notice.
- **Users are isolated from each other.** One user's crash never touches another's.

The price: assigns live inside the channel process, so they **die with the screen**, and
a screen cannot read another screen's assigns.

### What `UserStateStore` is for

It is a small per-user in-memory **cache** that lives outside the channels, so a few
values can outlive a screen. It is created lazily on the first write, reads never create
it, and it stops after `user_state_timeout` of inactivity.

Use it for **ephemeral UI state**: active tab, a selected filter, a draft, "last section
I looked at". Writing these to the database on every tap would be wasteful and would
need a schema for throwaway data.

It only serves one user. It shares values between **that user's** screens and devices,
never between different users (use `topic/2` + `broadcast_to_topic` for that).

Do **not** use it as a database:

| Data | Where it belongs |
|---|---|
| Orders, profiles, counters, anything that must survive restarts or be shared across devices | **Database**, read in `mount/2` |
| Navigation memory, UI preferences for the session | `put_user_state` / `get_user_state` |
| A tiny value that must stay live-synced across all of a user's open screens | `global_keys` |

Losing the store (idle timeout, node crash, owner change) is safe by design: the next
`mount/2` reloads from the DB and falls back to defaults.

### It is explicit, not magic

Going back or opening a screen simply runs `mount/2` again. Nothing is restored for you
except `global_keys`:

```elixir
def mount(_params, socket) do
  user = Accounts.get_user!(socket.user_id)                  # DB = source of truth
  tab  = get_user_state(socket, :flare_tab, "overview")      # cache = navigation memory
  {:ok, assign(socket, flare_username: user.name, flare_tab: tab)}
end

def handle_event("pick_tab", %{"tab" => tab}, socket),
  do: {:noreply, put_user_state(socket, :flare_tab, tab)}    # assigns AND stores
```

### It is optional

If you never call `put_user_state` / `sync_user_state` and configure no `global_keys`, no
per-user process is ever created and Flare runs on your database alone. See
[Using only the database](#using-only-the-database-no-userstatestore).

### Cross-device sync does not need it

`Flare.cross_device_update/3` is plain PubSub: it patches the user's other open
connections and stores nothing. Only `sync_user_state`, `global_keys` and
`put_user_state` touch the store.

### Multiple nodes

Off by default. With `config :flare, distributed: true`, each user's store lives on one
owner node (rendezvous hash over nodes registered in `:pg`), and other nodes reach it
with one `:erpc` call. This only decides **where the store lives**. Nodes must still be
clustered (e.g. `dns_cluster`/`libcluster`) for PubSub to span them. The template does not
start `DNSCluster` yet; add `{:dns_cluster, "~> 0.1"}` to deps and
`{DNSCluster, query: Application.get_env(:my_app, :dns_cluster_query) || :ignore}` to your
supervisor children before going multi-node.

---

## Table of Contents

0. [Why Flare Is Built on Processes (and What `UserStateStore` Is For)](#why-flare-is-built-on-processes-and-what-userstatestore-is-for)
1. [What Flare Is](#what-flare-is)
2. [How It Works (30 second version)](#how-it-works-30-second-version)
3. [Getting a New Project Up and Running](#getting-a-new-project-up-and-running)
4. [Project Structure](#project-structure)
5. [Core Architecture](#core-architecture)
6. [The Screen Lifecycle](#the-screen-lifecycle)
7. [Creating a New Screen](#creating-a-new-screen)
8. [The Router](#the-router)
9. [State and Variables Deep Dive](#state-and-variables-deep-dive)
10. [Layout JSON and State JSON Files](#layout-json-and-state-json-files)
11. [The ETS Layout Cache, `use_cache` and the Client Layout Cache](#the-ets-layout-cache-use_cache-and-the-client-layout-cache)
12. [Directives (Server → Client Instructions)](#directives-server--client-instructions)
13. [Authentication and Tokens](#authentication-and-tokens)
14. [Authorization (`authorize/2` and Router Roles)](#authorization-authorize2-and-router-roles)
15. [Dock and the Two-Mount Architecture](#dock-and-the-two-mount-architecture)
16. [Shared / Multi-User Screens (`topic/2` and Presence)](#shared--multi-user-screens-topic2-and-presence)
17. [Server-Initiated Pushes and Cross-Device Sync](#server-initiated-pushes-and-cross-device-sync)
18. [The Binary Protocol and `optimize`](#the-binary-protocol-and-optimize)
19. [Client Local Engine: Tasks, Plugins, Native Panes](#client-local-engine-tasks-plugins-native-panes)
20. [The Web Client](#the-web-client)
21. [The Android Client](#the-android-client)
22. [The iOS Client](#the-ios-client)
23. [The `flare` CLI](#the-flare-cli)
24. [The Project Generator Script](#the-project-generator-script)
25. [Configuration Reference](#configuration-reference)
26. [Full API Reference](#full-api-reference)
27. [Troubleshooting / FAQ](#troubleshooting--faq)
28. [Variable System Cheat Sheet](#variable-system-cheat-sheet)

---


## Quick Setup with the Flare CLI

The `flare` CLI is still early, so you don't need to put it on your `PATH`.
Download the binary for your OS from the project's GitHub Releases into a folder
(for example `C:\Projects\`) and run it directly with `./flare.exe` on Windows
(or `chmod +x flare && ./flare` on macOS/Linux):

```bash
./flare.exe doctor            # check required tools (git >= 2.25, elixir, mix, node/npm)
./flare.exe create my_app     # asks for project location (parent folder) & Flare release
# Example prompts:
#   Project location (parent folder) [C:\Projects]: C:\Projects\demos
#   Choose release [1-5 or tag name] [v0.1.0]: 1

# Use --workspace from the folder where flare.exe lives:
./flare.exe --workspace C:\Projects\demos\my_app add web   # asks for client location (Enter = inside workspace)
./flare.exe --workspace C:\Projects\demos\my_app run web   # builds web client and starts Phoenix
```

*(Before `run web`, run `mix deps.get && mix ecto.create && mix ecto.migrate` inside `my_app/my_app/`.)*

Commands (pass `--workspace <path>` when running from outside a workspace):
- `./flare.exe create [name]`: new workspace + Phoenix app (`--path`, `--version`, `--force`)
- `./flare.exe add <web|android|ios>`: add an editable client (`--path`, `--package`, `--bundle-id`, `--client-version`, `--choose`)
- `./flare.exe run <server|web|android|ios>`: start Phoenix; builds `web`, prints run steps for `android`/`ios`
- `./flare.exe releases`: list available Flare versions
- `./flare.exe doctor`: verify installed tools
- `./flare.exe version`: print the CLI version

---



## What Flare Is

Flare is a Server-Driven UI (SDUI) library that sits on top of Phoenix Channels.
Instead of shipping a native UI in your app binary, your app ships a *renderer*
(DivKit, on Web / Android / iOS), and the actual screen layouts (what buttons
exist, what text they show, what happens when they are tapped) are JSON
documents served by your Elixir server at runtime.

Concretely, a "screen" in Flare is:

- **One Elixir module** (a `Flare.Screen`) that owns the screen's server-side
  logic: what data to load on mount, what happens on a button tap, what state
  variables the screen exposes to the client.
- **One `layout/<screen>.json` file**: a DivKit card describing the UI tree
  (containers, text, images, buttons, inputs, ...), with placeholders like
  `@{flare_count}` for values that come from the server.
- **One (almost always) `state/<screen>.json` file**: declares the *type* and
  *default value* of every variable the layout references.

Every screen maps 1:1 to a Phoenix Channel topic: `"flare:<screen_name>"`. When a
client joins that topic, the server:

1. Authenticates the connection (the host app's job, via `UserSocket`).
2. Authorizes access to that specific screen (`authorize/2` or router `roles:`).
3. Runs your screen's `mount/2` callback (query the DB, compute values).
4. Sends the client an `"init"` envelope with the layout JSON, the variable type
   definitions and the current values (or just the values, if the client already
   holds an identical cached layout).
5. From then on, `handle_event/3` handles taps from the client, and any state
   changes are diffed and pushed to the client as tiny `"patch"` messages.
   The layout is never resent.

DivKit renders the UI natively on each platform. Flare's job is: manage the
channel, diff state, ship patches, cache layouts, and route actions.

**Flare never handles identity.** It relies entirely on the host Phoenix
application to verify tokens in `UserSocket.connect/3` and hand Flare a
`user_id` string. Flare never issues tokens and never creates users.

---

## How It Works (30 second version)

```text
Client joins "flare:counter"
  -> Server sends INIT  { layout: <divkit json>, state: { flare_count: 3 } }
  -> Client renders the screen

User taps "+"
  -> Client pushes  { type: "increment", payload: {} }
  -> Server runs handle_event, assigns flare_count: 4
  -> Server computes DIFF: only flare_count changed
  -> Server sends PATCH { state: { flare_count: 4 } }
  -> Client updates the variable, DivKit re-renders the number
```

No page reloads, no REST APIs for UI, no client-side routing logic.

---

## Getting a New Project Up and Running

There are two ways to create a project: the `flare` CLI (recommended, see
[The `flare` CLI](#the-flare-cli)) or the Python generator
(see [The Project Generator Script](#the-project-generator-script)). The steps below
assume a project laid out like the monorepo: a `flare/` framework folder, the client
folders, and your app folder as siblings.

### Step 1: Create the project

With the generator:

```bash
python3 create_flare_project.py
```

You are asked for a **project name** (becomes your Elixir app name in snake_case and
module prefix in PascalCase; `Coffee Shop` gives `coffee_shop` / `CoffeeShop.*`) and a
**destination folder**. The result:

```
<destination>/<project_name>/
├── flare/                     <- the framework, copied verbatim
├── flare-android-client/      <- Android SDK + host app, copied verbatim
├── flare-web-client/          <- Web SDK + host app, copied verbatim
├── .gitignore
├── README.md
└── <project_name>/            <- YOUR new Phoenix app (renamed from the template)
```

> The generator does not copy `flare-ios-client/` unless you add it to
> `STATIC_COPY_ITEMS` in `create_flare_project.py`. The CLI (`flare add ios`) does.

### Step 2: Install Elixir and Erlang/OTP

```bash
elixir -v
```

If missing, install from https://elixir-lang.org/install.html (Elixir 1.15+ is what
the template declares).

### Step 3: Build the web client

The web client is a small esbuild-bundled JS app (Phoenix JS client + DivKit). Phoenix
serves its `dist/` folder as static assets. Rebuild after **any** change under
`flare-web-client/src/`:

```bash
cd flare-web-client
npm install
npm run build
```

`npm run build` bundles `src/app/app.js` into `dist/assets/` and runs
`scripts/copy-files.js` (copies `index.html` and `static/` into `dist/`). The output
lands in `flare-web-client/dist/`, which is exactly the path your app's `Endpoint` and
`PageController` expect.

> **Do not move `flare-web-client/` relative to your app folder.** The relative path
> (`../../../../flare-web-client/dist`) is baked into `lib/<app>/http/endpoint.ex` and
> `lib/<app>/http/controllers/page_controller.ex`.

### Step 4: Fetch Elixir dependencies

```bash
cd <project_name>            # the inner Phoenix app folder
mix deps.get
```

This pulls Phoenix, Bandit, Ecto + SQLite3, Joken (JWT), Pbkdf2 and
`{:flare, path: "../flare"}`, a **path dependency** on the sibling `flare/` folder.

### Step 5: Create and migrate the database

```bash
mix ecto.create
mix ecto.migrate
```

The template ships SQLite and starter migrations for `users`, `identities` and
`counters`. Add your own under `priv/repo/migrations/`.

### Step 6: Start the server

```bash
mix phx.server
```

It binds to `http://0.0.0.0:4000` (see `config/dev.exs`). Open
`http://localhost:4000`: you get the login / guest screen, then the `home` screen.

> The template sets `code_reloader: false` in dev. **Restart the server after editing
> `.ex` files.** JSON changes depend on `use_cache` (see
> [the cache section](#the-ets-layout-cache-use_cache-and-the-client-layout-cache)).

For an interactive shell attached to the server:

```bash
iex -S mix phx.server
```

Handy for calling `Flare.push_to_user/3`, `Flare.broadcast_to_screen/2`, or the
included diagnostic `YourApp.Utils.FlareMemoryAudit.run()`.

### Step 7: Try a native client

- **Android:** open `flare-android-client/` in Android Studio and run. In the dev
  client enter `http://10.0.2.2:4000/` (the emulator's alias for your computer).
- **iOS (Mac only):** `cd flare-ios-client && xcodegen generate`, then build for the
  simulator in Xcode. Enter `http://localhost:4000/`. CI builds it with
  `.github/workflows/build-ios.yml`.

---

## Project Structure

### The framework (`flare/`)

```
flare/
├── lib/
│   ├── flare.ex                 # Public API: push_to_user, broadcast_*, sync_user_state, ...
│   └── flare/
│       ├── application.ex       # OTP app: ETS cache, Registry, UserSupervisor, PubSub, Presence
│       ├── channel.ex           # The Phoenix.Channel: join / mount / handle_in / handle_info
│       ├── diff.ex              # Pure assigns diffing
│       ├── directives.ex        # navigate, show_alert, store_login_token, haptic, dock control...
│       ├── janitor.ex           # Only when distributed: true; cleans stores a node no longer owns
│       ├── layout.ex            # ETS cache + layout hash + envelope builders
│       ├── lifecycle.ex         # Safe wrapper around mount / handle_event / handle_info
│       ├── logger.ex            # Internal [FLARE ...] logger
│       ├── presence.ex          # Phoenix.Presence for shared screens
│       ├── router.ex            # `use Flare.Router` + `screen/3` macro
│       ├── screen.ex            # `use Flare.Screen` behaviour + macros
│       ├── serializer.ex        # Custom serializer: gzip binary frames
│       ├── socket.ex            # Flare.Socket struct
│       └── user_state_store.ex  # Per-user in-memory store + the screen-facing state API
├── EXPRESSION_RESOLUTION.md     # Cross-platform expression contract (legacy payload path)
├── mix.exs
└── README.md
```

### The clients

```
flare-web-client/        src/app (host app: login, extensions), src/flareclient (SDK)
flare-android-client/    :app (host), :flareclient (SDK), :flareclient-extensions-builtin,
                         :flareclient-extensions-community
flare-ios-client/        FlareApp (host), FlareClient (SDK), FlareClientExtensionsBuiltin
```

Each client has an SDK part ("core", upgraded by the CLI) and a host-app part (yours
to edit: login UI, package name, extension registration).

### A generated app (`<project_name>/`)

```
<project_name>/
├── config/
│   ├── config.exs            # :flare and your app config (router, global_keys, DB, ...)
│   └── dev.exs / prod.exs / test.exs / runtime.exs
├── lib/<project_name>/
│   ├── application.ex        # Your OTP app: Repo, PubSub, Endpoint
│   ├── core/                 # Domain logic (Ecto schemas, contexts). NEVER references Flare.*
│   │   ├── accounts/         # User, Identity, AuthToken
│   │   └── counters/         # Counter demo schema
│   ├── flare_app/
│   │   ├── flare_router.ex   # `use Flare.Router`: registers every screen
│   │   ├── dock/             # The persistent navigation chrome (bottom bar / sidebar)
│   │   └── screens/<name>/{<name>.ex, layout/<name>.json, state/<name>.json}
│   ├── http/
│   │   ├── endpoint.ex       # Static assets + /socket with Flare.Serializer
│   │   ├── http_router.ex    # /auth/* and catch-all -> PageController
│   │   ├── user_socket.ex    # Verifies the token, assigns :user_id
│   │   └── controllers/      # AuthController, PageController
│   ├── repo.ex
│   └── utils/flare_memory_audit.ex
├── priv/repo/migrations/
└── mix.exs                   # {:flare, path: "../flare"} lives here
```

**`lib/<app>/flare_app/`** is where 100% of your Server-Driven UI lives.
**`lib/<app>/core/`** is plain Elixir/Ecto business logic, decoupled from Flare:
screens call into `core/`, never the other way around. Keep this separation.

---

## Core Architecture

### Startup sequence (`Flare.Application`)

`Flare.Application` starts automatically because `:flare` is a dependency:

1. **`Flare.Layout.init_cache/0`** creates the ETS table `:flare_layout_cache`
   *before* the supervisor tree, so it exists before any channel can read it.
2. **Supervisor tree** (`:one_for_one`):
   - `Flare.Registry`: maps `user_id` to its user-state process.
   - `Flare.UserSupervisor`: `DynamicSupervisor` for per-user store processes.
   - `Flare.PubSub`: broadcasts between a user's own screens and fan-out to many users.
   - `Flare.Presence`: tracks who is on shared screens.
   - Only when `config :flare, distributed: true`: a `:pg` scope and `Flare.Janitor`.
3. **`Flare.Layout.warm_cache/1`** reads `router.registered_screens()` and, for every
   screen with `use_cache true` (default), reads its `layout/*.json` and
   `state/*.json` **once**, computes the layout hash, and stores them in ETS
   (gzipped too when `optimize: true`). This runs before the endpoint accepts sockets.

If a layout file is missing or malformed, Flare **raises at boot** with the exact
screen module and path.

### Two separate kinds of "memory"

1. **The ETS layout cache** holds only static, shared `layout/*.json` +
   `state/*.json` templates (plus their hash). Never user-specific.
2. **`Flare.UserStateStore`** is an optional per-user, in-memory **cache** of
   `flare_*` values. It is created lazily on the first write, never at join. Users
   who store nothing cost no process. It is a cache, never the source of truth.

They never mix: ETS never holds user data; the store never holds layouts.

### `Flare.Socket`

Every `mount/2`, `handle_event/3` and `handle_info/2` receives and returns a
`%Flare.Socket{}`:

```elixir
defstruct [
  :user_id,        # String user id (never nil inside your callbacks)
  :screen_module,  # e.g. MyApp.FlareApp.Screens.Home
  :screen_name,    # e.g. "home"
  assigns: %{},    # flare_* values
  directives: []   # queued client instructions for this event cycle
]
```

Mutate it with `assign/2` / `assign/3` (imported by `use Flare.Screen`):

```elixir
socket = assign(socket, :flare_count, 5)             # key MUST be an atom
socket = assign(socket, flare_count: 5, flare_name: "Ahmad")   # keyword list, NOT a map
```

Both return a new socket. Never assign `nil` and never assign `local_*` keys.

---

## The Screen Lifecycle

Exact sequence when a client joins `"flare:<screen_name>"`:

```
Client                           Flare.Channel                    Your Screen Module
  |                                    |                                  |
  |--- join("flare:home", params) ---->|                                  |
  |                          [1] user_id must be non-nil                  |
  |                          [2] pop internal "_layout_hash" from params  |
  |                          [3] subscribe PubSub topics:                 |
  |                              "user:<id>", "screen:<id>:<screen>",      |
  |                              "broadcast:<screen>" (or topic/2 value)  |
  |                          [4] resolve module via router.screen_for!    |
  |                          [5] AUTHORIZE (authorize/2 or router roles)  |
  |                                    |--- rejected -> {:error, unauthorized}
  |                          [6] restore ONLY global_keys into assigns    |
  |                          [7] track Presence (only for topic/2 screens)|
  |                                    |------ mount(params, socket) ---->|
  |                                    |<----- {:ok, socket} -------------|
  |                          [8] build init envelope (full, or            |
  |                              "layout_cached" if hash matches)         |
  |<-- join reply ok ------------------|                                  |
  |<-- push "init" --------------------|                                  |
  |                                    |                                  |
  |--- push "event" {type,payload} --->|--- handle_event/3 -------------->|
  |                                    |<-- {:noreply, socket} -----------|
  |                          [9]  diff old vs new assigns                 |
  |                          [10] split: global_keys vs screen-local      |
  |                          [11] global keys: store + broadcast to user  |
  |<-- push "patch" {state, directives}|                                  |
  |<-- reply :ok ----------------------|                                  |
  |                                    |                                  |
  |--- leave / disconnect ------------>|                                  |
  |                          [12] terminate: flush ONLY global_keys       |
```

Important subtleties:

- **Authorization always runs before `mount/2`.** Rejected clients get only
  `{"reason": "unauthorized", ...}`: no layout, no state.
- **`local_*` keys never travel from the server.** `Flare.Diff.compute/2` strips them
  from patches. (But `init.state` is the raw assigns, so never `assign` a `local_*`
  key on the server; it would overwrite the client's value on join.)
- **Only `global_keys` are restored on join and flushed on terminate.** Every other
  assign is screen-local and dies with the screen. See
  [State and Variables](#state-and-variables-deep-dive).
- **Directives added inside `mount/2` are NOT sent** (`init` does not serialize
  them). Use `handle_event/3`, `handle_info/2`, or `Flare.push_directive_to_client/4`.
- **Presence tracking happens strictly after authorization**, so a rejected user never
  leaks into a presence list.

---

## Creating a New Screen

### Minimal example

```elixir
# lib/my_app/flare_app/screens/welcome/welcome.ex
defmodule MyApp.FlareApp.Screens.Welcome do
  use Flare.Screen
  screen_dir __DIR__

  @impl true
  def mount(_params, socket) do
    {:ok, assign(socket, flare_title: "Welcome!")}
  end
end
```

```json
// lib/my_app/flare_app/screens/welcome/layout/welcome.json
{
  "card": {
    "log_id": "welcome_screen",
    "states": [
      {
        "state_id": 0,
        "div": { "type": "text", "text": "@{flare_title}", "font_size": 22 }
      }
    ]
  },
  "templates": {}
}
```

```json
// lib/my_app/flare_app/screens/welcome/state/welcome.json
{
  "variables": [
    { "name": "flare_title", "type": "string", "value": "" }
  ]
}
```

Register it:

```elixir
# lib/my_app/flare_app/flare_router.ex
defmodule MyApp.FlareApp.FlareRouter do
  use Flare.Router
  screen "welcome", MyApp.FlareApp.Screens.Welcome, dock: true
  screen "dock",    MyApp.FlareApp.Dock
end
```

`screen_dir __DIR__` is **mandatory**, directly below `use Flare.Screen`. It tells
Flare where the `layout/` and `state/` folders are.

### The callback surface

```elixir
@callback mount(params :: map(), socket :: Flare.Socket.t()) ::
            {:ok, Flare.Socket.t()} | {:error, term()}

@callback handle_event(event :: String.t(), payload :: map(), socket :: Flare.Socket.t()) ::
            {:noreply, Flare.Socket.t()} | {:error, term()}

@callback handle_info(message :: term(), socket :: Flare.Socket.t()) ::
            {:noreply, Flare.Socket.t()}

@callback authorize(user_id :: String.t(), params :: map()) :: :ok | {:error, term()}

@callback topic(user_id :: String.t(), params :: map()) :: String.t() | :default
```

Defaults injected by `use Flare.Screen` (all overridable):

```elixir
def authorize(_user_id, _params), do: :ok
def handle_event(_event, _payload, socket), do: {:noreply, socket}
def handle_info(_msg, socket), do: {:noreply, socket}
def topic(_user_id, _params), do: :default
def __use_cache__, do: true
```

`use Flare.Screen` also imports `assign/2,3`, everything in `Flare.Directives`, and the
user-state API (`put_user_state`, `get_user_state`, `delete_user_state`,
`clear_user_state`, `user_state_keys`).

### `mount/2`

Called once per join. Query the database here, compute values, `assign` them. They
become the `state` in the `"init"` envelope.

```elixir
@impl true
def mount(_params, socket) do
  {:ok, counter} = CounterRecord.get_or_create_for_owner(socket.user_id)

  socket
  |> assign(:flare_count, counter.current_count)
  |> assign(:flare_last_updated, format_time(counter.last_updated_at))
  |> then(&{:ok, &1})
end
```

`params` is the join params map (**string keys**; every URL query value is a
string). `socket.assigns` starts **clean**: it contains only `global_keys` values
(if any were stored). To get remembered UI values, ask explicitly with
`get_user_state/3` (see below).

### `handle_event/3`

Called on every `flare://action` tap. `event` is the `flare_action` value; `payload`
holds all the URL query params (plus `"flare_action"`).

```elixir
@impl true
def handle_event("increment", _payload, socket) do
  {:ok, counter} = CounterRecord.get_or_create_for_owner(socket.user_id)
  {:ok, updated} = CounterRecord.increment(counter)
  {:noreply, assign(socket, :flare_count, updated.current_count)}
end

def handle_event("go_back", _payload, socket), do: {:noreply, navigate(socket, "home")}
def handle_event("logout", _payload, socket),
  do: {:noreply, socket |> clear_user_state() |> clear_login_token()}
def handle_event(_event, _payload, socket), do: {:noreply, socket}   # catch-all!
```

Anything you assign is diffed and sent as a `"patch"` automatically. A raising
callback, or a return other than `{:noreply, _}` / `{:error, _}`, crashes the channel
(the client rejoins). Always add a catch-all clause.

### `handle_info/2`

Receives process messages: timers, PubSub, async results. Same diff-and-patch
behavior. It **must** return exactly `{:noreply, socket}`.

```elixir
def mount(_params, socket) do
  Process.send_after(self(), :refresh, 5_000)
  {:ok, socket}
end

def handle_info(:refresh, socket) do
  Process.send_after(self(), :refresh, 5_000)
  {:noreply, assign(socket, flare_visitors: MyApp.Dashboard.visitors())}
end

def handle_info(_msg, socket), do: {:noreply, socket}
```

### `authorize/2`

Return `:ok` or `{:error, reason}`. Runs strictly before `mount/2`, entirely
server-side.

```elixir
def authorize("guest_" <> _, _params), do: {:error, :guests_not_allowed}
def authorize(_user_id, _params), do: :ok
```

If a screen defines `authorize/2`, it takes **full priority** over router `roles:`.

### `topic/2`

Override to scope broadcasts to one *instance* of a screen (a room, a document):

```elixir
def topic(_user_id, params), do: "window:#{String.upcase(params["code"] || "")}"
```

See [Shared Screens](#shared--multi-user-screens-topic2-and-presence).

### `use_cache`

```elixir
use_cache false   # always read layout/state from disk, no ETS, no client cache
```

---

## The Router

```elixir
defmodule MyApp.FlareApp.FlareRouter do
  use Flare.Router

  screen "home",       MyApp.FlareApp.Screens.Home,       dock: true
  screen "onboarding", MyApp.FlareApp.Screens.Onboarding, dock: false
  screen "profile",    MyApp.FlareApp.Screens.Profile                      # dock untouched
  screen "admin",      MyApp.FlareApp.Screens.Admin,      roles: ["admin"]

  screen "dock", MyApp.FlareApp.Dock
end
```

```elixir
config :flare, router: MyApp.FlareApp.FlareRouter
```

On every join, `router.screen_for!(screen_name)` resolves the module. An unregistered
screen name **raises** with a message telling you which line to add. **Register every
screen, including `"dock"`.**

### `dock:` option

`dock: true` shows the dock when the screen loads, `dock: false` hides it (content
uses the full screen), omitted leaves it as-is. See
[Dock](#dock-and-the-two-mount-architecture).

### `roles:` option

Only users whose resolved role is in the list can join:

```elixir
config :flare, role_resolver: {MyApp.Core.Accounts.User, :get_role, 1}
```

The resolver takes a `user_id` string and returns a role (or `nil`). The check is
`resolved_role in roles`, so **types must match exactly** (the template's
`User.get_role/1` returns **strings**, so write `roles: ["admin"]`).

If a screen declares `roles:` but no resolver is configured, Flare **fails closed**
(denies, and logs what to fix). If neither `roles:` nor a custom `authorize/2` exists,
the screen is open to any authenticated user, guests included.

---

## State and Variables Deep Dive

### Three variable families

| Prefix | Owner | Behavior |
|---|---|---|
| `flare_x` | Server | `assign` it. Diffed and patched to the client after every event. **Screen-local: dies when the screen closes**, unless saved explicitly or listed in `global_keys`. |
| `local_x` | Client | Declared in `state/*.json`. Never synced. Never `assign` it on the server. |
| `local_flare_pending_<action>` | SDK | `true` from tap until the server ACK/patch, then `false`. Use for loading UI. |

### `flare_` variables: screen-local by default

A plain `assign(socket, :flare_x, v)`:

- appears in `init.state` on the next join of that screen (because `mount/2` re-assigns it),
- is diffed and patched to the client on change,
- is **not stored anywhere** and is **not restored** automatically on the next join.

The database is the source of truth: read it in `mount/2`. There are two explicit ways
to keep a value beyond the screen's life.

### Way 1: `put_user_state` / `get_user_state` (navigation memory)

A cheap per-user in-memory cache for UI values you want to remember across navigation
(not data that must survive restarts or be shared across devices; that lives in the DB).

```elixir
def mount(_params, socket) do
  user = Accounts.get_user!(socket.user_id)                    # DB = fresh truth
  tab  = get_user_state(socket, :flare_tab, "overview")        # cache = navigation memory
  {:ok, assign(socket, flare_username: user.name, flare_tab: tab)}
end

def handle_event("pick_tab", %{"tab" => tab}, socket) do
  {:noreply, put_user_state(socket, :flare_tab, tab)}          # assigns AND stores
end
```

| Function | Behavior |
|---|---|
| `put_user_state(socket, key, value)` / `(socket, map)` | Validates, stores **and assigns**. Returns the socket. |
| `get_user_state(socket_or_id, key, default \\ nil)` | Reads one stored value. Never starts a process. |
| `delete_user_state(socket_or_id, key_or_keys)` | Removes keys. |
| `clear_user_state(socket_or_id)` | Wipes the whole store (use on logout). |
| `user_state_keys(socket_or_id)` | Lists stored keys. |

Rules (violations raise `ArgumentError`): keys are atoms starting with `flare_`;
values are JSON-encodable and **never `nil`** (use `delete_user_state`). After
`put_user_state`, a plain `assign` of the same key does **not** update the stored copy.

### Way 2: `global_keys` (live sync across all of a user's open screens)

```elixir
config :flare, global_keys: [:flare_active_tab]
```

A key listed here is:

- saved to the user store automatically when assigned,
- broadcast live to **all** of that user's open channels (other screens, other devices),
- the **only** kind of value restored automatically into `socket.assigns` on join.

**Is `global_keys` a good idea? Use it sparingly.** Keep it for tiny values that must
stay identical everywhere: `flare_active_tab`, a theme, an unread badge count. Do not use
it for lists, large maps, or anything that is really DB data.

Reasons for caution:

- It is automatic and implicit (the opposite of the explicit API above): an `assign`
  anywhere silently stores and broadcasts the value.
- It is the only thing restored on join without the developer asking.
- A screen's `mount/2` can override the restored value (the template dock does this).
  Use `Map.get(socket.assigns, :flare_active_tab, "home")` to keep the restored value.
- Every change fans out to all of that user's open channels.

The feature is opt-in via config. Keep the list short and prefer
`put_user_state` / `get_user_state` for everything else.

### Using only the database (no `UserStateStore`)

You can run Flare on your database alone, with **zero framework edits**:

- Don't call `put_user_state`, `sync_user_state` or `get_user_state`.
- Leave `global_keys` as `[]` (or remove it).

Then `do_mount` skips the store lookup, `terminate` saves an empty map (a no-op), and no
per-user process is ever created. Each screen reads the DB in `mount/2` and writes the DB
in `handle_event/3`.

Trade-off: values like "active tab" must either go to the DB (a write per tap) or be
dropped. The template dock uses `flare_active_tab` as a global key, so if you go DB-only,
remove it from `config :flare, global_keys` in `config.exs` and from the dock, and derive
the active tab from something else (a DB value or the join params).

### Back button: you decide where values come from

Going back leaves the channel and rejoins the previous screen with its saved join params,
and `mount/2` runs again. Flare restores nothing on its own except `global_keys`. In
`mount/2` the developer chooses the source:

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

If you only do DB operations, that works fine; the framework never forces the store.
`get_user_state` returns `nil` (or your default) when nothing is stored or the idle timeout
cleared it, so the `||` fallback to the DB is the safe pattern.

### `local_` variables

Client-owned, declared in `state/*.json`. On init, if a `local_` variable **already
exists** in the client's variable store (set earlier this session, or restored from
storage like `local_dark_mode`), the client **skips re-registering it** from the new
screen's JSON default. First declaration wins for the whole client session. This is
what stops `local_dark_mode` resetting on every navigation. Use unique names per
screen when you want a fresh default.

Pre-registered by every client: `local_dark_mode` (persisted), `local_wide_screen`
(responsive breakpoint), `local_connection_lost_*` and `local_screen_error_message`
(used by the built-in error screens).

### Serialization rules for assigned values

- JSON-encodable only: strings, numbers, booleans, lists, maps, atoms. **No Ecto
  structs, no tuples.** Format dates to strings yourself.
- List items: **string-keyed maps with non-nil primitive values.**
- **Never assign `nil`.** `null` in a patch is ignored by every client. "Clear" a value
  by assigning `""`, `0`, `false`, `[]` or `%{}`.
- Send floats for `number` variables (`5.0`).
- Diffing is flat-key only: changing one list element resends the whole list.
  Paginate big lists server-side.

### `Flare.UserStateStore` (the engine)

One GenServer per user, keyed by `user_id` in `Flare.Registry`, created **lazily on
the first write**, stopped after `user_state_timeout` ms of inactivity (default 5 min).
Reads never create a process. It is a **cache**: losing it (idle timeout, node crash)
only means the next `mount/2` re-reads from the DB.

Raw API (takes a `user_id`; used by `Flare.Channel` and `Flare`):

```elixir
Flare.UserStateStore.update(user_id, values)        # merge + broadcast diff to the user's channels
Flare.UserStateStore.update_with(user_id, fun)      # atomic read-modify-write inside the process
Flare.UserStateStore.save(user_id, values)          # merge, NO broadcast (flare_ keys only; nil removes)
Flare.UserStateStore.get_all(user_id)               # whole map, never starts a process
Flare.UserStateStore.invalidate(user_id, keys)
Flare.UserStateStore.stop(user_id)
Flare.UserStateStore.owner_node(user_id)
```

### Distribution (off by default)

`config :flare, distributed: true` makes each user's store live on one *owner* node
(rendezvous hash over nodes registered in `:pg`); other nodes reach it with one `:erpc`
call. `Flare.Janitor` stops stores a node no longer owns when cluster membership
changes. The template's `runtime.exs` turns it on with `FLARE_DISTRIBUTED=true`. All
nodes must share the same `JWT_SECRET`.

### The Diff engine

```elixir
Flare.Diff.compute(old_assigns, new_assigns)
# changed/new keys with new values; removed keys as nil; local_ keys always excluded

Flare.Diff.empty?(diff)
# true if nothing changed; used to skip sending empty patches

Flare.Diff.split(diff, global_keys)
# {global_diff, screen_diff}
```

---

## Layout JSON and State JSON Files

### File placement

```
<screen_dir>/
├── layout/<screen_name>.json     <- REQUIRED: the DivKit card
└── state/<screen_name>.json      <- optional: variable type definitions
```

`<screen_name>` must match the router string exactly. A missing layout raises at boot
(cached screens) or at first join (uncached). A missing state file means "no variables".

### `layout/<screen>.json`: the DivKit card

A plain [DivKit](https://divkit.tech/) card (DivKit 32.52.0 on all clients). Flare adds
only the `@{flare_x}` bindings and the `flare://` action URLs.

```json
{
  "card": {
    "log_id": "counter_screen",
    "states": [
      {
        "state_id": 0,
        "div": {
          "type": "container",
          "orientation": "vertical",
          "items": [
            { "type": "text", "text": "@{flare_count}", "font_size": 72 },
            {
              "type": "text",
              "text": "+",
              "action": { "log_id": "btn_plus", "url": "flare://action?flare_action=increment" }
            }
          ]
        }
      }
    ]
  },
  "templates": {}
}
```

Notes:

- Expressions `@{...}` use **single quotes** inside.
- Every `action` needs a static `log_id`.
- Android parses strictly: an invalid property or enum fails the screen render.
- **Do not use DivKit `templates`.** Keep `"templates": {}` and inline everything.
- **Layouts are identical for every user.** Personalize via `flare_*` variables, never
  by generating different JSON per user (the layout is cached by hash).

### Three action families, routed by URL host

| URL | What | Server? | Result |
|---|---|---|---|
| `flare://action?flare_action=NAME&k=v` | Server event | yes | next `patch` |
| `flare://clienttask?task=ID&k=v` | Synchronous on-device task | no | none |
| `flare://clientplugin?plugin=ID&result_var=VAR&...` | Async native capability | no (opt-in) | dict in `VAR` |

Unknown `flare://` hosts are ignored.

#### `flare://action`

```json
"action": {
  "log_id": "btn_check",
  "url": "flare://action?flare_action=preview_code&code=@{encodeUri(local_code_input)}"
}
```

- `flare_action` is **required**; it becomes the `event` your `handle_event/3` matches.
- Other query params become keys in `payload` (all strings).
- DivKit resolves `@{...}` inside the URL (including functions like `encodeUri()` and
  `item_builder` loop variables) **before** the client SDK sees it. Always wrap free
  text in `encodeUri(...)`.
- A tap whose action is already in flight is ignored (double-tap guard).
- `toggle_dark_mode` is intercepted locally on every client: no server trip.

> **Legacy:** dynamic values in `action.payload` are not expression-resolved by DivKit,
> so the Web/Android SDKs resolve `@{var}` strings there themselves (see
> `EXPRESSION_RESOLUTION.md`). The iOS client does not read `payload` at all.
> **Always use URL query params for new screens.**

### `state/<screen>.json`: variable declarations

```json
{
  "variables": [
    { "name": "flare_count",        "type": "integer", "value": 0 },
    { "name": "flare_last_updated", "type": "string",  "value": "" },
    { "name": "flare_items",        "type": "array",   "value": [] },
    { "name": "local_code_input",   "type": "string",  "value": "" },
    { "name": "local_flare_pending_confirm", "type": "boolean", "value": false },
    { "name": "flare_lat", "type": "number", "value": 0.0, "exported": true }
  ]
}
```

Types: `string | integer | number | boolean | array | dict`.

**Declare:**

1. Every `flare_*` the screen uses (client type registration; also required for
   `Flare.cross_device_update(..., :auto)` to reach the screen). **Arrays and dicts are
   mandatory**: the Web client silently skips undeclared arrays/objects.
2. Every `local_*` the layout binds (input `text_variable`, toggles, plugin `result_var`).
3. Every `local_flare_pending_<action>` the layout *reads* (Android only auto-registers
   these from a JSON key named `"flare_action"`, not from URL strings; Web and iOS scan
   both; declaring is always safe).

`"exported": true` mirrors the variable one-way into `FlareExportedVariables` for
native code (see [Local Engine](#client-local-engine-tasks-plugins-native-panes)).

This file is part of the layout hash: changing it refreshes client caches.

### Inputs

```json
{ "type": "input", "text_variable": "local_title", "hint_text": "Title",
  "width": {"type":"match_parent"}, "height": {"type":"fixed","value":46} }
```

`local_title` must be declared. The server cannot reset a `local_` value.

### Repeating lists: `item_builder`

```json
{
  "type": "gallery", "orientation": "vertical",
  "width": {"type":"match_parent"}, "height": {"type":"match_parent"},
  "item_builder": {
    "data": "@{flare_tasks}",
    "data_element_name": "task",
    "prototypes": [
      {
        "div": {
          "type": "text",
          "text": "@{getStringFromDict(task,'title')}",
          "action": {
            "log_id": "btn_toggle",
            "url": "flare://action?flare_action=toggle_task&id=@{encodeUri(getStringFromDict(task,'id'))}"
          }
        }
      }
    ]
  }
}
```

1. Declare the array in `state/*.json`. 2. Assign a list of string-keyed maps with
non-nil primitives. 3. Read fields with `getStringFromDict` / `getIntegerFromDict` /
`getNumberFromDict` / `getBooleanFromDict` / `getDictFromDict` / `getArrayFromDict`.
4. Always set `data_element_name`. 5. Loop actions carry data in `action.url` with
`encodeUri`, **never** in `payload`.

**Prefer pagination.** Diffing is flat-key, so changing one list element resends the
**whole** array on every patch. Keep arrays small: assign only the current page from the
database (for example 20 rows) plus `flare_page` and `flare_has_more`, and add
"Previous" / "Next" (or "Load more") actions. Send the whole table only when it is
known to be small (a few dozen rows at most).

```elixir
@page_size 20

def mount(_params, socket), do: {:ok, load_page(socket, 1)}

def handle_event("next_page", _p, socket),
  do: {:noreply, load_page(socket, socket.assigns.flare_page + 1)}

def handle_event("prev_page", _p, socket),
  do: {:noreply, load_page(socket, max(socket.assigns.flare_page - 1, 1))}

defp load_page(socket, page) do
  # fetch one extra row to know whether another page exists
  rows = Tasks.list_for_user(socket.user_id, limit: @page_size + 1, offset: (page - 1) * @page_size)

  assign(socket,
    flare_page: page,
    flare_has_more: length(rows) > @page_size,
    flare_tasks: rows |> Enum.take(@page_size) |> Enum.map(&row/1)
  )
end
```

### Pending-state UI

```json
"alpha": "@{local_flare_pending_submit ? 0.5 : 1.0}",
"text":  "@{local_flare_pending_submit ? 'Saving...' : 'Save'}"
```

---

## The ETS Layout Cache, `use_cache` and the Client Layout Cache

### Server side: ETS

With `use_cache true` (default), each screen's `layout/*.json` and `state/*.json` are
read **once at startup** into ETS. Every join reads from RAM: zero disk I/O at runtime.

```elixir
defmodule MyApp.Welcome do
  use Flare.Screen
  screen_dir __DIR__
  use_cache false   # read fresh from disk on every join; no ETS, no hash, no compression
end
```

Set `use_cache false` **only while iterating on a screen's JSON** (it affects only that
screen). Flip it back for production. The template marks demo screens with
`use_cache true # set false in development time`.

### Layout hash

Whenever a layout is loaded into RAM, the server computes one SHA-256 over the **raw
file bytes**:

```
sha256("v1:" <> screen_name <> <<0>> <> layout_bytes <> <<0>> <> state_bytes)
```

Same bytes give the same hash across restarts and servers; a one-byte edit gives a
different hash. It lives only in RAM (inside the ETS entry).

### Client side: layout cache

Clients keep `{hash, layout, variables}` per screen name (Web `localStorage`, Android
`cacheDir/flare_screen_cache`, iOS `Caches/flare_screen_cache`) and send the hash as the
internal join param `_layout_hash`. On join, auth, `authorize/2` and `mount/2` **always
run first**, then:

- hash matches and the screen is cached: **HIT**. The init envelope contains no
  `layout` and no `variables`, only `layout_cached: true`, `layout_hash`, fresh `state`
  and `dock`. The client renders its cached copy.
- otherwise: **MISS**. Full layout + variables + `layout_hash`; the client stores them.
- `use_cache false` screens never send a hash; clients invalidate their entry.

What is cached: **only** layout + the variables skeleton. Live `state` is **never**
cached; it is rebuilt by `mount/2` and sent on every join. If a client is told
"cached" but its local copy is missing, it drops the entry and **rejoins once without
the hash** (self-heal). Any storage failure is just a cache miss.

Consequences for you:

- No code is needed in screens for caching. **Never use `_layout_hash` as your own
  param key.**
- After editing a *cached* screen's JSON you must restart the server (or call
  `Flare.update_layout/2` / `Flare.Layout.invalidate/1`) so the **server** sees the new
  file. Clients then refetch by themselves because the hash changed.
- Editing only Elixir code never changes the hash.

### Hot layout updates

```elixir
Flare.update_layout(user_id, screen_name)
```

Always reads fresh from disk, refreshes ETS (and the hash) if the screen is cached, and
pushes a `"layout_update"` to that user's open channel. The client swaps the DivKit
view while preserving variable values.

### Manual invalidation

```elixir
Flare.Layout.invalidate(screen_name)
```

Deletes one ETS entry; the next join reads from disk and repopulates. If an unexpected
ETS miss ever happens, Flare logs an error, reads disk once and repopulates.

---

## Directives (Server → Client Instructions)

Directives are instructions from the server to the client, processed **in order, after**
state is applied, inside a `"patch"`. They keep control flow (navigation, alerts, token
storage) separate from data. All builders live in `Flare.Directives` (imported by
`use Flare.Screen`), take a socket and return a socket, so they pipe:

```elixir
socket
|> assign(:flare_auth_success, true)
|> store_login_token(token)
|> navigate("home")
|> haptic(:success)
```

| Function | Client effect |
|---|---|
| `navigate(socket, screen, params \\ %{})` | The **content** mount leaves its channel and joins `flare:<screen>` with `params`. Always targets content, even when sent from the dock. |
| `show_alert(socket, title, message, button \\ "OK")` | Native alert dialog (Web `alert()` ignores `button`). |
| `store_login_token(socket, token)` | Persists the token. Android/iOS rebuild the socket only if no token was stored before. |
| `clear_login_token(socket)` | Clears the token and returns to login (Web reload `/`, Android `finish()`, iOS dismiss). This is logout. |
| `haptic(socket, style \\ :success)` | `:success :warning :error :light :medium :heavy`. (The Web *directive* vibrates 50 ms regardless of style.) |
| `hide_dock(socket)` / `show_dock(socket)` | Runtime override of dock visibility. |

Directives added in `mount/2` are **not** sent. A directive-only reaction needs no
state change: a patch is pushed if there is a diff **or** directives.

---

## Authentication and Tokens

**Flare never issues tokens or creates identities.** Token issuance (`/auth/login`,
`/auth/register`, `/auth/guest`) is entirely the host application's job. Flare only
needs your `UserSocket.connect/3` to verify the token and `assign(socket, :user_id, id)`.
A join with a nil `user_id` is rejected with `authentication_required`.

### Reference implementation (Joken JWT)

**Token issue/verify (`Core.Accounts.AuthToken`):**

```elixir
config :my_app, jwt_secret: "CHANGE_ME_TO_A_LONG_RANDOM_SECRET"

def generate_token(user_id, max_age_seconds) do
  generate_and_sign(
    %{"sub" => user_id, "exp" => Joken.current_time() + max_age_seconds},
    signer()
  )
end

def verify_token(token) do
  case verify_and_validate(token, signer()) do
    {:ok, %{"sub" => user_id}} -> {:ok, user_id}
    {:error, reason}           -> {:error, reason}
  end
end
```

In production `runtime.exs` **requires** `JWT_SECRET` and `SECRET_KEY_BASE` (it raises if
missing), so the placeholder secret can never forge tokens.

**HTTP endpoints (`AuthController`), under `/auth/*`:**

```elixir
scope "/auth" do
  pipe_through :api
  post "/login",    AuthController, :login
  post "/register", AuthController, :register
  post "/guest",    AuthController, :guest
end
```

- `POST /auth/login {email,password}`: verifies against `Core.Accounts.User.authenticate/2`
  (which uses `Identity`), issues a 24h token (86 400 s).
- `POST /auth/register {email,password,first_name,last_name}`: creates `User` +
  `"password"` `Identity` in one transaction, issues a 24h token.
- `POST /auth/guest {}`: random id `"guest_" <> 16 hex chars`, **no database row**, 30-day
  token (2 592 000 s). Guests are first-class: `user_id` is just a string, and the
  `"guest_"` prefix is the only convention distinguishing them.
- Errors are `{"error": msg}`.

**Socket verification (`Http.UserSocket`):**

```elixir
defmodule MyApp.Http.UserSocket do
  use Phoenix.Socket
  channel "flare:*", Flare.Channel

  @impl true
  def connect(%{"token" => token}, socket, _connect_info) do
    case MyApp.Core.Accounts.AuthToken.verify_token(token) do
      {:ok, user_id} -> {:ok, assign(socket, :user_id, user_id)}
      {:error, reason} ->
        if expired_error?(reason),
          do: {:error, %{reason: "session_expired"}},
          else: {:error, %{reason: "invalid_token"}}
    end
  end

  # No token at all = hard reject (a token-less socket is NOT given a guest identity)
  def connect(_params, _socket, _connect_info),
    do: {:error, %{reason: "authentication_required"}}

  @impl true
  def id(_socket), do: nil
end
```

The clients treat `authentication_required`, `session_expired` and `invalid_token` join
errors as "go back to login".

### Security properties (know these)

- **Tokens are signed, not encrypted.** Anyone holding a token can read its payload.
  Never put secrets in it.
- **Tokens are not revocable.** A token stays valid until expiry even after logout;
  `clear_login_token/1` only removes it from the device. For revocation, add a denylist
  check in your own `UserSocket.connect/3`.
- Passwords are hashed with Pbkdf2.

### `Identity`: decoupling login method from profile

`User` (email, role, name) is separate from `Identity` (one row per linked login
method: `provider` = `"password"` today; `"google"`/`"apple"` can be added later with no
change to `User`). `unique_index(:identities, [:provider, :provider_uid])`.

---

## Authorization (`authorize/2` and Router Roles)

| Mechanism | Where declared | Priority | Use for |
|---|---|---|---|
| Screen's own `authorize/2` | Screen module | **Highest**: router `roles:` is skipped | Custom logic (feature flags, time of day, mixed rules) |
| Router `roles: [...]` | `flare_router.ex` | Used only if no custom `authorize/2` | Simple declarative role gating |
| Neither | | | Open to any authenticated user (guests included) |

Both run **before** `mount/2`; a rejection leaks nothing except
`{"reason": "unauthorized", "detail": ...}`.

Block guests:

```elixir
def authorize("guest_" <> _, _params), do: {:error, :guests_not_allowed}
def authorize(_user_id, _params), do: :ok
```

Share a rule across screens:

```elixir
defmodule MyApp.Guards do
  def require_admin(user_id, _params),
    do: if(MyApp.Core.Accounts.User.get_role(user_id) == "admin", do: :ok, else: {:error, :unauthorized})
end

defmodule MyApp.FlareApp.Screens.AdminOrders do
  use Flare.Screen
  screen_dir __DIR__
  defdelegate authorize(user_id, params), to: MyApp.Guards, as: :require_admin
  def mount(_params, socket), do: {:ok, socket}
end
```

---

## Dock and the Two-Mount Architecture

Flare's UI is always **two mounts**:

1. **content**: the active screen. Changed by `navigate/3`, the back button / swipe,
   deep links.
2. **dock**: one persistent navigation chrome. A **bottom bar** on compact screens, a
   **96-wide left sidebar** on wide screens. Joined once as the channel `flare:dock`
   when the socket opens, **never left** by navigation.

Each mount has its own channel, rendered view and pending-action set, so a tap in
flight on the dock never blocks a tap on content (and vice versa). Both mounts share
**one** DivKit variable store, which is why `local_dark_mode` toggled in content
instantly restyles the dock.

### Register the dock like any screen

```elixir
screen "dock", MyApp.FlareApp.Dock
```

If the dock fails to join (for example `"dock"` is not in the router), the dock stays
hidden on all three clients, even on `dock: true` screens, and is shown again if a later
rejoin succeeds. **Always register `screen "dock", ...`.**

### Per-screen visibility

```elixir
screen "home",       MyApp.Home,       dock: true     # show dock
screen "onboarding", MyApp.Onboarding, dock: false    # hide dock, content fills the screen
screen "other",      MyApp.Other                      # leave dock as-is
```

Runtime control:

- server: `show_dock(socket)` / `hide_dock(socket)`
- layout JSON: `flare://clienttask?task=show_dock` / `task=hide_dock`

While an error card or the connection-lost screen covers the app, clients hide the dock
temporarily and then restore **the value the current screen asked for** (a `dock: false`
screen stays hidden after recovery).

### Responsive layout (all three clients)

| Client | Wide breakpoint | Sets `local_wide_screen` |
|---|---|---|
| Web | `@media (min-width: 768px)` (`#flare-app` switches column -> row) | `window.matchMedia` |
| Android | `sw600dp` (`values-sw600dp/flare_bools.xml`, `layout-sw600dp/`) | from `R.bool.flare_wide_dock` |
| iOS | `horizontalSizeClass == .regular` | from the trait collection |

A dock layout binds `local_wide_screen` to switch between a 64-high horizontal bar and a
vertical sidebar (see `dock/layout/dock.json` in the template). The dock container is
painted `#ffffff` / `#1c1c2e` (light/dark) by the client so the sidebar fills the full
height.

### The template dock

```elixir
defmodule MyApp.FlareApp.Dock do
  use Flare.Screen
  screen_dir __DIR__
  use_cache true

  @impl true
  def mount(_params, socket),
    do: {:ok, assign(socket, flare_dock_visible: true, flare_active_tab: "home")}

  @impl true
  def handle_event("tab_tap", %{"tab" => tab}, socket) do
    socket |> assign(:flare_active_tab, tab) |> navigate(tab) |> then(&{:noreply, &1})
  end
end
```

`flare_active_tab` is a `global_key`, so every screen that declares it highlights the
same tab. A screen reached by other means should `assign(:flare_active_tab, "<tab>")`.

---

## Shared / Multi-User Screens (`topic/2` and Presence)

By default every viewer of screen `X` shares one broadcast topic `"broadcast:X"`. That
is right for a global banner, wrong for anything scoped to an instance (a chat room, a
shared document, a live queue). Override `topic/2` to scope broadcasts:

```elixir
@impl true
def topic(_user_id, params), do: "window:#{params["code"]}"
```

Viewers who joined with the same `code` share `"broadcast:window:AH7K2P"` (Flare always
prefixes custom topics with `"broadcast:"`); other codes are isolated.

### Broadcasting to the scoped topic

```elixir
Flare.broadcast_to_topic("window:#{code}", %{flare_count: new_count})
```

Every joined viewer of that instance gets a `"patch"`. This is how a "controller"
tapping +/- updates every "viewer" in real time.

### Presence

A screen that overrides `topic/2` is a *shared screen*, so Flare tracks presence for it
via `Flare.Presence`, but **only after authorization passed**. Default-topic screens are
never tracked (zero overhead). React in `handle_info/2`:

```elixir
def handle_info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
  topic = "broadcast:window:#{socket.assigns.flare_code}"
  online = topic |> Flare.Presence.list() |> map_size()
  {:noreply, assign(socket, :flare_online, online)}
end

def handle_info(_msg, socket), do: {:noreply, socket}
```

The topic passed to `Flare.Presence.list/1` must include the `"broadcast:"` prefix.

Join params reach `topic/2`, `authorize/2` and `mount/2`. On the Web the URL is
`/<screen>?code=ABC`; in the Android/iOS dev clients the typed URL path is the screen
and the query string is the params.

---

## Server-Initiated Pushes and Cross-Device Sync

`lib/flare.ex` exposes functions you can call from anywhere (a job, a webhook, IEx).

| Function | What it does |
|---|---|
| `Flare.push_to_user(user_id, screen, changes)` | `patch` to that user's open `screen`. Silent no-op if not connected. Not durable. |
| `Flare.push_directive_to_client(user_id, screen, type, payload \\ %{})` | Send one directive (e.g. `"show_alert"`) to that screen. |
| `Flare.update_layout(user_id, screen)` | Hot-reload the layout (see the cache section). |
| `Flare.broadcast_to_screen(screen, changes)` | Patch **every** viewer of the default topic. For data identical for 100% of viewers. |
| `Flare.broadcast_to_topic(topic, changes)` | Patch every viewer of a `topic/2`-scoped instance. |
| `Flare.sync_user_state(user_id, map)` | Update the user store and push to **all** of that user's open channels. |
| `Flare.sync_user_state(user_id, fun)` | Same, atomically: `fun.(current_data) -> changes` runs inside the user's store process (counters, accumulators). |
| `Flare.cross_device_update(socket, changes, target \\ :same_screen)` | Assign on this socket **and** push to this user's *other* connections. Returns the socket. |

`cross_device_update` targets:

- `:same_screen`: the same screen name on the user's other devices/tabs,
- `"screen"` or `["a","b"]`: specific named screens,
- `:auto`: every screen of this user that **declares the key in its own
  `state/<screen>.json`**; screens that do not declare it ignore the message.

It does **not** store anything; combine with `put_user_state` if you also want memory.

```elixir
def handle_event("increment", _payload, socket) do
  {:ok, counter} = CounterRecord.get_or_create_for_owner(socket.user_id)
  {:ok, updated} = CounterRecord.increment(counter)

  {:noreply,
   Flare.cross_device_update(socket, %{flare_count: updated.current_count}, :auto)}
end
```

Choose the narrowest option: one user + one screen -> `push_to_user`; same user's other
devices -> `cross_device_update` / `sync_user_state`; several users sharing one entity ->
`topic/2` + `broadcast_to_topic`; everyone on a screen -> `broadcast_to_screen`.

Do not split a read and a write of shared state yourself (two devices can race); use the
function form of `sync_user_state` or an atomic DB update.

---

## The Binary Protocol and `optimize`

```elixir
config :flare, optimize: true
```

With `optimize: false` (default) every message is a normal Phoenix JSON text frame
(and pretty-printed, handy for debugging). With `optimize: true`, `Flare.Serializer`
changes behavior **only** for `"init"` and `"layout_update"`, and only when the screen's
cache entry was pre-compressed at startup (`use_cache true` **and** `optimize: true`).
For those it sends a **binary WebSocket frame** with raw gzip bytes. That avoids the
~33% base64 tax of embedding compressed bytes in JSON.

A cache-hit `init` has no layout, so it goes out as a tiny **text** frame. Clients decode
both automatically. Never hand-write frames.

### Binary frame format (version 1)

```
[1 byte ] version        = 1
[4 bytes] header_len     big-endian uint32
[N bytes] header_json    compact JSON: join_ref, ref, topic, event, payload
                         (payload = screen, state, layout_hash, dock, ..., "encoding":"gzip")
[4 bytes] layout_len     big-endian uint32
[M bytes] layout_gz      gzip-compressed layout JSON
[4 bytes] vars_len       big-endian uint32
[P bytes] vars_gz        gzip-compressed variables JSON array
```

The header is uncompressed (tiny, and the client needs it first). Layout and variables
are compressed independently so clients can decompress them in parallel.

### When compression happens

Exactly once, at `warm_cache/1`, never per request. The compressed binaries live in ETS
and are written to the wire as-is on every join.

### Compatibility

- `use_cache false` screens are always sent as plain JSON text.
- Client -> server messages are never binary.
- A bad or version-mismatched binary frame is caught client-side (error message, no
  crash, no leaked partial data).

Leave `optimize` off while debugging if you want readable frames in devtools.

---

## Client Local Engine: Tasks, Plugins, Native Panes

Everything here runs **on the device**. Nothing requires a server round trip. The full
cross-platform contract is `Flare_Client_Local_Engine_Protocol.md`.

### Client tasks: `flare://clienttask`

Synchronous, fire-and-forget on-device actions. Built-in on all three clients:

| `task` | params |
|---|---|
| `open_browser` | `url` (http/https only) |
| `force_logout` | none |
| `haptic` | `style` |
| `show_alert` | `title`, `message`, `button` (Android/iOS) |
| `show_dock` / `hide_dock` | none |
| `retry_connection` | none |

```json
"action": { "log_id": "b", "url": "flare://clienttask?task=open_browser&url=@{encodeUri('https://example.com')}" }
```

An unknown task shows a short "Action unavailable" notice.

### Client plugins: `flare://clientplugin`

Async native capabilities (file pick, GPS, QR...) that always resolve to a result
envelope written to a DivKit dict variable:

```json
"action": {
  "log_id": "btn_pick",
  "url": "flare://clientplugin?plugin=file_pick&result_var=local_pick&on_success=picked&on_error=pick_failed&on_cancel=pick_cancelled&timeout_ms=30000&expect_fields=file_url,name",
  "payload": { "params": {}, "expect_fields": ["file_url", "name"] }
}
```

- `plugin` and `result_var` are required; `on_success` / `on_error` / `on_cancel` /
  `timeout_ms` (default 30 000) are optional.
- Result shape (frozen): `{"status": "ok|error|cancelled|unavailable", "data": {...}|null, "error": {"code","message"}|null}`.
- Error codes (frozen): `PERMISSION_DENIED, USER_CANCELLED, UNAVAILABLE, TIMEOUT, INVALID_INPUT, SESSION_EXPIRED, UNKNOWN`.
- `on_*` fire an ordinary `flare://action` carrying **only** `flare_action`. Plugin data
  is **not** sent to the server. To send it, bind it into a separate tap URL.
- **Cross-platform input rule:** put plugin params in URL query params (iOS ignores
  `payload`). Supply `expect_fields` in **both** the payload array (Android/Web) and the
  URL comma list (iOS).
- Declare `result_var` as a `dict` with a full-shape default and read it with
  `getStringFromDict(local_pick,'status')`.
- The engine enforces a timeout, crash isolation, exactly-once callbacks, and drops the
  result if the originating screen is gone.

### Native panes: `custom`

```json
{ "type": "custom", "custom_type": "placeholder_pane", "id": "p1",
  "height": {"type":"fixed","value":160}, "custom_props": {"title": "Hello"} }
```

Built-in: `placeholder_pane`. Keep `custom_props` flat and primitive (on Web they become
HTML attributes, so they arrive as strings). Exceptions inside a pane are caught so a
bad third-party pane cannot crash DivKit or the app.

### Exported variables

A variable declared `"exported": true` is mirrored one-way (read-only) into
`FlareExportedVariables` for native code outside DivKit (`get`, `subscribe`,
`unsubscribe`). Native code cannot write it; to change Flare state, fire a task, plugin
or server push.

### Writing your own extension

**Never put extensions inside the client SDK core.** Put them in the host app or the
builtin/community modules and register them explicitly at startup (later registration
overrides earlier with the same id, with a warning). Registration order: builtin ->
community -> app.

- **Android:** implement `FlareClientTask` / `FlareClientPlugin` / `FlareNativePaneProvider`;
  register in `app/.../dev/flareframework/app/FlareExtensions.java`.
- **iOS:** same protocols; register in `FlareApp/FlareExtensions.swift` (`registerAll()`).
- **Web:** plain objects with `id`; register in `src/app/flareclient-extensions.js`, then `npm run build`.

A feature that must work on all three clients has to be implemented three times, with
the same id, params and result shape.

---

## The Web Client

`flare-web-client/`, a small esbuild-bundled JS app.

```
src/app/app.js                    host app boot: login, registers extensions, starts FlareClient
src/app/login.js                  login / register / guest UI (edit freely)
src/app/flareclient-extensions.js registers tasks, plugins, panes
src/flareclient/flare-client.js   FlareClient (SDK core)
src/flareclient/...               engine, registries, layout cache, island, native panes
src/index.html                    page shell: #flare-app, #flare-root, #flare-dock, overlay
```

### Bootstrap (`index.html`)

```html
<script>
  window.__flare__ = {
    wsUrl: "/socket",
    token: null,
    entryScreen: "home",
    dockScreen: "dock"
  };
</script>
```

`dockScreen: null` disables the dock entirely.

### What it does

- Opens one Phoenix `Socket` with a custom `decode` that handles text frames and the
  `optimize: true` binary frames (native `DecompressionStream("gzip")`, no library).
- On socket open, joins the `dock` screen once and never leaves it.
- Creates DivKit's global variables controller **once**, shared by both mounts.
- `navigateTo(screen, params)` leaves the content channel and joins the new one while the
  **old screen stays visible** under a transparent, touch-blocking overlay; the new one
  is swapped in instantly when `init` arrives (no slide, no blank flash).
- Intercepts `toggle_dark_mode` entirely client-side (persisted to `localStorage` as
  `local_dark_mode`). Everything else goes through `flare://action`,
  `flare://clienttask` or `flare://clientplugin`.
- Keeps the URL bar in sync (`pushState` / `popstate`): `/` is the entry screen, and
  `/<screen>?k=v` becomes the join params.
- Shows the **ambient island** (a small neon spinner at the top-right edge) during
  loading, and a **transition overlay** with built-in `connection_lost_screen.json` and
  `screen_error_screen.json` fallbacks (rendered by DivKit itself).
- Persists the token in `localStorage` (`flare_token`).

### Pending-action locks (`local_flare_pending_<action>`)

The SDK's automatic double-tap guard. On `init` it scans the layout for every
`flare_action` name (JSON keys and `url` query strings) and registers a boolean
`local_flare_pending_<action>` for each. When an action fires it sets the variable to
`true` before the network call, and back to `false` on the server's ACK / patch.

### Building

```bash
cd flare-web-client
npm install
npm run build      # bundles src/app/app.js -> dist/assets, copies index.html + static/ to dist/
```

Phoenix serves `dist/` via `Plug.Static` (`from: Path.expand("../../../../flare-web-client/dist", __DIR__)`).

---

## The Android Client

`flare-android-client/`, a Gradle project with four modules:

| Module | Role |
|---|---|
| `:app` | Your host app: dev connect screen, login screen, `MainApplication` + `FlareExtensions` (registration) |
| `:flareclient` | The SDK core (`dev.flareframework.client`): don't put app code here |
| `:flareclient-extensions-builtin` | Official tasks and panes |
| `:flareclient-extensions-community` | Empty by default; third-party extensions |

Key SDK classes:

- **`FlareClientActivity`**: the runtime Activity: socket lifecycle, DivKit `Div2View`
  rendering, the content + dock mounts (each with its own channel and pending set),
  back-stack navigation (with the join params carried through), failure escalation,
  token storage (`SharedPreferences`), dark mode.
- **`PhoenixChannelClient`**: a hand-rolled Phoenix Channels v2 client on OkHttp (join /
  leave / push, backoff reconnect, heartbeat, presence).
- **`FlareDivActionHandler`**: routes `flare://action | clienttask | clientplugin`. URL
  query params are the primary path; legacy payload `@{...}` resolution uses a
  3-tier reflection fallback against DivKit's variable store.
- **`FlareMessageDecoder`**: decodes binary init / layout_update frames.
- **`FlareScreenCache`**, **`AmbientIslandView`**, **`TransitionOverlayView`**,
  plugin / task / native-pane engines and registries.

Android specifics: ignores DivKit `templates`; `layout_update` re-renders but does not
register new variables; emulator host is `10.0.2.2`; `usesCleartextTraffic="true"` is on
for dev (tighten for production). Layout: `values/flare_bools.xml` + `layout/` for phones,
`values-sw600dp/` + `layout-sw600dp/` for the sidebar dock.

Build with Android Studio or `./gradlew assembleDebug`. Point the dev client at your
running server.

---

## The iOS Client

`flare-ios-client/` mirrors the Web and Android clients: one content mount plus one dock
mount, same wire protocol, same `flare://` actions. Swift Package Manager + XcodeGen,
DivKit 32.52.0 (`divkit-ios`, exact version), iOS 14+.

```
FlareApp/                      host app: dev connect + login view controllers, FlareExtensions
FlareClient/Sources/           SDK: FlareClientViewController, Phoenix client, DivKit glue,
                               plugin / task / native-pane engines, cache, island, overlay
FlareClientExtensionsBuiltin/  built-in tasks and the placeholder pane
Package.swift / project.yml    SwiftPM manifest and XcodeGen project definition
```

Build (Mac with Xcode):

```bash
cd flare-ios-client
brew install xcodegen
xcodegen generate
# open FlareApp.xcodeproj and run on a simulator
```

Or let GitHub Actions do it: `.github/workflows/build-ios.yml` builds a simulator `.app`
and uploads it as the `FlareApp-simulator-build` artifact.

iOS specifics:

- **The action handler reads the URL only.** There is no `payload` support; plugin
  params and `expect_fields` come from the URL query (`expect_fields` is a comma list).
  Always write `flare_action` anyway.
- Back navigation: left-edge swipe. An empty back stack closes the Flare screen.
- The token is in `UserDefaults` (`flare_auth_token`); ATS allows arbitrary loads for
  HTTP dev servers (tighten for production). The simulator host is `localhost`.
- The Xcode project (`*.xcodeproj`) is generated from `project.yml` and git-ignored.

---

## The `flare` CLI

`flare-cli/` is a small Go tool (Cobra) that creates and maintains Flare workspaces from
GitHub tags of the monorepo (or a local checkout in "dev mode").

| Command | Purpose |
|---|---|
| `flare create <name>` | New workspace: `flare.yaml` manifest + your Phoenix app (server only). `--from <path>` uses a local checkout; `--version <tag>` pins a release. |
| `flare add web\|android\|ios` | Copy a full, editable client next to the server. `--package` (Android applicationId), `--bundle-id` (iOS prefix). |
| `flare run server\|web\|android\|ios` | Start Phoenix and build/launch a client. |
| `flare releases` | List available Flare versions (git tags). |
| `flare upgrade` | Upgrade the **server library only**; clients are never touched. |
| `flare client upgrade <target>` | Upgrade one client's SDK files with a **3-way merge**: your edits are kept, conflicts get markers. |
| `flare client divkit <version>` | Pin DivKit to one version in every added client. |
| `flare doctor` | Check the tools Flare needs (git, elixir, node, java, adb, Xcode...). |
| `flare version` | Print the CLI version. |

Workspace layout: `<root>/flare.yaml`, `<root>/<app>/` (Phoenix), and
`<root>/flare-<target>-client/`. Only SDK "core" folders (`flareclient`, builtin
extensions, ...) are merged on upgrade; your host-app code is yours.

---

## The Project Generator Script

`create_flare_project.py` is a dependency-free Python 3 script. Run it from the folder
that holds `flare/`, `flare-android-client/`, `flare-web-client/`, `flare_app_template/`,
`.gitignore` and `README.md`; it resolves paths relative to itself.

It asks for a project name (sanitized to snake_case; PascalCase derived) and a
destination folder (asks before overwriting an existing project), then:

1. Creates `<destination>/<project_name>/`.
2. **Copies verbatim** `flare/`, `flare-android-client/`, `flare-web-client/`,
   `.gitignore`, `README.md`, skipping build artifacts (`_build`, `deps`, `node_modules`,
   `.git`, `.elixir_ls`, `cover`, `.idea`, `.vscode`, `__pycache__`) and stale DB files.
3. **Generates your app** from `flare_app_template/`: renames every path and file name
   containing `flare_app_template`, and rewrites `FlareAppTemplate` / `flare_app_template`
   inside text files. Binary files are copied unchanged.

> To include iOS, add `"flare-ios-client"` to `STATIC_COPY_ITEMS` in the script.

### Why the folder layout is what it is

```
<project_name>/
├── flare/                  <- sibling: {:flare, path: "../flare"} in mix.exs
├── flare-android-client/
├── flare-web-client/       <- sibling: Path.expand("../../../../flare-web-client/dist", ...)
│                              in endpoint.ex and page_controller.ex
├── .gitignore
├── README.md
└── <project_name>/         <- your Phoenix app; run mix commands here
```

This sibling relationship is load-bearing. If you move folders, update `mix.exs` and
the two `Path.expand` calls.

### Clients ship unedited on purpose

The Android package name, iOS bundle id, app name and WebSocket URL are values a human
should set deliberately. (The CLI's `add` command does this for you.)

---

## Configuration Reference

```elixir
config :flare,
  # REQUIRED. Raises at join if unset (startup only logs a warning and skips cache warming).
  router: MyApp.FlareApp.FlareRouter,

  # Keys broadcast live to ALL of a user's open screens and auto-restored on join.
  global_keys: [:flare_active_tab],

  # {module, function, arity}: user_id -> role. Used by router `roles:`.
  role_resolver: {MyApp.Core.Accounts.User, :get_role, 1},

  # Flare's internal [FLARE INFO]/[FLARE DEBUG] logs. Errors are always logged.
  enable_logging: true,

  # Idle ms before a user's store process stops. Default 300_000 (5 min).
  user_state_timeout: 600_000,

  # gzip binary frames for init/layout_update. Default false.
  optimize: true,

  # One owner node per user store (multi-node). Default false.
  distributed: false
```

Wire the serializer into your `Endpoint`:

```elixir
socket "/socket", MyApp.Http.UserSocket,
  websocket: [
    compress: true,
    serializer: [{Flare.Serializer, "~> 2.0.0"}]
  ],
  longpoll: false
```

`flare/mix.exs` already lists `extra_applications: [:logger, :crypto]` (the layout hash
uses `:crypto`). There is no `auto_persist` option anymore. `config :flare, endpoint:` in
the template config is unused.

Template runtime config (`runtime.exs`): `FLARE_DISTRIBUTED`, `JWT_SECRET`,
`SECRET_KEY_BASE`, `PORT`, `PHX_HOST`, `PHX_SERVER`.

---

## Full API Reference

### `Flare` (`lib/flare.ex`)

| Function | Purpose |
|---|---|
| `push_to_user(user_id, screen, changes)` | Patch one user's open screen. |
| `push_directive_to_client(user_id, screen, type, payload \\ %{})` | Send one directive to that screen. |
| `update_layout(user_id, screen)` | Hot-reload layout from disk. |
| `broadcast_to_screen(screen, changes)` | Patch every viewer of the default topic. |
| `broadcast_to_topic(topic, changes)` | Patch every viewer of a `topic/2` topic. |
| `sync_user_state(user_id, map_or_fun)` | Update the store + push to all of the user's channels. |
| `cross_device_update(socket, changes, target \\ :same_screen)` | Assign + push to the user's other connections. Returns the socket. |

### `Flare.Screen` (`use Flare.Screen`)

| Callback / macro | Required? | Purpose |
|---|---|---|
| `screen_dir __DIR__` | **Yes**, directly under `use` | Where `layout/` and `state/` live. |
| `mount(params, socket)` | Yes | Initial setup, DB reads. |
| `handle_event(event, payload, socket)` | No | React to taps. |
| `handle_info(message, socket)` | No | React to process messages. Must return `{:noreply, socket}`. |
| `authorize(user_id, params)` | No (default `:ok`) | Access control before `mount/2`. |
| `topic(user_id, params)` | No (default `:default`) | Per-instance broadcast topic. |
| `use_cache true \| false` | No (default `true`) | ETS + client layout cache for this screen. |

### `Flare.Router`

```elixir
screen(name, module, opts \\ [])   # opts: roles: [...], dock: true | false
registered_screens()               # auto-generated; {name, module, opts} tuples (internal)
```

### `Flare.Socket` (imported)

```elixir
assign(socket, :key, value)                  # atom key
assign(socket, key1: v1, key2: v2)           # keyword list only
```

### `Flare.Directives` (imported)

```elixir
navigate(socket, screen, params \\ %{})
show_alert(socket, title, message, button \\ "OK")
store_login_token(socket, token)
clear_login_token(socket)
haptic(socket, style \\ :success)   # :success | :warning | :error | :light | :medium | :heavy
hide_dock(socket)
show_dock(socket)
```

### User state (imported from `Flare.UserStateStore`)

```elixir
put_user_state(socket, key, value)   put_user_state(socket, map)
get_user_state(socket_or_id, key, default \\ nil)
delete_user_state(socket_or_id, key_or_keys)
clear_user_state(socket_or_id)
user_state_keys(socket_or_id)
```

### `Flare.UserStateStore` (raw, takes `user_id`)

```elixir
update(user_id, values)  update_with(user_id, fun)  save(user_id, values)
get_all(user_id)  invalidate(user_id, keys)  stop(user_id)  owner_node(user_id)
```

### `Flare.Layout`

```elixir
init_cache()
warm_cache(registered_screens)
invalidate(screen_name)
declared_variable_names(screen_module, screen_name)
build_init_envelope(screen_module, screen_name, assigns, dock \\ nil, client_hash \\ nil)  # internal
build_patch_envelope(screen_name, diff)                                                   # internal
build_patch_with_directives_envelope(screen_name, diff, directives)                       # internal
build_layout_update_envelope(screen_module, screen_name)                                  # internal
```

### `Flare.Diff`

```elixir
compute(old_assigns, new_assigns)
empty?(diff)
split(diff, global_keys)
```

### `Flare.Presence`

Standard `Phoenix.Presence` API (`list/1`, `track/4`, ...), configured with
`otp_app: :flare, pubsub_server: Flare.PubSub`.

### Wire messages

| Event | Dir | Payload |
|---|---|---|
| `init` (full) | S->C | `{"screen","state":{ALL assigns},"layout_hash"?,"layout":{...},"variables":[...],"dock"?:bool}` |
| `init` (cache hit) | S->C | `{"screen","state":{ALL assigns},"layout_cached":true,"layout_hash","dock"?:bool}` |
| `patch` | S->C | `{"screen","state":{changed},"directives"?:[{"type","payload"}]}` |
| `layout_update` | S->C | `{"screen","layout","variables","layout_hash"?}` |
| `event` | C->S | `{"screen","type":"<flare_action>","payload":{...}}` |
| join errors | S->C | `authentication_required`, `unauthorized` (+detail), `mount_rejected` (+detail) |

Reserved: join param `_layout_hash`; envelope fields `layout_hash`, `layout_cached`,
`dock`, `directives`.

---

## Troubleshooting / FAQ

**"Missing config: config :flare, router: MyApp.FlareApp.FlareRouter"**: you have not set
`config :flare, router: ...`, or the module name is wrong.

**Every join fails with `"authentication_required"`, even after logging in**: your
`UserSocket.connect/3` is not calling `assign(socket, :user_id, user_id)` on the success
path.

**"Router has roles: restrictions but no role_resolver configured"**: add
`config :flare, role_resolver: {Module, :fun, 1}`. Flare fails closed on purpose.

**Join `unauthorized` although the role looks right**: `roles:` types must match exactly
(strings vs atoms), or a custom `authorize/2` is overriding the roles.

**A layout change is not showing**: the screen is `use_cache true` and the server still
holds the old file (and old hash, so clients get a cache HIT on the old layout). Set
`use_cache false` while iterating, restart the server, or call `Flare.update_layout/2` /
`Flare.Layout.invalidate/1`.

**A log line says "layout_cached but local copy missing"**: normal self-heal; the client
rejoins once without the hash. Not an error.

**`.ex` changes are not visible**: the template sets `code_reloader: false`. Restart.

**Web changes are not visible**: run `npm run build` in `flare-web-client/`.

**A list never appears (Web)**: the `flare_*` array/dict is not declared in
`state/*.json`. Undeclared arrays/objects are skipped.

**A value is gone after navigating away and back**: it was a plain `assign` (screen-local).
Use `put_user_state` + `get_user_state` in `mount/2`, or list the key in `global_keys`.

**`put_user_state` raises `ArgumentError`**: the key is not an atom starting with `flare_`,
or the value is `nil` (use `delete_user_state`).

**A value reset after Back although I called `put_user_state`**: the idle timeout
(`user_state_timeout`) cleared the store. It is only a cache. Use
`get_user_state(socket, :flare_x) || db_value` in `mount/2`.

**Screens with long lists feel slow**: the whole array is resent on every patch. Paginate
on the server (see [Repeating lists](#repeating-lists-item_builder)).

**`:auto` did not update another screen**: the key is not declared in *that* screen's
`state/*.json`.

**`local_dark_mode` (or another `local_` variable) resets on every navigation**: the client
must skip re-registering a `local_` variable that already exists. The shipped clients do;
a custom client must replicate it.

**A field will not clear**: you assigned `nil` or removed the key. Assign `""`, `0`,
`false`, `[]` or `%{}`.

**A tap does nothing / the button stays dim about 10 seconds**: the event payload was
malformed (server sent no reply) so the push timed out; or the same action was already in
flight.

**A tap in a list row carries empty params**: the loop variable was used in `payload`.
Put it in the action `url` with `encodeUri`.

**A plugin works on Android/Web but not iOS**: params or `expect_fields` were only in
`payload`. iOS needs the URL form.

**The dock never appears**: `screen "dock", ...` is missing from the router, so the dock join
failed and the client hid it.

**The dock is the wrong size on tablets / after resize**: the dock layout ignored
`local_wide_screen`, or used a fixed height in sidebar mode instead of `wrap_content`.

**Android shows "Error rendering screen"**: invalid DivKit JSON or enum (Android parses
strictly), or `templates` were used.

**Guests cannot open a screen**: check the screen's `authorize/2` for a
`"guest_" <> _` clause.

**Two channels for one screen name are open for one user**: shouldn't happen with normal
navigation. Flare actively leaves a duplicate JOINED/JOINING channel on the same topic before
a rejoin; that is a duplicate-subscription guard, not a feature.

**Directive in `mount/2` does nothing**: directives from `mount/2` are not sent. Send them from
`handle_event/3`, `handle_info/2`, or `Flare.push_directive_to_client/4`.

---

## Variable System Cheat Sheet

Flare uses a three-tier variable system. Understanding it is the key to understanding Flare.

### 1. `flare_`: server-owned

```elixir
socket |> assign(:flare_count, 5)
```

The server diffs these and patches only what changed. They are **screen-local by default**:
they live for the screen's lifetime. To remember one across navigation use
`put_user_state(socket, :flare_count, 5)` and `get_user_state(socket, :flare_count, 0)` in
`mount/2`. Keys in `global_keys` are auto-synced to all of a user's open screens and
auto-restored on join.

### 2. `local_`: client-owned, never synced

Exist only on the client. The server never sends, stores or diffs them. Use them for UI-only
state: text typed into an input before submission, tab selection, toggles. Declared in
`state/*.json`; the first declaration wins for the whole client session.

```json
{ "type": "input", "text_variable": "local_first_name" }
```

Pass the typed value to the server through the action URL, not through `payload`:

```json
"action": {
  "log_id": "btn_save",
  "url": "flare://action?flare_action=save_profile&first_name=@{encodeUri(local_first_name)}"
}
```

DivKit resolves `@{encodeUri(local_first_name)}` to the typed text before the SDK sees the URL.

### 3. `local_flare_pending_<action>`: SDK reserved, automatic

Created by the client SDK for every action found in your layout. When a button fires
`flare_action=increment`, the SDK sets `local_flare_pending_increment = true` immediately and
back to `false` when the server replies. Use it in layout JSON for instant feedback without
writing client code:

```json
"alpha": "@{local_flare_pending_increment ? 0.5 : 1.0}"
```

---