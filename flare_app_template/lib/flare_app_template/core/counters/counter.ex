defmodule FlareAppTemplate.Core.Counters.Counter do
  @moduledoc """
  A single per-user counter row. This is the demo's stand-in for "any simple
  piece of user data": mount reads from the DB, handle_event writes to the DB.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]
  alias FlareAppTemplate.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "counters" do
    field :owner_id, :string
    field :current_count, :integer, default: 0
    field :last_updated_at, :utc_datetime
    timestamps()
  end

  def changeset(counter, attrs) do
    counter
    |> cast(attrs, [:owner_id, :current_count, :last_updated_at])
    |> validate_required([:owner_id])
    |> unique_constraint(:owner_id)
  end

  @doc """
  Returns this user's counter, creating it at 0 if missing.

  Race-safe: if two requests create it at the same moment, the loser's insert is
  ignored (on_conflict: :nothing) and we simply re-read the winner's row.
  We always re-read, because after on_conflict: :nothing the returned struct's
  generated id may not exist in the DB.
  """
  def get_or_create_for_owner(owner_id) do
    %__MODULE__{}
    |> changeset(%{owner_id: owner_id, current_count: 0})
    |> Repo.insert(on_conflict: :nothing, conflict_target: [:owner_id])

    {:ok, Repo.get_by!(__MODULE__, owner_id: owner_id)}
  end

  # The three updates below are ATOMIC in the database (no read-then-write race).
  def increment(counter) do
    now = timestamp()

    from(c in __MODULE__,
      where: c.id == ^counter.id,
      update: [inc: [current_count: 1], set: [last_updated_at: ^now]]
    )
    |> Repo.update_all([])

    reload(counter)
  end

  def decrement(counter) do
    now = timestamp()

    # `current_count > 0` keeps it from going below zero (portable SQL).
    from(c in __MODULE__,
      where: c.id == ^counter.id and c.current_count > 0,
      update: [inc: [current_count: -1], set: [last_updated_at: ^now]]
    )
    |> Repo.update_all([])

    reload(counter)
  end

  def reset(counter) do
    now = timestamp()

    from(c in __MODULE__,
      where: c.id == ^counter.id,
      update: [set: [current_count: 0, last_updated_at: ^now]]
    )
    |> Repo.update_all([])

    reload(counter)
  end

  defp reload(counter), do: {:ok, Repo.get!(__MODULE__, counter.id)}

  defp timestamp, do: DateTime.truncate(DateTime.utc_now(), :second)
end
