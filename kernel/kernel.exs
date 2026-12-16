# Runs the kernel. Kernel file: the promoter refuses changes to it.
#
# Compiles the kernel's modules from this directory into memory and starts them
# under one supervisor (CultivarKernel in kernel/kernel.ex). There is no Mix
# project and no build directory: the kernel uses only the standard library.
#
# Run:  elixir kernel/kernel.exs         (kernel/run.sh does this for you)

for file <- ~w(gateway.ex link.ex kernel.ex watchdog.ex), do: Code.require_file(file, __DIR__)
CultivarKernel.main(System.argv())
