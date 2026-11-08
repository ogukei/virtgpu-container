# What Activity Monitor shows for krunkit

Activity Monitor and `ps` overstate the memory the VM uses. Guest RAM pages that the host side
has written (the guest's file cache, filled over virtio-blk) are counted twice for the krunkit
process: once in its own address space and once in the hypervisor's mapping. Reading a 2.5 GB
file inside the guest raised krunkit's reported size by 4.8 GB while the Mac's free memory
(`vm_stat`) fell by 2.4 GB. The system-wide numbers are the real ones.

What stays after a container stops is the guest's page cache. The guest kernel keeps it until
something needs the memory, so the VM's RAM (`VIRTGPU_CONTAINER_MEMORY_MIB`, 4 GiB by default) is
its upper bound. Memory the guest does free goes back to the Mac within seconds (libkrun's
balloon in its page-replacing mode); the model's buffers on the GPU side are released when the
container exits.

Measured with v0.0.7-dev.4 and the llama-chat example.
