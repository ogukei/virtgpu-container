# The 64 GiB limit on VM memory plus GPU memory

llama.cpp's VirtGPU documentation lists a limitation: "with the `libkrun` hypervisor, the RAM + VRAM
addressable memory is limited to 64 GB. So the maximum GPU memory will be `64GB - RAM`, regardless
of the hardware VRAM size."
([docs/backend/VirtGPU.md](https://github.com/ggml-org/llama.cpp/blob/master/docs/backend/VirtGPU.md),
Limitations). With the kit's default 8 GiB VM that leaves about 54 GiB for the model, its KV cache
and compute buffers, on any Mac. This page records where the limit comes from and why it can be
lifted. Investigated 2026-11-05 against the pinned libkrun v1.19.7 and krunkit v1.3.2.

## Where it comes from

- Hypervisor.framework gives a VM a guest physical address space (IPA, intermediate physical
  address) of 36 bits by default: 64 GiB.
- libkrun lays out the guest's physical memory as firmware at 0, RAM from 1 GiB, then the GPU
  shared-memory window (where the virtio-gpu host buffers, and so the model weights, are mapped)
  from the next 1 GiB boundary after RAM (`arch_memory_regions` in `src/arch/src/aarch64/mod.rs`).
- If RAM plus the GPU window reach past 64 GiB, the end of the window has no address in a 36-bit
  IPA: `hv_vm_map` fails with `HV_BAD_ARGUMENT` and the VM does not start.

## History

1. **krunkit issue [#17](https://github.com/libkrun/krunkit/issues/17)** (2024-11): on an M3 with
   36 GB, krunkit failed to start with `--memory` 27648 MiB or more. krunkit sized the GPU window
   as the host's physical memory (36 GiB), so RAM + window crossed 64 GiB; libkrun's log showed
   `hv_vm_map` returning `HV_BAD_ARGUMENT`.
2. **krunkit PR [#19](https://github.com/libkrun/krunkit/pull/19)** (commit `ce48e7c`, Sergio
   Lopez): "Limit RAM+VRAM to avoid exceeding IPA addressing". The window becomes
   `min(63488 MiB - RAM, physical memory)` and `--memory` above 61440 MiB is rejected. libkrun only
   used the 36-bit default then, so this was the right fix. It is still in krunkit v1.3.2 and main
   (`src/context.rs`).
3. **libkrun issue [#764](https://github.com/libkrun/libkrun/issues/764)** (2026-06): macOS 15 and
   later let a VM use a 40-bit IPA (1 TiB) on capable hardware; the ~62 GiB ceiling is a software
   default, not a hardware or OS limit. Measured on an M4 Max, 128 GiB, macOS 26.5.1:
   `kern.hv.ipa_size_4k` = 2^40, `kern.hv.ipa_size_16k` = 2^42. Caveats from the issue: macOS
   13/14 report a 39-bit maximum that is not a valid ARM `PARange` and is unusable; the base M1 is
   36-bit only. The issue notes that krunkit hardcodes the 36-bit assumption and would need a
   matching change.
4. **libkrun PR [#765](https://github.com/libkrun/libkrun/pull/765)** (merged 2026-09-16, commit
   `e6cdb55`; in v1.19.7 as `6167fa3`): "macos: support VMs with more than 64GB of RAM". When the
   guest's last address is beyond 64 GiB, libkrun creates the VM with the maximum IPA the system
   supports (40 bits or more, otherwise it fails with `IpaTooLow`) and sets the guest-visible
   `ID_AA64MMFR0_EL1.PARange` to match, so the guest kernel knows the larger address space. Below
   64 GiB it keeps the 36-bit default.
5. krunkit has no matching issue or PR yet (searched 2026-11-05). QEMU's HVF backend made the same
   change in late 2024 ("hvf: arm: Support creating VMs with 64+GB of RAM on macOS 15+").

So the remaining limit is krunkit's cap from step 2. The kit builds krunkit from source
(`ci/build-krunkit.sh`), so it can lift the cap with a patch.

## Measured on the owner's Mac

Mac mini, M4 Pro, 64 GiB, macOS 26.7.1: `sysctl kern.hv.ipa_size_4k` = `1099511627776` (2^40).
The largest model run so far is Gemma 3 27B Q8_0 (28.7 GB) with the default 8 GiB VM: it is within
the cap.

Metal is the other limit: the GPU may use only part of the Mac's memory
(`recommendedMaxWorkingSetSize`; 53 GB on this 64 GiB Mac, shown by `llama-bench --list-devices`).
On a 64 GiB Mac that is below the cap anyway; lifting the cap matters on Macs with 96 GiB or more.

## Open questions

- Whether EDK2 and the guest kernel (FCOS) handle a GPU window above 64 GiB without changes.
  Checkable on a 64 GiB Mac: with the cap lifted, the window is sized to the physical memory, so
  RAM + window cross 64 GiB and libkrun takes the 40-bit path.
- Whether a model larger than 64 GiB hits other limits on a large Mac: Metal's maximum buffer
  size per allocation, or how much `hv_vm_map` maps at once. This needs a Mac with 96 GiB or more.
