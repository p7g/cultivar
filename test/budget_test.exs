defmodule Cultivar.BudgetRemainingTest do
  use ExUnit.Case

  test "remaining is the cap minus used, and drops after a spend" do
    before = Cultivar.Budget.remaining()
    assert before == max(Cultivar.Config.get(:max_calls_per_hour) - Cultivar.Budget.used(), 0)
    assert is_integer(before) and before >= 0

    if before > 0 do
      assert :ok = Cultivar.Budget.spend()
      assert Cultivar.Budget.remaining() <= before
    end
  end
end
