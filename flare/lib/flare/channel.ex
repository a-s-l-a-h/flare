# Location: flare/lib/flare/channel.ex

defmodule Flare.Channel do
  @moduledoc """
  The Phoenix Channel that handles every Flare WebSocket connection.

  Every screen maps to one channel topic: `"flare:<screen_name>"`.

  Wire it in your UserSocket:

      channel "flare:*", Flare.Channel

  ## Authentication contract

  Flare.Channel expects the host application's UserSocket to have already
  verified the client's token and assigned a non-nil user_id:

      assign(socket, :user_id, user_id)

  Flare never creates identities or issues tokens. That is the host
  application's responsibility. Both real users and guests must obtain
  a signed token from the host app (e.g. POST /auth/guest or POST /auth/login)
  BEFORE opening the WebSocket. If user_id is nil, the join is rejected.

  ## Authorization

  Screen-level access control runs after authentication, inside do_join.
  Priority order:
    1. Screen module defines authorize/2        → use it, skip router roles
    2. Router declares roles: [:admin, ...]     → enforce via role_resolver
    3. Neither                                  → open to all authenticated users

  All checks run server-side before mount, before state restore, before
  any layout bytes are sent. There is no client-side bypass.
  """

  use Phoenix.Channel

  # ---------------------------------------------------------------------------
  # join/3 — entry point for every WebSocket channel join
  # ---------------------------------------------------------------------------

  def join("flare:" <> screen_name, params, channel_socket) do
    user_id = channel_socket.assigns[:user_id]

    Flare.Logger.info(__MODULE__, "Joining screen: #{screen_name} | user: #{inspect(user_id)}")

    # ── Hard gate ─────────────────────────────────────────────────────────────
    # user_id MUST be set by the host app's UserSocket.connect/3.
    # Flare never issues tokens or creates identities.
    # If user_id is nil, the host app misconfigured UserSocket — reject loudly.
    # ─────────────────────────────────────────────────────────────────────────
    if is_nil(user_id) do
      Flare.Logger.error(
        __MODULE__,
        "Rejected join for screen '#{screen_name}' — user_id is nil. " <>
        "Your UserSocket.connect/3 must verify the token and assign :user_id. " <>
        "See Flare.Channel moduledoc for the authentication contract."
      )
      {:error, %{"reason" => "authentication_required"}}
    else
      do_join(screen_name, params, channel_socket, user_id)
    end
  end

  # ---------------------------------------------------------------------------
  # do_join — runs after user_id is confirmed non-nil
  # ---------------------------------------------------------------------------

  defp do_join(screen_name, params, channel_socket, user_id) do
    # ── LAYOUT HASH CACHE ──────────────────────────────────────────────────
    # The client may send its cached layout hash as the internal join param
    # "_layout_hash". We pop it OUT of params here and rebind `params`, so
    # topic/2, authorize/2 and mount/2 below never see this internal key.
    # client_hash is only used at the very end to build the init envelope.
    {client_hash, params} = Map.pop(params || %{}, "_layout_hash")

    # NOTE: no UserState process is started here anymore. The store is explicit:
    # it is created lazily on the first write (put_user_state / global_keys) and
    # reads (get_all) never create it. Users who store nothing cost no process.

    # Subscribe to PubSub topics for this user and screen.
    Phoenix.PubSub.subscribe(Flare.PubSub, "user:#{user_id}")
    Phoenix.PubSub.subscribe(Flare.PubSub, "screen:#{user_id}:#{screen_name}")

    router = Application.get_env(:flare, :router) ||
      raise "Missing config: config :flare, router: MyApp.FlareRouter"

    screen_module = router.screen_for!(screen_name)

    # Resolve and subscribe to this screen's broadcast topic.
    # Screens that don't override topic/2 fall back to the old
    # hardcoded "broadcast:#{screen_name}" bucket — fully backward
    # compatible. Screens that do override it (e.g. for per-instance
    # scoping like "window:AH7K2P") get their own dedicated topic.
    broadcast_topic =
      case screen_module.topic(user_id, params) do
        :default -> "broadcast:#{screen_name}"
        custom -> "broadcast:#{custom}"
      end

    Phoenix.PubSub.subscribe(Flare.PubSub, broadcast_topic)

    # ── Authorization gate ─────────────────────────────────────────────────────
    # Runs BEFORE mount, BEFORE state restore, BEFORE any layout is sent.
    # Rejected users receive only {"reason":"unauthorized"} — nothing else.
    #
    # Priority:
    #   1. Screen module has custom authorize/2 → call it, ignore router roles
    #   2. Router declares roles: [...]         → check via role_resolver config
    #   3. No restriction                       → :ok, open to all
    # ─────────────────────────────────────────────────────────────────────────
    case check_authorization(screen_module, screen_name, user_id, params, router) do
          :ok ->
            do_mount(screen_name, params, channel_socket, user_id, screen_module, router, client_hash)

          {:error, reason} ->
        Flare.Logger.error(
          __MODULE__,
          "Unauthorized join rejected | screen: #{screen_name} | user: #{user_id} | reason: #{inspect(reason)}"
        )
        {:error, %{"reason" => "unauthorized", "detail" => inspect(reason)}}
    end
  end

  # ---------------------------------------------------------------------------
  # do_mount — runs only after authorization passes
  # ---------------------------------------------------------------------------

  defp do_mount(screen_name, params, channel_socket, user_id, screen_module, router, client_hash) do
        # Restore this user's own runtime state from their UserState GenServer.
        # This is completely separate from the ETS layout cache.
        # User state is never shared between users, never stored in ETS.
        declared_names = Flare.Layout.declared_variable_names(screen_module, screen_name)
global_keys    = Application.get_env(:flare, :global_keys, [])

saved_assigns =
  user_id
  |> Flare.UserStateStore.get_all()
  |> Map.take(declared_names ++ global_keys)
        Flare.Logger.info(__MODULE__, "Restored assigns for #{user_id}: #{inspect(Map.keys(saved_assigns))}")

        # ── Shared screen presence ───────────────────────────────────────────────
        # Only screens that override topic/2 are "shared screens" — many users
        # on the same logical instance (e.g. "window:AH7K2P"). Screens using the
        # default topic never asked to share an instance, so no presence tracking
        # happens for them — zero extra overhead, nothing exposed.
        #
        # Runs ONLY after authorization has passed (we are inside do_mount).
        # Tracking before authorization would leak a rejected user's user_id into
        # the presence list of a screen they were never allowed to join.
        case screen_module.topic(user_id, params) do
          :default ->
            :ok

          custom ->
            shared_topic = "broadcast:#{custom}"
            Flare.Presence.track(self(), shared_topic, user_id, %{})
        end

        flare_socket = %Flare.Socket{
      user_id:       user_id,
      screen_module: screen_module,
      screen_name:   screen_name,
      assigns:       saved_assigns,
      directives:    []
    }

    case Flare.Lifecycle.mount(screen_module, params, flare_socket) do
          {:ok, mounted_socket} ->
            # nil means "screen declared no scaffold: option" — client leaves regions untouched.
            # [] means "this screen explicitly wants every scaffold region hidden".
            scaffold = get_router_scaffold(router, screen_name)
            # client_hash lets Flare.Layout answer with a tiny "layout_cached" envelope
            # when the client already holds this exact layout version.
            envelope = Flare.Layout.build_init_envelope(screen_module, screen_name, mounted_socket.assigns, scaffold, client_hash)
        new_channel_socket = assign(channel_socket, :flare_socket, mounted_socket)
        send(self(), {:push_init, envelope})
        {:ok, new_channel_socket}

      {:error, reason} ->
        Flare.Logger.error(__MODULE__, "mount/2 rejected join for screen #{screen_name}", reason)
        {:error, %{"reason" => "mount_rejected", "detail" => inspect(reason)}}
    end
  end

  # ---------------------------------------------------------------------------
  # Authorization helpers
  # ---------------------------------------------------------------------------

  # Checks authorization using priority order:
  # 1. Screen module has custom authorize/2 → use it exclusively
  # 2. Router has roles: [...] for this screen → check via resolver
  # 3. No restriction → :ok
  defp check_authorization(screen_module, screen_name, user_id, params, router) do
    cond do
      custom_authorize?(screen_module) ->
        # Screen wrote its own authorize/2 — use it, skip router roles entirely.
        Flare.Logger.debug(__MODULE__, "Using custom authorize/2 for #{screen_name}")
        screen_module.authorize(user_id, params)

      has_router_roles?(router, screen_name) ->
        # Router declared roles: [...] — check via the configured role_resolver.
        router_roles = get_router_roles(router, screen_name)
        Flare.Logger.debug(__MODULE__, "Checking router roles #{inspect(router_roles)} for #{screen_name}")
        check_roles(user_id, router_roles)

      true ->
        # No restriction anywhere — open to all authenticated users.
        :ok
    end
  end

  # Returns true ONLY if the screen module explicitly defined authorize/2.
  # The __has_custom_authorize__/0 sentinel is set at compile time by
  # Flare.Screen's @before_compile hook — it returns false for the default
  # no-op and true only when the developer wrote their own authorize/2.
  defp custom_authorize?(screen_module) do
    function_exported?(screen_module, :__has_custom_authorize__, 0) and
      screen_module.__has_custom_authorize__()
  end

  # Returns true if the router registered roles: [...] for this screen.
  # Separated from get_router_roles so cond conditions stay simple booleans.
  defp has_router_roles?(router, screen_name) do
    get_router_roles(router, screen_name) != []
  end

  # Returns the roles: list for a screen, or [] if none declared.
  defp get_router_roles(router, screen_name) do
    Enum.find_value(router.registered_screens(), [], fn
      {^screen_name, _module, opts} -> Keyword.get(opts, :roles, [])
      _                             -> nil
    end)
  end

  # Returns the scaffold: list for a screen (persistent regions this screen wants
      # visible — e.g. [:bottom_bar, :top_bar]), or nil if the screen didn't declare one.
      # nil is intentionally distinct from [] — nil tells the client "don't touch scaffold
      # visibility, leave whatever it currently has"; [] tells it "hide every scaffold region".
      defp get_router_scaffold(router, screen_name) do
        Enum.find_value(router.registered_screens(), nil, fn
          {^screen_name, _module, opts} -> Keyword.get(opts, :scaffold, nil)
          _                             -> nil
        end)
      end

  # Calls the configured role_resolver to get the user's role,
  # then checks if it's in the allowed list.
  #
  # Configure in config/config.exs:
  #   config :flare, role_resolver: {MyApp.Accounts, :get_role, 1}
  #
  # The resolver receives user_id and must return an atom or nil.
  defp check_roles(user_id, allowed_roles) do
    case Application.get_env(:flare, :role_resolver) do
      {mod, fun, _arity} ->
        user_role = apply(mod, fun, [user_id])

        if user_role in allowed_roles do
          :ok
        else
          Flare.Logger.info(
            __MODULE__,
            "Role check failed | user: #{user_id} | role: #{inspect(user_role)} | allowed: #{inspect(allowed_roles)}"
          )
          {:error, :unauthorized}
        end

      nil ->
        # roles: declared in router but no resolver configured.
        # Fail closed — deny access and tell the developer what to fix.
        Flare.Logger.error(
          __MODULE__,
          "Router has roles: restrictions but no role_resolver configured. " <>
          "Add to config/config.exs: config :flare, role_resolver: {MyApp.Accounts, :get_role, 1}"
        )
        {:error, :role_resolver_not_configured}
    end
  end

  # ---------------------------------------------------------------------------
  # handle_in — incoming client events
  # ---------------------------------------------------------------------------

  def handle_in("event", %{"screen" => _screen, "type" => type, "payload" => payload}, channel_socket) do
    flare_socket = channel_socket.assigns.flare_socket
    old_assigns  = flare_socket.assigns

    flare_socket = %{flare_socket | directives: []}

    case Flare.Lifecycle.handle_event(flare_socket.screen_module, type, payload, flare_socket) do
      {:noreply, new_flare_socket} ->
        diff       = Flare.Diff.compute(old_assigns, new_flare_socket.assigns)
        directives = new_flare_socket.directives

        channel_socket = push_diff_and_directives(channel_socket, diff, directives)

        # :ok reply tells the client push().receive("ok") to fire.
        {:reply, :ok, assign(channel_socket, :flare_socket, new_flare_socket)}

      {:error, reason} ->
        Flare.Logger.error(__MODULE__, "handle_event returned error for #{type}", reason)
        {:reply, {:error, %{"reason" => inspect(reason)}}, channel_socket}
    end
  end

  # Malformed event — log and ignore rather than crash
  def handle_in("event", bad_payload, channel_socket) do
    Flare.Logger.error(__MODULE__, "Malformed event payload", bad_payload)
    {:noreply, channel_socket}
  end

  def handle_in(unknown, _payload, channel_socket) do
    Flare.Logger.error(__MODULE__, "Unknown message type: #{unknown}")
    {:noreply, channel_socket}
  end

  # ---------------------------------------------------------------------------
  # handle_info — PubSub messages and internal messages
  # ---------------------------------------------------------------------------

  # Push INIT after join returns (client is now subscribed).
  def handle_info({:push_init, envelope}, socket) do
    push(socket, "init", envelope)
    {:noreply, socket}
  end

  # Global state from UserState PubSub (another screen changed a shared key)
  # — this is the EXISTING global_keys mechanism. Untouched.
  def handle_info({:state_update, global_diff}, channel_socket) do
    Flare.Logger.info(__MODULE__, "Global state update received")
    flare_socket = channel_socket.assigns.flare_socket

    new_assigns      = Map.merge(flare_socket.assigns, global_diff)
    new_flare_socket = %{flare_socket | assigns: new_assigns}

    envelope = Flare.Layout.build_patch_envelope(flare_socket.screen_name, global_diff)
    push(channel_socket, "patch", envelope)

    {:noreply, assign(channel_socket, :flare_socket, new_flare_socket)}
  end

  # Auto-scoped sync from Flare.cross_device_update/3 with target: :auto.
  # NEW clause, separate message tag from {:state_update, ...} above — does
  # not affect global_keys behavior at all. Only applies keys THIS screen
  # actually declares in its own state/<screen>.json; a screen that never
  # declared the incoming key(s) drops the message with no patch sent.
  def handle_info({:flare_auto_sync, changes}, channel_socket) do
    flare_socket = channel_socket.assigns.flare_socket

    declared_keys =
      Flare.Layout.declared_variable_names(flare_socket.screen_module, flare_socket.screen_name)

    relevant_diff = Map.take(changes, declared_keys)

    if Flare.Diff.empty?(relevant_diff) do
      {:noreply, channel_socket}
    else
      Flare.Logger.info(__MODULE__, "Auto-sync applied (declared keys matched)")

      new_assigns      = Map.merge(flare_socket.assigns, relevant_diff)
      new_flare_socket = %{flare_socket | assigns: new_assigns}

      envelope = Flare.Layout.build_patch_envelope(flare_socket.screen_name, relevant_diff)
      push(channel_socket, "patch", envelope)

      {:noreply, assign(channel_socket, :flare_socket, new_flare_socket)}
    end
  end

  # Direct state push from Flare.push_to_user/3
  def handle_info({:flare_push, state_changes}, channel_socket) do
    Flare.Logger.info(__MODULE__, "Direct push received")
    flare_socket = channel_socket.assigns.flare_socket
    old_assigns  = flare_socket.assigns

    new_assigns      = Map.merge(old_assigns, state_changes)
    new_flare_socket = %{flare_socket | assigns: new_assigns}
    diff             = Flare.Diff.compute(old_assigns, new_assigns)

    unless Flare.Diff.empty?(diff) do
      envelope = Flare.Layout.build_patch_envelope(flare_socket.screen_name, diff)
      push(channel_socket, "patch", envelope)
    end

    {:noreply, assign(channel_socket, :flare_socket, new_flare_socket)}
  end

  # Direct directive push from Flare.push_directive_to_client/4
  def handle_info({:flare_directive, directive}, channel_socket) do
    Flare.Logger.info(__MODULE__, "Direct directive received: #{directive["type"]}")
    flare_socket = channel_socket.assigns.flare_socket

    envelope = Flare.Layout.build_patch_with_directives_envelope(flare_socket.screen_name, %{}, [directive])
    push(channel_socket, "patch", envelope)

    {:noreply, channel_socket}
  end

  # Layout update from Flare.update_layout/2
  def handle_info({:flare_layout_update}, channel_socket) do
    Flare.Logger.info(__MODULE__, "Layout update received")
    flare_socket = channel_socket.assigns.flare_socket

    envelope = Flare.Layout.build_layout_update_envelope(flare_socket.screen_module, flare_socket.screen_name)
    push(channel_socket, "layout_update", envelope)

    {:noreply, channel_socket}
  end

  # Broadcast to all users on this screen from Flare.broadcast_to_screen/2
  def handle_info({:flare_broadcast, state_changes}, channel_socket) do
    Flare.Logger.info(__MODULE__, "Screen broadcast received")
    flare_socket = channel_socket.assigns.flare_socket
    old_assigns  = flare_socket.assigns

    new_assigns      = Map.merge(old_assigns, state_changes)
    new_flare_socket = %{flare_socket | assigns: new_assigns}
    diff             = Flare.Diff.compute(old_assigns, new_assigns)

    unless Flare.Diff.empty?(diff) do
      envelope = Flare.Layout.build_patch_envelope(flare_socket.screen_name, diff)
      push(channel_socket, "patch", envelope)
    end

    {:noreply, assign(channel_socket, :flare_socket, new_flare_socket)}
  end

  # Process messages and timers — routes to developer's handle_info/2
  def handle_info(message, channel_socket) do
    flare_socket = channel_socket.assigns.flare_socket
    old_assigns  = flare_socket.assigns

    flare_socket = %{flare_socket | directives: []}

    {:noreply, new_flare_socket} =
      Flare.Lifecycle.handle_info(flare_socket.screen_module, message, flare_socket)

    diff       = Flare.Diff.compute(old_assigns, new_flare_socket.assigns)
    directives = new_flare_socket.directives

    channel_socket = push_diff_and_directives(channel_socket, diff, directives)

    {:noreply, assign(channel_socket, :flare_socket, new_flare_socket)}
  end

  # ---------------------------------------------------------------------------
  # terminate — save state on every disconnect
  # ---------------------------------------------------------------------------

    def terminate(reason, channel_socket) do
    Flare.Logger.info(__MODULE__, "Channel terminating: #{inspect(reason)}")

    # Explicit mode (default): only global_keys are flushed here, because a global
    # key assigned in mount/2 is never diffed. Everything else dies with the
    # screen unless it was stored with put_user_state.
    # auto_persist: true restores the old "save everything" behaviour.
    case channel_socket.assigns do
      %{flare_socket: %{user_id: user_id, assigns: assigns}} when not is_nil(user_id) ->
        to_save =
          if auto_persist?() do
            assigns
          else
            Map.take(assigns, Application.get_env(:flare, :global_keys, []))
          end

        # UserState.save/2 ignores an empty map, so we never start a process
        # just to store nothing.
        Flare.UserStateStore.save(user_id, to_save)

      _ ->
        :ok
    end

    :ok
  end

  # ---------------------------------------------------------------------------
  # push_diff_and_directives — private
  # ---------------------------------------------------------------------------
    # config :flare, auto_persist: true => old behaviour (cache every flare_ assign).
  # Default false => only put_user_state/2,3 and global_keys reach the store.
  defp auto_persist?, do: Application.get_env(:flare, :auto_persist, false)

  defp push_diff_and_directives(channel_socket, diff, directives) do
    flare_socket = channel_socket.assigns.flare_socket
    screen_name  = flare_socket.screen_name
    global_keys  = Application.get_env(:flare, :global_keys, [])

    {global_diff, screen_diff} = Flare.Diff.split(diff, global_keys)

    updated_channel_socket =
      unless Flare.Diff.empty?(global_diff) do
        Flare.UserStateStore.update(flare_socket.user_id, global_diff)
        updated_assigns      = Map.merge(flare_socket.assigns, global_diff)
        updated_flare_socket = %{flare_socket | assigns: updated_assigns}
        assign(channel_socket, :flare_socket, updated_flare_socket)
      else
        channel_socket
      end

    # Screen-local changes are NOT cached unless the developer asked for it
    # (put_user_state) or enabled config :flare, auto_persist: true.
    if auto_persist?() and not Flare.Diff.empty?(screen_diff) do
      Flare.UserStateStore.save(flare_socket.user_id, screen_diff)
    end

    has_diff       = not Flare.Diff.empty?(screen_diff)
    has_directives = length(directives) > 0

    if has_diff or has_directives do
      envelope = Flare.Layout.build_patch_with_directives_envelope(screen_name, screen_diff, directives)
      push(updated_channel_socket, "patch", envelope)
    end

    updated_channel_socket
  end
end
