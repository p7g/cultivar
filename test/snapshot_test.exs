defmodule Cultivar.SnapshotTest do
  @moduledoc """
  kernel/snapshot.sh, run on a scratch checkout with the sandbox off (the sandboxed run is in sandbox_test.exs).
  """
  use ExUnit.Case, async: true

  # A kernel file: a promotion cannot change it, so a promotion's test run leaves these out.
  @moduletag :kernel

  setup do
    base = Path.join(System.tmp_dir!(), "cultivar-snapshot-#{System.pid()}-#{System.unique_integer([:positive])}")
    root = Path.join(base, "checkout")
    state = Path.join(base, "state")
    data = Path.join(root, "data")
    File.mkdir_p!(Path.join(root, "kernel"))
    for file <- ~w(snapshot.sh sandbox.sh), do: File.cp!(Path.join("kernel", file), Path.join([root, "kernel", file]))

    git!(root, ["init", "-q"])
    File.write!(Path.join(root, ".gitignore"), "/data/\n/_build/\n")
    File.write!(Path.join(root, "app.ex"), "committed\n")
    git!(root, ["add", "."])
    git!(root, ["commit", "-q", "-m", "first"])

    on_exit(fn -> File.rm_rf!(base) end)
    %{root: root, state: state, data: data}
  end

  defp git!(root, args) do
    {out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t" | args], cd: root, stderr_to_stdout: true)
    String.trim(out)
  end

  defp snapshot(ctx, args) do
    # As in a Claude Code terminal, where git finds a bare repository only when named with --git-dir.
    strict = [{"GIT_CONFIG_COUNT", "1"}, {"GIT_CONFIG_KEY_0", "safe.bareRepository"}, {"GIT_CONFIG_VALUE_0", "explicit"}]
    env = [{"CULTIVAR_STATE", ctx.state}, {"CULTIVAR_DATA", ctx.data}, {"CULTIVAR_SANDBOX", "off"} | strict]
    System.cmd(Path.join(ctx.root, "kernel/snapshot.sh"), args, env: env, stderr_to_stdout: true)
  end

  defp take!(ctx, reason) do
    {out, 0} = snapshot(ctx, ["take", reason])
    out |> String.split("\n", trim: true) |> List.last()
  end

  defp write(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  test "copies what the node can change and leaves out what it must not keep", ctx do
    write(Path.join(ctx.root, "app.ex"), "edited, not committed\n")
    write(Path.join(ctx.root, "_build/dev/x.beam"), "built")
    write(Path.join(ctx.data, "logs/a.jsonl"), "{}\n")
    write(Path.join(ctx.data, "tmp/scratch"), "scratch")
    write(Path.join(ctx.data, "worktrees/w/lib/b.ex"), "in a worktree")
    write(Path.join(ctx.data, "worktrees/w/_build/x.beam"), "built")
    # A hard link may point at a file the node cannot read; a restore would hand it a copy.
    write(Path.join(ctx.state, "secret"), "do not copy")
    File.ln!(Path.join(ctx.state, "secret"), Path.join(ctx.data, "linked"))

    id = take!(ctx, "a test")
    snap = Path.join([ctx.state, "snapshots", id])

    assert File.read!(Path.join(snap, "checkout/app.ex")) == "edited, not committed\n"
    assert File.read!(Path.join(snap, "data/logs/a.jsonl")) == "{}\n"
    assert File.read!(Path.join(snap, "data/worktrees/w/lib/b.ex")) == "in a worktree"
    for gone <- ~w(checkout/.git checkout/_build checkout/kernel checkout/data data/tmp data/worktrees/w/_build data/linked) do
      refute File.exists?(Path.join(snap, gone)), "#{gone} is in the snapshot"
    end

    assert File.read!(Path.join(snap, "skipped")) == "data/linked\n"
    assert {out, 0} = snapshot(ctx, ["list"])
    assert out =~ "#{id}  a test"
  end

  test "the mirror keeps a commit the checkout has reset away and collected", ctx do
    take!(ctx, "before")
    git!(ctx.root, ["commit", "-q", "--allow-empty", "-m", "thrown away"])
    lost = git!(ctx.root, ["rev-parse", "HEAD"])
    take!(ctx, "with it")

    git!(ctx.root, ["reset", "-q", "--hard", "HEAD~1"])
    git!(ctx.root, ["reflog", "expire", "--expire=now", "--all"])
    git!(ctx.root, ["gc", "-q", "--prune=now"])
    assert {_, status} = System.cmd("git", ["cat-file", "-e", lost], cd: ctx.root, stderr_to_stdout: true)
    assert status != 0, "the checkout still has the commit"
    take!(ctx, "after")

    mirror = Path.join(ctx.state, "mirror.git")
    assert git!(mirror, ["config", "gc.reflogExpireUnreachable"]) == "never"
    assert git!(mirror, ["cat-file", "-t", lost]) == "commit"
    assert git!(mirror, ["reflog", "show", "--format=%H", "refs/node-HEAD"]) =~ lost
  end

  test "the mirror records every ref's position, also one moved back to a commit it already has", ctx do
    branch = git!(ctx.root, ["symbolic-ref", "--short", "HEAD"])
    first = git!(ctx.root, ["rev-parse", "HEAD"])
    git!(ctx.root, ["commit", "-q", "--allow-empty", "-m", "second"])
    second = git!(ctx.root, ["rev-parse", "HEAD"])
    take!(ctx, "at second")

    # The branch and HEAD go back to a commit the mirror has, and another branch gets one it lacks.
    git!(ctx.root, ["reset", "-q", "--hard", first])
    third = git!(ctx.root, ["commit-tree", "HEAD^{tree}", "-p", second, "-m", "third"])
    git!(ctx.root, ["branch", "side", third])
    {out, 0} = snapshot(ctx, ["take", "after the reset"])
    refute out =~ "could not"

    mirror = Path.join(ctx.state, "mirror.git")
    assert git!(mirror, ["rev-parse", "refs/node/heads/#{branch}"]) == first
    assert git!(mirror, ["rev-parse", "refs/node-HEAD"]) == first
    assert git!(mirror, ["rev-parse", "refs/node/heads/side"]) == third
    assert git!(mirror, ["reflog", "show", "--format=%H", "refs/node/heads/#{branch}"]) == "#{first}\n#{second}"

    # A snapshot with nothing moved adds nothing to the reflog.
    take!(ctx, "nothing moved")
    assert git!(mirror, ["reflog", "show", "--format=%H", "refs/node/heads/#{branch}"]) == "#{first}\n#{second}"
  end

  test "keeps the last day, then the first of each day, until KEEP_DAYS", ctx do
    now = System.os_time(:second)
    day = 86_400

    old = fn id, age ->
      dir = Path.join([ctx.state, "snapshots", id])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "taken"), Integer.to_string(now - age))
      File.write!(Path.join(dir, "reason"), "old")
    end

    old.("20200101T000000Z", 40 * day)
    old.("20200301T010000Z", 3 * day)
    old.("20200301T020000Z", 3 * day - 3_600)
    old.("20200302T010000Z", 2 * day)
    old.("20200305T010000Z", 3_600)
    old.("20200305T020000Z", 1_800)
    take!(ctx, "now")

    kept = File.ls!(Path.join(ctx.state, "snapshots")) |> Enum.filter(&String.starts_with?(&1, "2")) |> Enum.sort()
    assert ["20200301T010000Z", "20200302T010000Z", "20200305T010000Z", "20200305T020000Z" | [_now]] = kept
  end

  test "restores a file or the data directory, after taking a snapshot, and only with the node stopped", ctx do
    write(Path.join(ctx.data, "logs/a.jsonl"), "{\"n\":1}\n")
    write(Path.join(ctx.data, "tickets/t.json"), "open")
    id = take!(ctx, "good")

    write(Path.join(ctx.data, "logs/a.jsonl"), "rewritten\n")
    File.rm!(Path.join(ctx.data, "tickets/t.json"))
    write(Path.join(ctx.data, "tmp/scratch"), "kept")

    # A running node: this test's own VM stands in for it.
    write(Path.join(ctx.data, "node.pid"), System.pid())
    assert {out, 1} = snapshot(ctx, ["restore", id, "data/logs/a.jsonl"])
    assert out =~ "the node is running"
    File.rm!(Path.join(ctx.data, "node.pid"))

    assert {out, 0} = snapshot(ctx, ["restore", id, "data/logs/a.jsonl"])
    assert File.read!(Path.join(ctx.data, "logs/a.jsonl")) == "{\"n\":1}\n"
    refute File.exists?(Path.join(ctx.data, "tickets/t.json"))
    [_, before] = Regex.run(~r/the state before is snapshot (\S+)/, out)
    assert File.read!(Path.join([ctx.state, "snapshots", before, "data/logs/a.jsonl"])) == "rewritten\n"

    assert {_, 0} = snapshot(ctx, ["restore", id])
    assert File.read!(Path.join(ctx.data, "tickets/t.json")) == "open"
    assert File.read!(Path.join(ctx.data, "tmp/scratch")) == "kept"

    for bad <- ["../etc", "/etc", "kernel/x"], do: assert({_, 1} = snapshot(ctx, ["restore", id, bad]))
  end
end
