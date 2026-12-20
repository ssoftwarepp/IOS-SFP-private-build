# IOS-SFP sustained-load stability

Parent commit: `835b374e1b097a30aa5ef1769255caa3970f3118`. Version: `1.0.2-sfp16-stability20261130`.

The hy_batch script's high-frequency native screenshot/template matching is intentional. Image files resolve on the device; no script template path or search cadence is changed here. Color search is not used in this workload.

The socket server bounds active clients (32), pending command size (16 MiB) and per-client outstanding commands (8, resume at 4). Reading pauses when the client queue is full, retaining rather than discarding parsed commands and preserving command and reply order. A normal input EOF drains already received complete commands and their replies before closing the write stream. Protocol errors and oversized commands cancel that connection and any queued commands; callers must create a new connection. A runner replacement fails and wakes jobs belonging to the old runner, then disconnects the prior runner; runner-side connection generation checks serialize process spawning and process-group registration against disconnect cleanup. On shell exit, remaining background members of that shell's process group are terminated before removing the group record. Writes and stream teardown synchronize per connection.

Legacy AX runtime symbols now resolve once per process instead of being reassigned concurrently on each hierarchy request. AX tree and direct point requests retain their original semantics. A Python AX tree/point query that times out closes and clears its old stream, reconnects and retries once; touch/control commands are never replayed.

Validation: Python unit tests and native macOS build job must pass. Device soak testing is required to confirm that settings, screenshot and AX responsiveness no longer degrade under the real hy_batch workload. A native AX call already executing on the SpringBoard main thread cannot be forcibly interrupted by disconnecting its client; remaining long-running native operations and measured device memory/FD trends remain diagnostic targets.
