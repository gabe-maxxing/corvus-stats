# Corvus Stats snapshots

Set `CORVUS_STATS_DIRECTORY` in the Stats process environment to the absolute path of an existing writable local directory. An unset, empty, or relative value leaves export disabled. The exporter checks the setting for each sample and again before processing queued work. Unsetting it in the running process skips queued and future exports. A write already in progress may finish, and existing snapshots remain on disk. Changes in a parent shell apply to newly launched Stats processes.

| Reader key | Snapshot file | `kind` |
| --- | --- | --- |
| `CPU@LoadReader` | `cpu.json` | `cpu` |
| `GPU@InfoReader` | `gpu.json` | `gpu` |
| `RAM@UsageReader` | `ram.json` | `ram` |
| `Disk@CapacityReader` | `disk.json` | `disk` |
| `Network@UsageReader` | `network.json` | `network` |

Each successful export atomically replaces the reader's file with one JSON object. The object contains `kind`, `sampled_at` (Unix seconds, including fractional seconds), and `sample` (the reader value encoded by Swift's `JSONEncoder`).

The exporter encodes values during the reader callback and handles file writes and failure logging in the background. It skips new samples when its queue is full. It uses filesystem APIs and makes no network requests.
