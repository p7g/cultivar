defmodule Molt.HealthTest do
  use ExUnit.Case

  test "passes on a working node, without calling the model" do
    used = Molt.Budget.used()
    assert Molt.Health.check() == :ok
    assert Molt.Budget.used() == used
  end
end
