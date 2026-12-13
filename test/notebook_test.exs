defmodule Molt.NotebookTest do
  use ExUnit.Case, async: true

  @limit 2_000
  @path Path.join(File.cwd!(), "NOTEBOOK.md")

  test "the notebook stays small" do
    size = byte_size(File.read!(@path))

    assert size <= @limit,
           "NOTEBOOK.md is #{size} bytes; the limit is #{@limit}. Do not raise the limit: " <>
             "merge or remove entries. A fact about one module or test belongs in that file's " <>
             "doc comment or in a comment at the code; a fact every conversation needs belongs in " <>
             "priv/prompt.md; the notebook is only for facts about this instance and its owner."
  end
end
