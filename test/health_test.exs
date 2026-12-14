defmodule Cultivar.HealthTest do
  use ExUnit.Case

  test "passes on a working node, without calling the model" do
    used = Cultivar.Budget.used()
    assert Cultivar.Health.check() == :ok
    assert Cultivar.Budget.used() == used
  end
end
