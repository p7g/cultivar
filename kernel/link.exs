# Runs one half of the link on its own. Kernel file: the promoter refuses changes to it.
#
# kernel/node.sh runs the inside half this way, next to the node. The kernel
# (kernel/kernel.exs) runs the outside half under its supervisor; running it
# here, on its own, is for the tests. kernel/link.ex has the link itself.
#
# Run:  elixir kernel/link.exs inside|outside

Code.require_file("link.ex", __DIR__)
Link.main(System.argv())
