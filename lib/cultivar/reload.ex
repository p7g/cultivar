defmodule Cultivar.Reload do
  @moduledoc """
  Brings the running node's code in line with the source in the main checkout.

  Only `Cultivar.Promoter` should call this, after a change has passed its tests in
  a fresh VM. It works in two stages so that the node never compiles anything
  itself and no module is ever missing, even for a moment:

    1. A separate `mix compile` process writes the new compiled files to disk.
    2. The modules whose compiled code now differs from what is loaded are
       swapped in together, in one atomic step. Modules whose files are gone are
       unloaded.

  Loading a module leaves its previous version running for processes that are
  still inside it, but only one previous version is kept: replacing a module a
  second time kills anything still running the oldest one. Modules that did not
  change are not touched.
  """

  @doc "Recompiles `root` and loads what changed. Returns `{:ok, %{loaded: _, removed: _}}` or `{:error, reason}`."
  def all(root) do
    with :ok <- compile(root) do
      ours = for {module, _} <- :code.all_loaded(), ours?(module), do: module
      changed = Enum.filter(ours, &(:code.module_status(&1) == :modified))
      removed = Enum.filter(ours, &(:code.module_status(&1) == :removed))
      Enum.each(changed, &:code.purge/1)

      case changed == [] || :code.atomic_load(changed) do
        ok when ok in [true, :ok] ->
          for module <- removed do
            :code.purge(module)
            :code.delete(module)
          end

          {:ok, %{loaded: changed, removed: removed}}

        {:error, reasons} ->
          {:error, {:load_failed, reasons}}
      end
    end
  end

  # The build environment the node was started in is part of the path its code was loaded from.
  defp compile(root) do
    env = :code.lib_dir(:cultivar) |> Path.split() |> Enum.at(-3)

    case Cultivar.Sh.run("mix", ["compile"], cd: root, env: [{"MIX_ENV", env}]) do
      {_output, 0} -> :ok
      {:timeout, _} -> {:error, {:compile_failed, "timed out"}}
      {output, _} -> {:error, {:compile_failed, output}}
    end
  end

  defp ours?(module), do: String.starts_with?(Atom.to_string(module), "Elixir.Cultivar")
end
