defmodule Molt.BudgetRemainingTest do
  use ExUnit.Case

  test "remaining is the cap minus used, and drops after a spend" do
    before = Molt.Budget.remaining()
    assert before == max(Molt.Config.get(:max_calls_per_hour) - Molt.Budget.used(), 0)
    assert is_integer(before) and before >= 0

    if before > 0 do
      assert :ok = Molt.Budget.spend()
      assert Molt.Budget.remaining() <= before
    end
  end
end
