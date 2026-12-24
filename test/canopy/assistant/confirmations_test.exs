defmodule Canopy.Assistant.ConfirmationsTest do
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.PlaybookHelpers

  alias Canopy.{Assistant, Channels, Repo, Timeline}
  alias Canopy.Assistant.{Confirmation, Confirmations}

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    on_exit(&stop_channels/0)
    {:ok, session} = Assistant.create_session()
    target = channel_fixture(%{repository_id: repository.id})
    Timeline.subscribe(session.id)
    %{repository: repository, session: session, target: target}
  end

  defp request!(ctx, attrs \\ %{}) do
    assert {:ok, text} =
             Confirmations.request(
               %{channel: ctx.session},
               Map.merge(
                 %{
                   action: "channel_archive",
                   args: %{"channel_id" => ctx.target.id},
                   title: "Archive ##{ctx.target.name}",
                   body: "It leaves the sidebar.",
                   confirm_label: "Archive",
                   href: "/channels/#{ctx.target.id}"
                 },
                 attrs
               )
             )

    assert text =~ "End your turn"
    [card] = Confirmations.pending(ctx.session.id)
    card
  end

  defp resolved_event do
    assert_receive {:timeline, %{event_type: "assistant_confirm_resolved", payload: payload}},
                   2_000

    payload
  end

  test "a request queues a card and an event, and runs nothing (CF-01)", ctx do
    card = request!(ctx)
    assert String.starts_with?(card.id, "acf_")
    assert card.status == "pending"
    assert_receive {:timeline, %{event_type: "assistant_confirm_requested", payload: p}}
    assert p["confirm_id"] == card.id and p["confirm_label"] == "Archive"
    assert Channels.get!(ctx.target.id).status == "open"
  end

  test "only from a session (SEC-16)", ctx do
    assert {:error, "Destructive changes need the user's yes: ask them in your chat"} =
             Confirmations.request(%{channel: ctx.target}, %{action: "channel_archive", args: %{}})

    assert Repo.aggregate(Confirmation, :count) == 0
  end

  test "confirm runs the action, records receipts and resolves (CF-03, CF-10)", ctx do
    card = request!(ctx)
    assert {:ok, %Confirmation{status: "confirmed"}} = Assistant.confirm(card.id)

    assert Channels.get!(ctx.target.id).status == "archived"

    assert_receive {:timeline,
                    %{
                      event_type: "assistant_change",
                      payload: %{"label" => label, "href" => href}
                    }}

    assert label =~ "Archived"
    assert href == "/channels/#{ctx.target.id}"
    assert %{"status" => "confirmed", "error" => nil} = resolved_event()
  end

  test "cancel records cancelled and runs nothing (CF-04)", ctx do
    card = request!(ctx)
    assert {:ok, %Confirmation{status: "cancelled"}} = Assistant.cancel(card.id)
    assert %{"status" => "cancelled", "error" => nil} = resolved_event()
    assert Channels.get!(ctx.target.id).status == "open"
  end

  test "of two presses only one runs (CF-05)", ctx do
    card = request!(ctx)
    assert {:ok, _} = Assistant.confirm(card.id)
    assert {:error, :not_pending} = Assistant.confirm(card.id)
    assert {:error, :not_pending} = Assistant.cancel(card.id)

    other = request!(ctx, %{args: %{"channel_id" => channel_fixture().id}})

    results =
      [fn -> Assistant.confirm(other.id) end, fn -> Assistant.confirm(other.id) end]
      |> Enum.map(&Task.async/1)
      |> Enum.map(&Task.await(&1, 10_000))

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert {:error, :not_pending} in results
  end

  test "a changed precondition fails with the error (CF-06)", ctx do
    card = request!(ctx)
    {:ok, _} = Channels.archive(ctx.target)

    assert {:ok, %Confirmation{status: "failed", error: error}} = Assistant.confirm(card.id)
    assert error =~ "archived"
    assert %{"status" => "failed", "error" => ^error} = resolved_event()
  end

  test "an action that raises fails the card, and the buttons go (R5)", ctx do
    # args without a channel id: the action raises rather than returning an error
    card = request!(ctx, %{args: %{}})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        send(self(), {:result, Confirmations.confirm(card.id)})
      end)

    assert_received {:result, {:ok, %Confirmation{status: "failed", error: error}}}
    assert error =~ "something went wrong"
    assert log =~ "assistant action channel_archive raised"
    assert resolved_event()["status"] == "failed"
    assert Repo.get!(Confirmation, card.id).status == "failed"
    assert {:error, :not_pending} = Confirmations.confirm(card.id)
  end

  test "an expired card resolves as expired and runs nothing (CF-07, FE4)", ctx do
    card = request!(ctx)

    Repo.update_all(from(c in Confirmation, where: c.id == ^card.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -25 * 3600, :second)]
    )

    assert {:ok, %Confirmation{status: "expired"}} = Assistant.confirm(card.id)
    assert %{"status" => "expired", "error" => nil} = resolved_event()
    assert Channels.get!(ctx.target.id).status == "open"

    card = request!(ctx)

    Repo.update_all(from(c in Confirmation, where: c.id == ^card.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -25 * 3600, :second)]
    )

    assert {:ok, %Confirmation{status: "expired"}} = Assistant.cancel(card.id)
  end

  test "the frozen args hold ids: a rename in between still archives the right one (CF-08)",
       ctx do
    card = request!(ctx)
    {:ok, _} = Channels.rename(ctx.target, "renamed-" <> unique_suffix(), "user")
    assert {:ok, %Confirmation{status: "confirmed"}} = Assistant.confirm(card.id)
    assert Channels.get!(ctx.target.id).status == "archived"
  end

  test "no MCP tool confirms (CF-09)" do
    for path <- Path.wildcard("lib/canopy/mcp/**/*.ex") do
      source = File.read!(path)
      refute source =~ ~r/Assistant\.confirm\(|Confirmations\.confirm\(/, path
      refute source =~ "confirm_id", path
    end
  end
end
