# tdarr

Pieces of the "Shrink Oversized Video" Tdarr flow that run as code rather than as flow settings. The Tdarr server and its worker are defined in `docker-compose.tdarr.yml`, which mounts this directory's `flows/` folder read-only at `/opt/shrink` inside the container.

## What the flow does

It re-encodes video that is far larger than it needs to be, using NVENC on the GPU, and only keeps the result when it checks out. Candidates are chosen by resolution tier:

| Tier | Re-encode when video is above | Quality target (cq) | Bitrate cap |
|---|---|---|---|
| 2160p | 12000 kbps | 28 | 8000 kbps |
| 1080p | 8000 kbps | 26 | 4000 kbps |
| 720p | 4000 kbps | 26 | 2000 kbps |

The targets came from a VMAF sweep on real library files. Files that are already AV1 or VP9, interlaced, multi-video, or below 720p are left alone.

## Files in `flows/`

| File | Runs | Does |
|---|---|---|
| `shrink-decide.js` | After "Begin Command" | Decides whether to re-encode and sets the encode settings. Output 1 continues, output 2 leaves the file untouched. |
| `shrink-restore.js` | After the encode | Hands the encode and the original to `restore-dynamic-hdr.sh`. Fails the flow if a needed restore fails, so a Dolby Vision original is never swapped for an HDR10-only copy. |
| `restore-dynamic-hdr.sh` | Called by `shrink-restore.js` | Puts Dolby Vision and HDR10+ back onto the NVENC output, which drops the dynamic layers. Exit 0 restored, 3 nothing to restore, 1 failed. |
| `shrink-frames.js` | After the restore step, before Compare Duration | Counts video packets in the original and the new file and fails if the new one has fewer. Catches truncated encodes that duration checks miss. |

The `.js` files are Tdarr "Custom JS Function" bodies. They are pasted into the flow by the script below, so edit them here and never in the Tdarr UI.

## Installing or updating the flow

```
scripts/tdarr-shrink-flow.py                      # create or update the flow
scripts/tdarr-shrink-flow.py --libraries test     # also create a scratch library on test clips
```

Run `scripts/tdarr-shrink-flow.py --help` for the rest. It is safe to re-run after editing a file here.

## Requirements

- The Tdarr container needs the NVIDIA GPU (reserved in `docker-compose.tdarr.yml`) and the HDR tools, which `scripts/tdarr-hdr-tools.sh` installs into `${COMMON_CONFIG}/tdarr/bin` and the compose file mounts at `/opt/hdr-tools`.
- `scripts/transcode.sh` runs the same restore recipe on the host and has the long explanation of why it works.

## Related

- `prometheus/rules/conversions.yml` and `grafana/provisioning/dashboards/conversions.json` track queue, failures and GPU use.
- `nuc-nodes/C2-Swarm-01/docker-compose.tdarr-node.yml` is the extra AMD worker.
