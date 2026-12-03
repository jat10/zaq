defmodule ZaqWeb.BOStreamSessionTest do
  use Zaq.DataCase, async: true
  alias Zaq.{Accounts, Event, NodeRouter}
  alias ZaqWeb.BOSession

  test "request-local monotonic caching bounds checks and nonce rotation to one second" do
    parent = self()
    state = start_supervised!({Agent, fn -> %{now: 0, nonce: "original"} end})
    clock = fn -> Agent.get(state, & &1.now) end

    load = fn ->
      send(parent, :session_query)
      %{bo_session_nonce: Agent.get(state, & &1.nonce)}
    end

    {valid?, cleanup} = BOSession.stream_validator("original", load, clock: clock)
    assert valid?.()
    assert_receive :session_query
    Agent.update(state, &%{&1 | now: 500, nonce: "rotated"})
    for _ <- 1..100, do: assert(valid?.())
    refute_receive :session_query, 10
    Agent.update(state, &%{&1 | now: 1_000})
    refute valid?.()
    assert_receive :session_query
    cleanup.()
    refute valid?.()
    assert_receive :session_query
    cleanup.()
  end

  test "validators are process-bound and never reuse another request's authorization" do
    parent = self()

    load = fn ->
      send(parent, :session_query)
      %{bo_session_nonce: "nonce"}
    end

    {first, cleanup_first} = BOSession.stream_validator("nonce", load)
    {second, cleanup_second} = BOSession.stream_validator("nonce", load)
    assert first.()
    assert second.()
    assert_receive :session_query
    assert_receive :session_query
    refute Task.async(first) |> Task.await()
    cleanup_first.()
    cleanup_second.()
  end

  test "confidential status reload rejects absent, deleted and password-blocked users" do
    user = Zaq.AccountsFixtures.user_fixture(%{must_change_password: false})

    event =
      Event.new(%{}, :engine,
        actor: %{user_id: user.id},
        opts: [action: :bo_session_status, confidential: true]
      )

    assert %{response: {:ok, %{bo_session_nonce: _}}} = NodeRouter.dispatch(event)
    assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(%{event | actor: nil})
    {:ok, user} = Accounts.update_user(user, %{must_change_password: true})
    assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    {:ok, _} = Accounts.delete_user(user)
    assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    refute BOSession.valid?(nil, nil)
  end
end
