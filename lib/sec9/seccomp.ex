defmodule Sec9.Seccomp do
  @moduledoc """
  Builds the Linux x86_64 seccomp BPF filter used by the Bubblewrap sandbox.

  Bubblewrap installs this filter after creating its namespaces to block mount
  and nested namespace syscalls. Unlike `--disable-userns`, this works when
  `/proc/sys` is mounted read-only (such as inside Docker containers).
  """

  # Classic BPF opcodes and return actions.
  @ld_w_abs 0x20
  @jmp_jeq_k 0x15
  @jmp_jset_k 0x45
  @ret_k 0x06

  @audit_arch_x86_64 0xC000003E
  @x32_syscall_bit 0x40000000
  @seccomp_ret_kill_process 0x80000000
  @seccomp_ret_allow 0x7FFF0000
  @seccomp_ret_eperm 0x00050001
  @seccomp_ret_enosys 0x00050026

  # Linux x86_64 syscall numbers blocked inside the sandbox:
  # mount(165), umount2(166), pivot_root(155), unshare(272), setns(308),
  # open_tree(428), move_mount(429), fsopen(430), fsconfig(431),
  # fsmount(432), mount_setattr(442).
  @blocked_syscalls [165, 166, 155, 272, 308, 428, 429, 430, 431, 432, 442]
  @syscall_clone 56
  @syscall_clone3 435

  # Namespace creation flags on clone(2) args[0].
  @clone_ns_flags 0x7E020000

  @doc """
  Returns the binary classic BPF seccomp program for Linux x86_64.

  Raises on non-x86_64 architectures.
  """
  @spec filter() :: binary()
  def filter do
    arch = :erlang.system_info(:system_architecture) |> List.to_string()

    unless String.starts_with?(arch, "x86_64") do
      raise "unsupported sandbox architecture: #{arch} (only x86_64 Linux is supported)"
    end

    # clone3 returns ENOSYS so libc falls back to clone(2) where flags are inspected.
    instructions =
      [
        {@ld_w_abs, 0, 0, 4},
        {@jmp_jeq_k, 1, 0, @audit_arch_x86_64},
        {@ret_k, 0, 0, @seccomp_ret_kill_process},
        {@ld_w_abs, 0, 0, 0},
        {@jmp_jset_k, 0, 1, @x32_syscall_bit},
        {@ret_k, 0, 0, @seccomp_ret_kill_process},
        {@jmp_jeq_k, 0, 1, @syscall_clone3},
        {@ret_k, 0, 0, @seccomp_ret_enosys}
      ] ++
        Enum.flat_map(@blocked_syscalls, fn syscall ->
          [{@jmp_jeq_k, 0, 1, syscall}, {@ret_k, 0, 0, @seccomp_ret_eperm}]
        end) ++
        [
          {@jmp_jeq_k, 0, 3, @syscall_clone},
          {@ld_w_abs, 0, 0, 16},
          {@jmp_jset_k, 0, 1, @clone_ns_flags},
          {@ret_k, 0, 0, @seccomp_ret_eperm},
          {@ret_k, 0, 0, @seccomp_ret_allow}
        ]

    for {code, jt, jf, k} <- instructions, into: <<>> do
      <<code::little-unsigned-16, jt::unsigned-8, jf::unsigned-8, k::little-unsigned-32>>
    end
  end
end
