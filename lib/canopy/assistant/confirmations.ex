defmodule Canopy.Assistant.Confirmations do
  @moduledoc """
  Confirm cards: a destructive change the personal assistant asked to make
  waits, frozen with its resolved ids, until the user presses Confirm or
  Cancel in the assistant chat. Only from a `kind: "pa"` session; the PA has
  no tool that confirms (the callers are the UI and tests).

  Timeline events in the session:

    * `assistant_confirm_requested` (`ref_id` the card): `%{"confirm_id",
      "action", "title", "body", "confirm_label", "href"}`
    * `assistant_confirm_resolved`: `%{"confirm_id", "status", "error"}`
      with status confirmed, cancelled, expired or failed
    * `assistant_change`: `%{"label", "href"}`, one per change made
  """

  import Ecto.Query

  require Logger

  alias Canopy.{Assistant, Repo, Timeline}
  alias Canopy.Assistant.{Actions, Confirmation}
  alias Canopy.Runtime.Prompts
  alias Ecto.Multi

  @doc """
  Queues a card in the caller's session. `ctx` is the tool's (`channel`,
  `agent`); `attrs`: `:action`, `:args`, `:title`, `:body`,
  `:confirm_label`, `:href`. `{:ok, text}` for the tool to show, or
  `{:error, text}` outside a session.
  """
  def request(%{channel: %{kind: "pa"} = session}, attrs) do
    attrs = attrs |> Map.new() |> Map.put(:session_id, session.id)

    Multi.new()
    |> Multi.insert(:confirmation, Confirmation.changeset(%Confirmation{}, attrs))
    |> Timeline.multi_record(:event, fn %{confirmation: c} ->
      %{
        channel_id: session.id,
        agent_id: session.owner_agent_id,
        event_type: "assistant_confirm_requested",
        ref_id: c.id,
        payload: %{
          "confirm_id" => c.id,
          "action" => c.action,
          "title" => c.title,
          "body" => c.body,
          "confirm_label" => c.confirm_label,
          "href" => c.href
        }
      }
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{confirmation: c, event: event}} ->
        Timeline.broadcast(event)
        Assistant.broadcast(:sessions_changed)

        {:ok,
         "Asked the user to confirm (#{c.id}). End your turn; you'll be woken when they confirm."}

      {:error, _step, changeset, _} ->
        {:error, Canopy.MCP.Tool.changeset_reason(changeset)}
    end
  end

  def request(_ctx, _attrs),
    do: {:error, "Destructive changes need the user's yes: ask them in your chat"}

  @doc "A card by id, or nil."
  def get(id), do: Repo.get(Confirmation, id)

  @doc "The session's pending cards, oldest first."
  def pending(session_id) do
    Repo.all(
      from c in Confirmation,
        where: c.session_id == ^session_id and c.status == "pending",
        order_by: [asc: c.inserted_at]
    )
  end

  @doc """
  The user confirms. The card is claimed (of two presses only one wins), its
  preconditions are checked again and the action runs; then it is
  `confirmed` with `assistant_change` receipts, or `failed` with `error`,
  and the PA is woken in the session either way. A card pending longer than
  #{Assistant.expiry_hours()} h resolves as `expired` instead: nothing runs
  and the PA isn't woken. `{:error, :not_pending}` when it was already
  resolved (that resolution has been broadcast).
  """
  def confirm(id) do
    with {:ok, c} <- claim(id, "confirmed") do
      if c.status == "expired" do
        resolved(c, "expired", nil)
      else
        case run(c) do
          {:ok, receipts} ->
            Enum.each(receipts, &record_change(c.session_id, &1))
            result = resolved(c, "confirmed", nil)
            wake(c, Prompts.pa_confirmed(%{title: c.title, status: "confirmed"}))
            result

          {:error, error} ->
            {1, _} =
              Repo.update_all(from(x in Confirmation, where: x.id == ^c.id),
                set: [status: "failed", error: error]
              )

            result = resolved(%{c | status: "failed", error: error}, "failed", error)
            wake(c, Prompts.pa_confirmed(%{title: c.title, status: "failed", error: error}))
            result
        end
      end
    end
  end

  # The card is already claimed: an action that raises still fails the card,
  # so it never shows live buttons that answer `:not_pending`.
  defp run(c) do
    Actions.run(c.action, c.args, owner(c))
  rescue
    e ->
      Logger.error(
        "assistant action #{c.action} raised: " <> Exception.format(:error, e, __STACKTRACE__)
      )

      {:error, "something went wrong: #{Exception.message(e)}"}
  end

  @doc """
  The user cancels: `cancelled` (or `expired`, as for `confirm/1`), and the
  PA isn't woken; it sees the outcome when it next reads the session.
  """
  def cancel(id) do
    with {:ok, c} <- claim(id, "cancelled") do
      resolved(c, c.status, nil)
    end
  end

  defp claim(id, status) do
    case get(id) do
      %Confirmation{status: "pending"} = c ->
        status =
          if DateTime.compare(c.inserted_at, Assistant.fresh_since()) == :lt,
            do: "expired",
            else: status

        now = DateTime.utc_now()

        case Repo.update_all(
               from(x in Confirmation, where: x.id == ^c.id and x.status == "pending"),
               set: [status: status, resolved_at: now, updated_at: now]
             ) do
          {1, _} -> {:ok, %{c | status: status, resolved_at: now}}
          _ -> {:error, :not_pending}
        end

      _ ->
        {:error, :not_pending}
    end
  end

  defp resolved(c, status, error) do
    {:ok, _} =
      Timeline.record(%{
        channel_id: c.session_id,
        agent_id: owner(c),
        event_type: "assistant_confirm_resolved",
        ref_id: c.id,
        payload: %{"confirm_id" => c.id, "status" => status, "error" => error}
      })

    Assistant.broadcast(:sessions_changed)
    {:ok, Repo.get!(Confirmation, c.id)}
  end

  @doc "Records one `assistant_change` receipt in a session."
  def record_change(session_id, %{"label" => _} = receipt) do
    {:ok, _} =
      Timeline.record(%{
        channel_id: session_id,
        agent_id: Assistant.id(),
        event_type: "assistant_change",
        payload: Map.take(receipt, ["label", "href"])
      })

    :ok
  end

  defp owner(%Confirmation{session_id: id}),
    do: Repo.one(from c in Canopy.Channels.Channel, where: c.id == ^id, select: c.owner_agent_id)

  defp wake(c, text) do
    case owner(c) do
      nil -> :ok
      pa_id -> Canopy.Runtime.wake_assistant(c.session_id, pa_id, text)
    end
  end
end
