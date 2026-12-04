# Location: flare/lib/flare/janitor.ex

defmodule Flare.Janitor do
  @moduledoc false
  use GenServer

  # Let :pg membership propagate before recomputing ownership.
  @debounce_ms 2_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    # Announce this node: other nodes build their owner list from these members.
    :pg.join(Flare.UserStateStore.pg_scope(), Flare.UserStateStore.pg_group(), self())

    # Wrapped: on a node that isn't distributed this has nothing to monitor,
    # and it must never crash startup.
    try do
      :net_kernel.monitor_nodes(true)
    catch
      _, _ -> :ok
    end

    {:ok, %{timer: nil}}
  end

  @impl true
  def handle_info({:nodeup, _node}, state), do: {:noreply, schedule(state)}
  def handle_info({:nodedown, _node}, state), do: {:noreply, schedule(state)}

  def handle_info(:sweep, state) do
    Flare.Logger.info(__MODULE__, "Membership changed, sweeping non-owned stores")
    Flare.UserStateStore.stop_not_owned_local()
    {:noreply, %{state | timer: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule(%{timer: nil} = state),
    do: %{state | timer: Process.send_after(self(), :sweep, @debounce_ms)}

  defp schedule(state), do: state
end
