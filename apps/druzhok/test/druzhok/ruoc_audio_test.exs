defmodule Druzhok.Ruoc.AudioTest do
  use ExUnit.Case, async: true

  alias Druzhok.Ruoc.Audio

  describe "sent?/1: whether a failed submit may have reached the gateway" do
    test "never left: a refused or unresolvable connection, no pool connection, no pool" do
      for reason <- [:econnrefused, :nxdomain, :ehostunreach, :enetunreach],
          do: refute(Audio.sent?(%Mint.TransportError{reason: reason}))

      refute Audio.sent?(%RuntimeError{message: "no free connection"})
      refute Audio.sent?({:noproc, {GenServer, :call, []}})
    end

    test "may have left: a timeout, a closed socket, anything else" do
      for reason <- [:timeout, :closed, :einval],
          do: assert(Audio.sent?(%Mint.TransportError{reason: reason}))

      assert Audio.sent?(%Mint.HTTPError{reason: :invalid_status_line, module: Mint.HTTP1})
      assert Audio.sent?({:unreadable_submit_reply, "x"})
    end
  end

  test "rub/1" do
    assert Audio.rub(1500) == "15 ₽"
    assert Audio.rub(7) == "0,07 ₽"
    assert Audio.rub(1250) == "12,50 ₽"
  end
end
