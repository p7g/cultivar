# Runs the gateway on its own. Kernel file: the promoter refuses changes to it.
#
# The kernel (kernel/kernel.exs) runs the gateway under its supervisor; this is
# for the tests, and for looking at the gateway alone. kernel/gateway.ex has
# the gateway itself and its settings.
#
# Run:  elixir kernel/gateway.exs

Code.require_file("gateway.ex", __DIR__)
Gateway.main()
