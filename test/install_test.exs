defmodule Cultivar.InstallTest do
  @moduledoc """
  kernel/install and the installed kernel's settings (`kernel.exs check`), on a
  scratch checkout with the sandbox off. Nothing here starts the kernel or a
  service.
  """
  use ExUnit.Case, async: true

  # A kernel file: a promotion cannot change it, so a promotion's test run leaves these out.
  @moduletag :kernel

  setup do
    base = Path.join(System.tmp_dir!(), "cultivar-install-#{System.pid()}-#{System.unique_integer([:positive])}")
    root = Path.join(base, "checkout")
    state = Path.join(base, "state")
    File.mkdir_p!(root)
    File.cp_r!("kernel", Path.join(root, "kernel"))
    git!(root, ["init", "-q"])
    git!(root, ["add", "."])
    git!(root, ["commit", "-q", "-m", "first"])

    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, root: root, state: state, kernel: Path.join(state, "kernel")}
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], cd: root, stderr_to_stdout: true)
    String.trim(out)
  end

  defp install(ctx, args \\ [], env \\ []) do
    System.cmd(Path.join(ctx.root, "kernel/install"), args,
      env: [{"CULTIVAR_STATE", ctx.state}, {"CULTIVAR_SANDBOX", "off"} | env],
      stderr_to_stdout: true
    )
  end

  # Runs `kernel.exs check` from a kernel/ directory and returns its settings as a map.
  defp check(ctx, kernel, env \\ []) do
    {out, 0} =
      System.cmd("elixir", [Path.join(kernel, "kernel.exs"), "check"],
        env: [{"CULTIVAR_STATE", ctx.state}, {"CULTIVAR_ROOT", nil}, {"CULTIVAR_DATA", nil} | env],
        stderr_to_stdout: true
      )

    for line <- String.split(out, "\n"), [k, v] <- [String.split(line, "=", parts: 2)], into: %{}, do: {k, v}
  end

  test "copies the kernel out of the checkout and records where it came from", ctx do
    assert {out, 0} = install(ctx)
    assert out =~ "copied the kernel from #{ctx.root}"

    for file <- File.ls!(Path.join(ctx.root, "kernel")) do
      assert File.read!(Path.join(ctx.kernel, file)) == File.read!(Path.join([ctx.root, "kernel", file]))
    end

    assert File.read!(Path.join(ctx.kernel, "SOURCE")) ==
             "checkout=#{ctx.root}\ncommit=#{git!(ctx.root, ["rev-parse", "HEAD"])}\n"

    env = Path.join(ctx.state, "kernel.env")
    assert File.read!(env) =~ ~r/^CULTIVAR_ROOT=#{Regex.escape(ctx.root)}$/m
    assert File.stat!(env).mode |> Bitwise.band(0o777) == 0o600
  end

  test "keeps the settings the owner wrote when run again", ctx do
    {_, 0} = install(ctx)
    env = Path.join(ctx.state, "kernel.env")
    File.write!(env, "CULTIVAR_ROOT=#{ctx.root}\nCULTIVAR_GATEWAY_JUDGE=watch\n")

    {_, 0} = install(ctx)
    assert File.read!(env) == "CULTIVAR_ROOT=#{ctx.root}\nCULTIVAR_GATEWAY_JUDGE=watch\n"
  end

  test "refuses a kernel directory inside the checkout", ctx do
    assert {out, 1} = install(ctx, [], [{"CULTIVAR_STATE", Path.join(ctx.root, "state")}])
    assert out =~ "must be outside the checkout"
  end

  test "the installed kernel runs the checkout in kernel.env, unless the environment names another", ctx do
    {_, 0} = install(ctx)

    assert %{"root" => root, "state" => state, "installed" => "true", "drift" => ""} = check(ctx, ctx.kernel)
    assert root == ctx.root
    assert state == ctx.state

    other = Path.join(ctx.base, "other")
    File.mkdir_p!(other)
    assert %{"root" => ^other} = check(ctx, ctx.kernel, [{"CULTIVAR_ROOT", other}])
  end

  test "the kernel/ of a checkout runs that checkout, whatever CULTIVAR_ROOT says", ctx do
    other = Path.join(ctx.base, "other")
    File.mkdir_p!(other)
    kernel = Path.join(ctx.root, "kernel")
    assert %{"root" => root, "installed" => "false"} = check(ctx, kernel, [{"CULTIVAR_ROOT", other}])
    assert root == ctx.root
  end

  test "names the files in which the checkout's kernel differs from the installed one", ctx do
    {_, 0} = install(ctx)
    File.write!(Path.join(ctx.root, "kernel/judge.md"), "changed\n")
    File.write!(Path.join(ctx.root, "kernel/new.sh"), "#!/bin/sh\n")
    assert %{"drift" => "judge.md,new.sh"} = check(ctx, ctx.kernel)

    {_, 0} = install(ctx)
    assert %{"drift" => ""} = check(ctx, ctx.kernel)
  end

  test "the installed scripts find the checkout through CULTIVAR_ROOT", ctx do
    {_, 0} = install(ctx)
    sandbox = Path.join(ctx.kernel, "sandbox.sh")
    env = [{"CULTIVAR_SANDBOX", "off"}, {"CULTIVAR_DATA", Path.join(ctx.base, "data")}]

    assert {out, 0} = System.cmd(sandbox, ["sh", "-c", "echo $CULTIVAR_ROOT"], env: [{"CULTIVAR_ROOT", ctx.root} | env], stderr_to_stdout: true)
    assert String.trim(out) == ctx.root

    assert {out, status} = System.cmd(sandbox, ["true"], env: [{"CULTIVAR_ROOT", nil} | env], stderr_to_stdout: true)
    assert status != 0
    assert out =~ "needs CULTIVAR_ROOT"
  end

  test "describes a service that runs the installed kernel and starts it again when it stops", ctx do
    assert {service, 0} = install(ctx, ["--print-service"])
    assert service =~ Path.join(ctx.kernel, "kernel.exs")
    assert service =~ Path.join(ctx.state, "kernel.log")

    if match?({:unix, :darwin}, :os.type()) do
      assert service =~ "<key>KeepAlive</key><true/>"
    else
      assert service =~ "Restart=always"
    end

    # Printing it changes nothing.
    refute File.exists?(ctx.state)
  end
end
