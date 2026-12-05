# Location: flare/lib/flare/user_state_store.ex

defmodule Flare.UserStateStore do
  @moduledoc """
  Per-user in-memory STORE of `flare_*` values. One module that is both:

    1. the screen-facing API (`put_user_state/2,3`, `get_user_state/2,3`, ...),
       imported into every screen by `use Flare.Screen`
    2. the engine (a GenServer per user, owner-node routing for clusters)

  It is a CACHE, never the source of truth: anything that must survive or be
  shared across devices lives in the host app's database and is re-read in
  `mount/2`.

  ## Explicit by design

  Plain `assign/3` is screen-local and dies with the screen. A value reaches
  this store only when:

    * the screen calls `put_user_state/2,3`, or
    * the key is listed in `config :flare, global_keys: [...]`
      (those keys are also broadcast live to all of the user's open screens).

  On join, Flare restores ONLY `global_keys` into `socket.assigns`. Anything
  else you stored with `put_user_state` is read back explicitly in `mount/2`:

      def mount(_params, socket) do
        user = Accounts.get_user!(socket.user_id)            # DB = fresh truth
        tab  = get_user_state(socket, :flare_tab, "overview") # cache = nav memory
        {:ok, assign(socket, flare_username: user.name, flare_tab: tab)}
      end

  ## Rules for put_user_state (the contract between server and UI)

    * keys must be atoms starting with `flare_`
    * values must be JSON-encodable (no Ecto structs, no tuples) and never nil
      (use `delete_user_state/2` to remove)
    * after `put_user_state`, a plain `assign` of the same key does NOT update
      the stored copy; call `put_user_state` again

  ## Distribution (off by default)

  `config :flare, distributed: true`: each user's store lives on ONE "owner"
  node (rendezvous hash over nodes registered in `:pg`). Other nodes reach it
  with one `:erpc` call. The store may be lost when the owner changes or a node
  crashes; the next `mount/2` reloads from the DB.

  ## Idle timeout

  The per-user process is created lazily on the first write and stops after
  `user_state_timeout` ms (default 5 min) of inactivity.

  ## Security model: tokens are signed, not revocable

  Flare does not issue tokens; the host app's `UserSocket.connect/3` verifies
  them. Tokens are signed (not encrypted) and cannot be revoked before expiry.
  """

  # :transient => restart only on crashes, NOT on :normal exits.
  use GenServer, restart: :transient

  alias Flare.Socket

  @default_timeout 300_000
  # Must be larger than the inner 5s GenServer.call timeout.
  @remote_timeout 6_000
  @pg_scope :flare_pg
  @pg_group :user_state_nodes

  # ===========================================================================
  # 1. SCREEN API; imported by `use Flare.Screen`
  #
  # Pass the socket inside a screen. Everything except put_user_state also
  # accepts a plain user_id string, so `socket` vs `socket.user_id` can never
  # be a mistake. put_user_state needs the socket because it assigns onto it.
  # ===========================================================================

  @doc """
  Assigns the value on the socket AND stores it. Returns the socket.

  Needs the socket (it assigns). Outside a screen (no socket) use
  `Flare.sync_user_state/2` instead.
  """
  def put_user_state(socket, key, value) when is_atom(key),
    do: put_user_state(socket, %{key => value})

  def put_user_state(%Socket{} = socket, changes) when is_map(changes) do
    validate!(changes)
    save(socket.user_id, changes)
    # Keyword list of {atom, value}, as Flare.Socket.assign/2 requires.
    Socket.assign(socket, Map.to_list(changes))
  end

  def put_user_state(user_id, _changes) when is_binary(user_id) do
    raise ArgumentError,
          "put_user_state needs the socket (it also assigns the value). " <>
            "Pass `socket`, not a user_id. Outside a screen use " <>
            "Flare.sync_user_state(user_id, %{...})."
  end

  @doc "Reads one stored value (or `default`). Accepts a socket or user_id. Never starts a process."
  def get_user_state(socket_or_id, key, default \\ nil) when is_atom(key) do
    validate_key!(key)
    socket_or_id |> uid() |> get_all() |> Map.get(key, default)
  end

  @doc "Removes one key or a list of keys. Accepts a socket or user_id. Returns what you passed in."
  def delete_user_state(socket_or_id, keys) do
    keys = List.wrap(keys)
    Enum.each(keys, &validate_key!/1)
    invalidate(uid(socket_or_id), keys)
    socket_or_id
  end

  @doc "Wipes this user's whole store (e.g. on logout). Accepts a socket or user_id. Returns what you passed in."
  def clear_user_state(socket_or_id) do
    stop(uid(socket_or_id))
    socket_or_id
  end

  @doc "Lists the keys currently stored for this user. Accepts a socket or user_id."
  def user_state_keys(socket_or_id),
    do: socket_or_id |> uid() |> get_all() |> Map.keys()

  defp uid(%Socket{user_id: id}), do: id
  defp uid(id) when is_binary(id), do: id

  defp validate!(changes) do
    Enum.each(changes, fn {key, value} ->
      validate_key!(key)

      if is_nil(value) do
        raise ArgumentError,
              "put_user_state: #{inspect(key)} is nil. Use delete_user_state/2 to remove a key."
      end
    end)
  end

  defp validate_key!(key) when is_atom(key) do
    unless String.starts_with?(Atom.to_string(key), "flare_") do
      raise ArgumentError,
            "user state keys must start with \"flare_\", got #{inspect(key)}"
    end
  end

  defp validate_key!(key),
    do: raise(ArgumentError, "user state keys must be atoms, got #{inspect(key)}")

  # ===========================================================================
  # 2. RAW API (takes a user_id); used by Flare.Channel and Flare
  #    Each function routes to the owner node.
  # ===========================================================================

  @doc false
  def ensure_started(nil), do: :ok
  def ensure_started(user_id), do: route(user_id, :local_ensure_started, [user_id], :ok)

  @doc """
  Merges values into the store and broadcasts the change to this user's open
  screens. Returns the diff map. Used for `global_keys`.
  """
  def update(nil, _values), do: %{}
  def update(user_id, new_values),
    do: route(user_id, :local_call, [user_id, {:update, new_values}, %{}], %{})

  @doc """
  Like `update/2` but computes the changes from the current data inside the
  GenServer (atomic for counters). `fun` must be fast and side-effect free.
  During a rolling deploy with mixed code versions prefer `update/2`.
  """
  def update_with(nil, _fun), do: %{}
  def update_with(user_id, fun) when is_function(fun, 1),
    do: route(user_id, :local_call, [user_id, {:update_fn, fun}, %{}], %{})

  @doc "Removes keys (synchronous). Does NOT start a process if the user has none."
  def invalidate(nil, _keys), do: :ok
  def invalidate(user_id, keys), do: route(user_id, :local_invalidate, [user_id, keys], :ok)

  @doc "Stops the user's process, wiping everything."
  def stop(nil), do: :ok
  def stop(user_id), do: route(user_id, :local_stop, [user_id], :ok)

  @doc "Returns the whole stored map. Never starts a process; %{} if none."
  def get_all(nil), do: %{}
  def get_all(user_id), do: route(user_id, :local_get_all, [user_id], %{})

  @doc """
  Saves values without broadcasting. Synchronous on purpose (NOT a cast):
  per-sender ordering is preserved. An empty map is a no-op so we never start a
  process just to store nothing.
  """
  def save(nil, _values), do: :ok
  def save(_user_id, values) when values == %{}, do: :ok
  def save(user_id, values),
    do: route(user_id, :local_call, [user_id, {:save, values}, :ok], :ok)

  # ===========================================================================
  # 3. OWNERSHIP + ROUTING (cluster support)
  # ===========================================================================

  @doc "Which node owns this user's store. Same answer on every node."
  def owner_node(user_id) do
    if distributed?() do
      case active_nodes() do
        [only] -> only
        nodes -> Enum.max_by(nodes, fn n -> :erlang.phash2({n, user_id}) end)
      end
    else
      node()
    end
  end

  @doc "Stops every local store this node no longer owns (called by the Janitor)."
  def stop_not_owned_local do
    Registry.select(Flare.Registry, [{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.each(fn {user_id, pid} ->
      if owner_node(user_id) != node(), do: safe_stop(pid)
    end)

    :ok
  end

  @doc false
  def pg_scope, do: @pg_scope
  @doc false
  def pg_group, do: @pg_group

  defp distributed?, do: Application.get_env(:flare, :distributed, false)

  # Sorted so every node evaluates the same list (deterministic tie-break).
  defp active_nodes do
    case :pg.get_members(@pg_scope, @pg_group) do
      [] -> [node()]
      pids -> pids |> Enum.map(&node/1) |> Enum.uniq() |> Enum.sort()
    end
  end

  # Run locally if we are the owner, else one :erpc hop. A failed remote call
  # (node down, timeout) degrades to `default`; it is only a cache.
  # Timeouts are never retried.
  defp route(user_id, fun, args, default) do
    owner = owner_node(user_id)

    if owner == node() do
      apply(__MODULE__, fun, args)
    else
      try do
        :erpc.call(owner, __MODULE__, fun, args, @remote_timeout)
      catch
        kind, reason ->
          Flare.Logger.error(
            __MODULE__,
            "remote #{fun} on #{owner} failed (#{kind}); using default",
            reason
          )

          default
      end
    end
  end

  # ===========================================================================
  # 4. local_* functions: always run ON THE OWNER NODE (public only for :erpc)
  # ===========================================================================

  @doc false
  def local_ensure_started(user_id) do
    case DynamicSupervisor.start_child(Flare.UserSupervisor, {__MODULE__, user_id}) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      err ->
        Flare.Logger.error(__MODULE__, "Failed to start UserStateStore for #{user_id}", err)
        :ok
    end
  end

  # WRITE path: if the process doesn't exist (never created or idle-expired),
  # create it and retry ONCE. `:noproc` means the message was never delivered,
  # so retrying is safe even for update_with closures.
  @doc false
  def local_call(user_id, msg, default) do
    case safe_call(user_id, msg) do
      {:ok, reply} ->
        reply

      {:error, :noproc} ->
        local_ensure_started(user_id)

        case safe_call(user_id, msg) do
          {:ok, reply} -> reply
          {:error, _} -> default
        end

      {:error, _} ->
        default
    end
  end

  # READ path: never creates a process. No process => nothing stored => %{}.
  @doc false
  def local_get_all(user_id) do
    case Registry.lookup(Flare.Registry, user_id) do
      [{pid, _}] -> call_pid(pid, :get_all, %{})
      [] -> %{}
    end
  end

  # DELETE path: never creates a process either (nothing to delete).
  @doc false
  def local_invalidate(user_id, keys) do
    case Registry.lookup(Flare.Registry, user_id) do
      [{pid, _}] -> call_pid(pid, {:invalidate, keys}, :ok)
      [] -> :ok
    end
  end

  @doc false
  def local_stop(user_id) do
    case Registry.lookup(Flare.Registry, user_id) do
      [{pid, _}] -> safe_stop(pid)
      [] -> :ok
    end
  end

  defp call_pid(pid, msg, default) do
    GenServer.call(pid, msg)
  catch
    :exit, _ -> default
  end

  defp safe_call(user_id, msg) do
    {:ok, GenServer.call(via(user_id), msg)}
  catch
    :exit, {:noproc, _} -> {:error, :noproc}
    :exit, {:normal, _} -> {:error, :noproc}
    :exit, {:shutdown, _} -> {:error, :noproc}
    :exit, reason ->
      Flare.Logger.error(__MODULE__, "call to UserStateStore #{user_id} failed", reason)
      {:error, :failed}
  end

  defp safe_stop(pid) do
    GenServer.stop(pid, :normal, 2_000)
    :ok
  catch
    :exit, _ -> :ok
  end

  # ===========================================================================
  # 5. GenServer callbacks
  # ===========================================================================

  def start_link(user_id) do
    GenServer.start_link(__MODULE__, user_id, name: via(user_id))
  end

  @impl true
  def init(user_id) do
    Flare.Logger.info(__MODULE__, "Started UserStateStore for: #{user_id}")
    {:ok, %{user_id: user_id, data: %{}}, timeout()}
  end

  @impl true
  def handle_info(:timeout, state) do
    Flare.Logger.info(__MODULE__, "UserStateStore idle timeout, shutting down: #{state.user_id}")
    # :normal + restart: :transient => the supervisor does NOT restart it.
    {:stop, :normal, state}
  end

  @impl true
  def handle_call({:update, new_values}, _from, state) do
    new_data =
      state.data
      |> Map.merge(new_values)
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    diff = Flare.Diff.compute(state.data, new_data)

    unless Flare.Diff.empty?(diff) do
      Phoenix.PubSub.broadcast(Flare.PubSub, "user:#{state.user_id}", {:state_update, diff})
    end

    {:reply, diff, %{state | data: new_data}, timeout()}
  end

  @impl true
  def handle_call({:update_fn, fun}, _from, state) do
    try do
      changes = fun.(state.data)

      new_data =
        state.data
        |> Map.merge(changes)
        |> Map.reject(fn {_, v} -> is_nil(v) end)

      diff = Flare.Diff.compute(state.data, new_data)

      unless Flare.Diff.empty?(diff) do
        Phoenix.PubSub.broadcast(Flare.PubSub, "user:#{state.user_id}", {:state_update, diff})
      end

      {:reply, diff, %{state | data: new_data}, timeout()}
    rescue
      e ->
        Flare.Logger.error(__MODULE__, "update_with/2 function raised for user #{state.user_id}", e)
        {:reply, %{}, state, timeout()}
    end
  end

  @impl true
  def handle_call(:get_all, _from, state) do
    {:reply, state.data, state, timeout()}
  end

  @impl true
  def handle_call({:save, values}, _from, state) do
    # Only flare_* keys are accepted; nil means "remove".
    new_data =
      values
      |> Map.filter(fn {k, _v} -> flare_key?(k) end)
      |> then(&Map.merge(state.data, &1))
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    {:reply, :ok, %{state | data: new_data}, timeout()}
  end

  @impl true
  def handle_call({:invalidate, keys}, _from, state) do
    {:reply, :ok, %{state | data: Map.drop(state.data, List.wrap(keys))}, timeout()}
  end

  defp via(user_id), do: {:via, Registry, {Flare.Registry, user_id}}
  defp flare_key?(key), do: String.starts_with?(to_string(key), "flare_")

  defp timeout do
    Application.get_env(:flare, :user_state_timeout, @default_timeout)
  end
end
