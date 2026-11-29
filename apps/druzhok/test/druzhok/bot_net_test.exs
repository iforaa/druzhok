defmodule Druzhok.BotNetTest do
  use ExUnit.Case, async: false

  import Druzhok.BotFixtures
  alias Druzhok.{BotNet, Instance, Repo}

  test "the gateway and an address per id, as the contract pins them" do
    assert BotNet.gateway() == "10.77.0.1"
    assert BotNet.addr(%{id: 1}) == "10.78.0.1"
    assert BotNet.addr(%{id: 255}) == "10.78.0.255"
    assert BotNet.addr(%{id: 256}) == "10.78.1.0"
    assert BotNet.addr(%{id: 65_534}) == "10.78.255.254"
    assert BotNet.addr(%{id: 0}) == nil
    assert BotNet.addr(%{id: 65_535}) == nil
    assert BotNet.addr(%{id: nil}) == nil
  end

  test "an address maps back to its id; anything outside the range does not" do
    assert BotNet.id_of({10, 78, 1, 44}) == {:ok, 300}
    assert BotNet.id_of("10.78.0.5") == {:ok, 5}
    for ip <- [{10, 78, 0, 0}, {10, 78, 255, 255}, {10, 77, 0, 1}, {127, 0, 0, 1}, "10.78.0", "x", {0, 0, 0, 0, 0, 0, 0, 1}],
        do: assert(BotNet.id_of(ip) == :error, inspect(ip))
  end

  test "the bot for an address is one started in its own netns" do
    inst = relay_instance()
    addr = BotNet.addr(inst)

    assert BotNet.instance_for_addr(addr) == nil
    inst |> Ecto.Changeset.change(started_net_isolated: true) |> Repo.update!()
    assert %Instance{id: id} = BotNet.instance_for_addr(addr)
    assert id == inst.id
    # The switch alone is not enough: what runs is what was started.
    Repo.get!(Instance, inst.id) |> Ecto.Changeset.change(started_net_isolated: false, net_isolated: true) |> Repo.update!()
    assert BotNet.instance_for_addr(addr) == nil
  end
end
