# Memory

## How much a model needs

Two things use the Mac's memory:

- **The VM**: 4 GiB by default (`VIRTGPU_CONTAINER_MEMORY_MIB`). The llama.cpp process and the
  guest's file cache live here. The model does not.
- **The GPU side**: the model's weights, its KV cache and its compute buffers are Metal buffers
  in the Mac's unified memory, outside the VM.

So a model needs about its file size plus its context on the GPU side, next to the VM's 4 GiB.
As a guide, Gemma 3 4B (Q4_K_M, 2.5 GB) runs on a 16 GB Mac and Gemma 4 26B A4B (Q8_0, 26.9 GB)
on a 64 GB Mac.

Metal lets the GPU use only part of the Mac's memory, about 53 GB on a 64 GB Mac. This prints
the amount:

```sh
docker run --rm "ghcr.io/ggml-org/llama.cpp:$(virtgpu-container image-tag)" --list-devices
```

## The 64 GiB limit

llama.cpp's VirtGPU documentation says that with libkrun, VM memory plus GPU memory is limited
to 64 GB in total. The limit comes from the VM's guest address space, 36 bits by default: the
window through which the guest reaches GPU memory is placed after the VM's RAM, and both have to
fit below 64 GiB. krunkit keeps them there by capping the window.

macOS 15 and later can give a VM a 40-bit address space (1 TiB) on hardware that supports it,
which the base M1 does not, and libkrun uses it when the guest needs more than 64 GiB.
virtgpu-container's krunkit is patched to size the window by what the Mac supports instead of
the fixed cap (`.github/workflows/ci/patches/krunkit/`):

- On a Mac with a 40-bit address space, the window is as large as the Mac's physical memory. The
  GPU side is then limited by Metal alone, and the VM's RAM may also exceed 60 GiB.
- The base M1 keeps the 36-bit address space and so the limit, but with at most 16 GB of memory
  it cannot reach it.

So on the Macs virtgpu-container runs on, the limit does not constrain anything in practice.

Models larger than 64 GB are untested.

## What Activity Monitor shows

Activity Monitor and `ps` overstate the memory the VM uses. Guest RAM pages that the host side
has written (the guest's file cache, filled over virtio-blk) are counted twice for the krunkit
process: once in its own address space and once in the hypervisor's mapping. Reading a 2.5 GB
file inside the guest raises krunkit's reported size by 4.8 GB while the Mac's free memory
(`vm_stat`) falls by 2.4 GB. The system-wide numbers are the real ones.

What stays after a container stops is the guest's page cache. The guest kernel keeps it until
something needs the memory, so the VM's RAM is its upper bound. Memory the guest does free goes
back to the Mac within seconds, and the model's buffers on the GPU side are released when the
container exits.
