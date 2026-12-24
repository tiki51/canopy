defmodule CanopyWeb.AssistantComponents do
  @moduledoc """
  The personal assistant's pieces outside its window: the parrot mark, the
  ASSISTANT tag, the "answered for you" footer under what it answered, and the
  decision log rows in channel Details. The window's own pieces (confirm
  cards, receipts) live here too, so tests can render them alone.

  The parrot is a `<symbol>` drawn once in the root layout (`#pa-mark-2`).
  """

  use CanopyWeb, :html

  import CanopyWeb.TimelineComponents, only: [stamp: 1]

  # -- The mark and the tag ----------------------------------------------------

  @sizes %{
    16 => "size-4",
    20 => "size-5",
    28 => "size-7",
    32 => "size-8",
    36 => "size-9",
    48 => "size-12",
    52 => "size-[52px]"
  }

  @doc """
  The parrot (mark 2). `label` names it for screen readers; leave it nil when
  the handle sits next to it, and it is hidden from them.
  """
  attr :size, :integer, default: 20, values: Map.keys(@sizes)
  attr :class, :any, default: nil
  attr :label, :string, default: nil
  attr :rest, :global

  def pa_mark(assigns) do
    assigns = assign(assigns, :size_class, Map.fetch!(@sizes, assigns.size))

    ~H"""
    <svg
      class={["shrink-0 rounded-full", @size_class, @class]}
      viewBox="0 0 48 48"
      role={@label && "img"}
      aria-label={@label}
      aria-hidden={is_nil(@label) && "true"}
      focusable="false"
      {@rest}
    >
      <use href="#pa-mark-2" />
    </svg>
    """
  end

  @doc "The ASSISTANT badge beside the PA's handle in member lists and pickers."
  attr :id, :string, default: nil

  def assistant_tag(assigns) do
    ~H"""
    <span
      id={@id}
      class="badge badge-xs badge-ghost shrink-0 font-semibold tracking-wide"
      title="Your personal assistant"
    >
      ASSISTANT
    </span>
    """
  end

  # -- Answered for you ----------------------------------------------------------

  @doc """
  "@pa answered for you · why", under a line or message whose payload says the
  assistant answered it (`"answered_by"`). "why" opens the reason in place;
  "See the log" opens channel Details on the decision. `answered_for`, on an
  escalation reply, links the post that was answered.
  """
  attr :id, :string, required: true
  attr :payload, :map, required: true
  attr :name, :string, required: true, doc: "the PA's handle, without @"
  attr :channel_id, :string, default: nil
  attr :class, :any, default: nil

  def answered_footer(assigns) do
    ~H"""
    <div
      id={@id}
      data-answered-footer
      class={["flex flex-wrap items-center gap-x-1.5 gap-y-0.5 text-xs text-base-content/60", @class]}
    >
      <.pa_mark size={16} />
      <span>
        <span class="font-medium text-base-content/80">@{@name}</span>
        <%= if @payload["answered_for"] && @channel_id do %>
          <.link
            patch={~p"/channels/#{@channel_id}?#{[msg: @payload["answered_for"]]}"}
            id={"#{@id}-for"}
            class="link link-hover"
          >answered for you</.link>
        <% else %>
          answered for you
        <% end %>
      </span>
      <span aria-hidden="true">·</span>
      <button
        type="button"
        id={"#{@id}-why"}
        class="font-medium text-primary hover:underline"
        aria-expanded="false"
        aria-controls={"#{@id}-reason"}
        phx-click={
          JS.toggle(to: "##{@id}-reason", display: "flex")
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
        }
      >
        why
      </button>
      <span
        id={"#{@id}-reason"}
        class="hidden basis-full flex-wrap items-baseline gap-x-1.5 pl-[22px] text-base-content/70"
      >
        <span>{@payload["pa_reason"] || "No reason was recorded."}</span>
        <button
          :if={@payload["pa_decision_id"]}
          type="button"
          id={"#{@id}-log"}
          class="font-medium text-primary hover:underline"
          phx-click="open_details"
          phx-value-section="assistant"
          phx-value-decision={@payload["pa_decision_id"]}
        >
          See the log
        </button>
      </span>
    </div>
    """
  end

  @doc "Whether a timeline payload carries the answered-for-you footer."
  def answered?(%{"answered_by" => by}) when is_binary(by), do: true
  def answered?(_payload), do: false

  # -- Decision log --------------------------------------------------------------

  @doc """
  One row of the decision log: an answered tick or a held pause, the kind and
  who asked, when, the ask, then the outcome and its reason.
  """
  attr :decision, :map, required: true
  attr :names, :map, required: true

  def decision_row(assigns) do
    d = assigns.decision
    assigns = assign(assigns, outcome: outcome_text(d), held?: d.outcome == "held")

    ~H"""
    <li
      id={"pa-decision-#{@decision.id}"}
      class="flex gap-2.5 rounded-md py-2"
      data-outcome={@decision.outcome}
    >
      <span class={[
        "mt-0.5 flex size-5 shrink-0 items-center justify-center rounded-full",
        @held? && "bg-warning/15 text-warning",
        !@held? && rejected?(@decision) && "bg-error/10 text-error",
        !@held? && !rejected?(@decision) && "bg-success/15 text-success"
      ]}>
        <.icon
          name={
            cond do
              @held? -> "hero-pause-mini"
              rejected?(@decision) -> "hero-x-mark-mini"
              true -> "hero-check-mini"
            end
          }
          class="size-3.5"
        />
      </span>
      <div class="min-w-0 flex-1">
        <div class="flex items-baseline gap-1.5 text-xs text-base-content/60">
          <span class="font-medium text-base-content/80">{kind_label(@decision.kind)}</span>
          <span :if={asker = Map.get(@names, @decision.asker_agent_id)}>· @{asker}</span>
          <span
            :if={@decision.low_confidence}
            class="badge badge-xs badge-warning badge-outline"
            title="The assistant wasn't sure about this one"
          >
            unsure
          </span>
          <.stamp
            at={@decision.inserted_at}
            class="ml-auto shrink-0 text-[11px] text-base-content/50"
          />
        </div>
        <p class="mt-0.5 text-[13px] font-medium">{@decision.ask}</p>
        <p class="mt-0.5 text-xs text-base-content/70">
          <span class={[
            "font-medium",
            @held? && "text-warning",
            !@held? && rejected?(@decision) && "text-error",
            !@held? && !rejected?(@decision) && "text-success"
          ]}>
            {@outcome}
          </span>
          <span :if={@decision.reason not in [nil, ""]}>— {@decision.reason}</span>
        </p>
      </div>
    </li>
    """
  end

  @doc """
  The outcome as the log says it: "Left for you", "Rejected", "Accepted",
  "Accepted: Option B" or "Answered “Comma”".
  """
  def outcome_text(%{outcome: "held"}), do: "Left for you"

  def outcome_text(%{kind: "signoff"} = d) do
    cond do
      rejected?(d) -> "Rejected"
      is_binary(d.answer) and d.answer != "" -> d.answer
      true -> "Accepted"
    end
  end

  def outcome_text(%{answer: answer}) when is_binary(answer) and answer != "",
    do: "Answered “#{answer}”"

  def outcome_text(_decision), do: "Answered"

  # A sign-off the assistant rejected (All mode only). The answer is "reject"
  # (the verdict) or reads "Rejected…".
  defp rejected?(%{kind: "signoff", outcome: "answered", answer: answer}) when is_binary(answer),
    do: String.downcase(answer) == "reject" or String.starts_with?(answer, "Rejected")

  defp rejected?(_decision), do: false

  defp kind_label("question"), do: "Question"
  defp kind_label("signoff"), do: "Sign-off"
  defp kind_label("escalation"), do: "Escalation"
  defp kind_label(_), do: "Decision"

  # -- Inside the window -----------------------------------------------------------

  @doc """
  A destructive change waiting for the user's yes. `resolved` is the payload of
  its `assistant_confirm_resolved` event once there is one: the buttons give way
  to the outcome. A pending card older than 24 hours reads "Expired"; pressing
  it would only close it.
  """
  attr :event, :map, required: true
  attr :resolved, :map, default: nil
  attr :now, :any, default: nil

  def confirm_card(assigns) do
    p = assigns.event.payload

    status =
      cond do
        assigns.resolved -> assigns.resolved["status"]
        stale?(assigns.event, assigns.now) -> "expired"
        true -> "pending"
      end

    assigns = assign(assigns, p: p, status: status, confirm_id: p["confirm_id"])

    ~H"""
    <div
      id={"pa-confirm-#{@confirm_id}"}
      data-status={@status}
      class="ml-8 rounded-xl border border-warning/40 bg-warning/5 px-3 py-2.5 text-[13px]"
    >
      <p class="flex items-start gap-1.5 font-semibold">
        <.icon name="hero-archive-box-mini" class="mt-0.5 size-4 shrink-0 text-warning" />
        <span class="min-w-0">
          <%= if @p["href"] do %>
            <.link navigate={@p["href"]} class="link link-hover">{@p["title"]}</.link>
          <% else %>
            {@p["title"]}
          <% end %>
        </span>
      </p>
      <p :if={@p["body"] not in [nil, ""]} class="mt-1 text-xs text-base-content/70">{@p["body"]}</p>
      <form
        :if={@status == "pending"}
        id={"pa-confirm-form-#{@confirm_id}"}
        phx-submit="answer_confirm"
        class="mt-2 flex items-center gap-2"
      >
        <input type="hidden" name="confirm_id" value={@confirm_id} />
        <button
          type="submit"
          name="verdict"
          value="confirm"
          id={"pa-confirm-yes-#{@confirm_id}"}
          class="btn btn-warning btn-sm"
        >
          {@p["confirm_label"] || "Confirm"}
        </button>
        <button
          type="submit"
          name="verdict"
          value="cancel"
          id={"pa-confirm-no-#{@confirm_id}"}
          class="btn btn-ghost btn-sm"
        >
          Cancel
        </button>
      </form>
      <p
        :if={@status != "pending"}
        id={"pa-confirm-outcome-#{@confirm_id}"}
        class={[
          "mt-2 text-xs",
          if(@status == "failed", do: "text-error", else: "text-base-content/60")
        ]}
      >
        {status_text(@status, @resolved)}
      </p>
    </div>
    """
  end

  defp status_text("confirmed", _), do: "Done"
  defp status_text("cancelled", _), do: "Cancelled"
  defp status_text("expired", _), do: "Expired"

  defp status_text("failed", resolved),
    do: "Couldn't do it: " <> ((resolved && resolved["error"]) || "something changed")

  defp status_text(_, _), do: ""

  @confirm_ttl_seconds 24 * 60 * 60

  defp stale?(_event, nil), do: false

  defp stale?(%{inserted_at: %DateTime{} = at}, %DateTime{} = now),
    do: DateTime.diff(now, at) > @confirm_ttl_seconds

  defp stale?(_event, _now), do: false

  @doc """
  Consecutive `assistant_change` events as one ticked list, each label a link
  when the change has somewhere to go.
  """
  attr :id, :string, required: true
  attr :events, :list, required: true

  def receipt(assigns) do
    ~H"""
    <ul
      id={@id}
      class="ml-8 flex flex-col gap-1 rounded-xl border border-base-300 bg-base-200/40 px-3 py-2 text-xs"
    >
      <li :for={event <- @events} id={"pa-change-#{event.id}"} class="flex items-start gap-1.5">
        <.icon name="hero-check-mini" class="mt-px size-3.5 shrink-0 text-success" />
        <%= if event.payload["href"] do %>
          <.link navigate={event.payload["href"]} class="link link-hover min-w-0">
            {event.payload["label"]}
          </.link>
        <% else %>
          <span class="min-w-0">{event.payload["label"]}</span>
        <% end %>
      </li>
    </ul>
    """
  end
end
