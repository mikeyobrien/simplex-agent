#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
/home/agent/.local/bin/zig build-exe src/kernel.zig \
  -target wasm32-freestanding \
  -O ReleaseSmall \
  -fno-entry \
  --export=kernel_init \
  --export=kernel_reset \
  --export=kernel_tick \
  --export=get_scratch_in_ptr \
  --export=get_scratch_in_cap \
  --export=get_scratch_out_ptr \
  --export=get_scratch_out_cap \
  --export=get_heap_used \
  --export=get_total_syscalls \
  --export=get_eacces_count \
  --export=get_tick \
  --export=get_shell_token_id \
  --export=cap_mint \
  --export=cap_get \
  --export=cap_grant \
  --export=cap_revoke \
  --export=cap_check \
  --export=cap_list \
  --export=vfs_list \
  --export=vfs_read \
  --export=vfs_write \
  --export=proc_spawn \
  --export=proc_list \
  --export=proc_signal \
  --export=proc_route \
  --export=ipc_push \
  --export=ipc_poll \
  --export=bench_syscalls \
  -femit-bin=kernel.wasm
ls -lh kernel.wasm
