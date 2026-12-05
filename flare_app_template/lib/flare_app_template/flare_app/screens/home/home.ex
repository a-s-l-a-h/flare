defmodule FlareAppTemplate.FlareApp.Screens.Home do
  @moduledoc """
  Plain welcome screen — no DB reads here on purpose, so it's obvious this
  screen is just navigation + the dark-mode toggle. It also checks
  Flare.UserStateStore on mount to display the counter value if the user
  updated it earlier in this session.
  """
  use Flare.Screen
  screen_dir __DIR__
  use_cache true # set false in development time

  @impl true
  def mount(_params, socket) do
    session_count_text =
      case get_user_state(socket, :flare_count) do
        nil -> ""
        count -> "Session counter: #{count}"
      end

    {:ok,
     assign(socket,
       flare_greeting: greeting_for(socket.user_id),
       flare_session_count_text: session_count_text
     )}
  end

  @impl true
  def handle_event("go_to_counter", _payload, socket) do
    {:noreply, navigate(socket, "counter")}
  end

  @impl true
  def handle_event("clear_session_count", _payload, socket) do
    delete_user_state(socket, :flare_count)
    {:noreply, assign(socket, :flare_session_count_text, "")}
  end

  @impl true
  def handle_event("logout", _payload, socket) do
    {:noreply, socket |> clear_user_state() |> clear_login_token()}
  end

  defp greeting_for("guest_" <> _), do: "Welcome, guest 👋"
  defp greeting_for(_user_id), do: "Welcome back 👋"
end
