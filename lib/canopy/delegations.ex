defmodule Canopy.Delegations do
  @moduledoc "Bounded subtasks handed to another agent; ownership never changes."

  import Ecto.Query, warn: false

  alias Canopy.Delegations.Delegation
  alias Canopy.Repo
  alias Canopy.Timeline
  alias Ecto.Multi

  @preloads [:from_agent, :to_agent, :task]
  @pending ~w(requested working)

  def get!(id), do: Delegation |> Repo.get!(id) |> Repo.preload(@preloads)
  def get(id), do: Delegation |> Repo.get(id) |> Repo.preload(@preloads)

  @doc """
  Creates a delegation (status `requested`) and records `delegation_created`.
  `by: :user` marks one the user asked for (`/delegate`) on the owner's
  behalf, so the timeline names the user rather than the owner.
  """
  def create(attrs, opts \\ []) do
    Multi.new()
    |> Multi.insert(:delegation, Delegation.changeset(%Delegation{}, attrs))
    |> Timeline.multi_record(:event, fn %{delegation: d} ->
      %{
        channel_id: d.channel_id,
        agent_id: d.from_agent_id,
        event_type: "delegation_created",
        ref_id: d.id,
        payload:
          %{
            "from_agent_id" => d.from_agent_id,
            "to_agent_id" => d.to_agent_id,
            "description" => d.description
          }
          |> put_by(opts[:by])
          |> put_playbook(d)
      }
    end)
    |> commit()
  end

  defp put_by(payload, :user), do: Map.put(payload, "by", "user")
  defp put_by(payload, _by), do: payload

  # A delegation made for a playbook step carries which, for the delegate's wake.
  defp put_playbook(payload, %Delegation{playbook_step_id: step_id}) when is_binary(step_id) do
    case Repo.one(
           from s in Canopy.Playbooks.Step,
             join: r in assoc(s, :run),
             where: s.id == ^step_id,
             select: %{"step" => s.step_id, "playbook" => r.playbook_name, "run_id" => r.id}
         ) do
      nil -> payload
      playbook -> Map.put(payload, "playbook", playbook)
    end
  end

  defp put_playbook(payload, _delegation), do: payload

  @doc """
  Marks the delegation as working in the delegate's session. The column is
  still named `child_session_id` from when delegations ran in child sessions;
  it now holds the delegate's one session in the channel.
  """
  def start(%Delegation{} = delegation, session_id) do
    delegation
    |> Delegation.changeset(%{status: "working", child_session_id: session_id})
    |> Repo.update()
    |> preload()
    |> note_playbook()
  end

  @doc "Completes the delegation with a result and records `delegation_completed`."
  def complete(%Delegation{} = delegation, result) do
    finish(delegation, "completed", result, "delegation_completed")
  end

  @doc "Fails the delegation with a reason and records `delegation_failed`."
  def fail(%Delegation{} = delegation, reason) do
    finish(delegation, "failed", reason, "delegation_failed")
  end

  def cancel(%Delegation{} = delegation) do
    delegation
    |> Delegation.changeset(%{status: "cancelled", completed_at: DateTime.utc_now()})
    |> Repo.update()
    |> preload()
    |> note_playbook()
  end

  @doc "The delegations made for a playbook step, oldest first."
  def list_for_step(step_id) do
    Repo.all(
      from d in Delegation,
        where: d.playbook_step_id == ^step_id,
        order_by: [asc: d.id],
        preload: ^@preloads
    )
  end

  @doc "Whether the delegation is still requested or working."
  def open?(id) do
    Repo.exists?(from d in Delegation, where: d.id == ^id and d.status in ^@pending)
  end

  @doc "Delegations addressed to `agent_id` in a channel that are still requested or working."
  def list_pending_for(channel_id, agent_id) do
    Repo.all(
      from d in Delegation,
        where:
          d.channel_id == ^channel_id and d.to_agent_id == ^agent_id and
            d.status in ^@pending,
        order_by: [asc: d.id],
        preload: ^@preloads
    )
  end

  @doc "A channel's delegations that are still requested or working, oldest first, with the step each was made for."
  def open_for_channel(channel_id) do
    Repo.all(
      from d in Delegation,
        where: d.channel_id == ^channel_id and d.status in ^@pending,
        order_by: [asc: d.id],
        preload: ^[:playbook_step | @preloads]
    )
  end

  @doc """
  Delegations in a channel whose id is `ref`, or starts with it when `ref` is
  at least the short form agents cite (`dl_` plus eight characters).
  """
  def matching(channel_id, ref) when is_binary(ref) do
    ref = String.trim(ref)
    prefix? = String.length(ref) >= 11

    Repo.all(
      from d in Delegation,
        where:
          d.channel_id == ^channel_id and
            (d.id == ^ref or
               (^prefix? and fragment("substr(?, 1, ?) = ?", d.id, ^String.length(ref), ^ref))),
        order_by: [asc: d.id],
        preload: ^@preloads
    )
  end

  defp finish(delegation, status, result, event_type) do
    Multi.new()
    |> Multi.update(
      :delegation,
      Delegation.changeset(delegation, %{
        status: status,
        result: result,
        completed_at: DateTime.utc_now()
      })
    )
    |> Timeline.multi_record(:event, fn %{delegation: d} ->
      %{
        channel_id: d.channel_id,
        agent_id: d.to_agent_id,
        event_type: event_type,
        ref_id: d.id,
        payload: %{
          "from_agent_id" => d.from_agent_id,
          "to_agent_id" => d.to_agent_id,
          "status" => d.status,
          "result" => d.result
        }
      }
    end)
    |> commit()
  end

  defp commit(multi) do
    case Repo.transaction(multi) do
      {:ok, %{delegation: delegation, event: event}} ->
        Timeline.broadcast(event)
        note_playbook({:ok, Repo.preload(delegation, @preloads, force: true)})

      {:error, _step, changeset, _} ->
        {:error, changeset}
    end
  end

  # A delegation made for a playbook step that is created, starts, or ends
  # is activity on that run (the stall clock restarts, the panel refreshes).
  defp note_playbook({:ok, delegation} = result) do
    Canopy.Playbooks.Runs.note_delegation(delegation)
    result
  end

  defp note_playbook(other), do: other

  defp preload({:ok, delegation}), do: {:ok, Repo.preload(delegation, @preloads, force: true)}
  defp preload(other), do: other
end
