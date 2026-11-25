# CPU comparison: bl (Intel N95) vs p1 (Intel N100)

Goal: separate hardware differences from environment (clock limits, background load).
Method: read-only sampling plus openssl `speed` microbenchmarks. Nothing was stopped,
restarted, scaled, or reconfigured. Each host was measured once for each configuration, with a repeat of
the benchmark for both single and multi-core (see Uncertainty).

## Results

| Host | CPU | Single-core sha256, 16384 B | 4-thread sha256, 16384 B | Median clock during load | Max clock during load | Top CPU consumers during load |
|------|-----|-----------------------------|--------------------------|--------------------------|-----------------------|-------------------------------|
| bl | N95, 4 cores | 2,075,232 kB/s (repeat 2,074,480) | 6,669,276 kB/s (repeat 6,688,607) | 2.70 GHz | 2.70 GHz | None above 0%. The `top` snapshot read 0.0% for every process, including openssl, so it is not usable. |
| p1 | N100, 4 cores | 1,894,146 kB/s (repeat 1,940,839) | 5,727,132 kB/s (repeat 5,594,823) | 1.90 GHz | 2.90 GHz | Unavailable. The load snapshot also read 0.0% for every process. Before the load, `k3s-server` ran at 16.7% and `tailscaled` at 8.3%. |

Units are the openssl unit (kB/s). Divide by 1,000 for MB/s, or by 1,000,000 for GB/s.

Notes on the numbers:

- The "repeat" value is a second run of the same command on the same host, at a different time.
- The 4-thread value is the 16384-byte block only (`-bytes 16384`). A run with all block sizes timed out after 120 s on both hosts.
- The single-core values are taken with 10 s per run.
- Clock during load was sampled every ~2 s, for 4 cores, during a 15 s `openssl speed -multi 4` run. Each host gave 7 samples, so 28 readings. Min values: bl 1.60 GHz, p1 1.50 GHz. These are the first sample, taken before the governor ramped.
- Governor on both hosts: `powersave` with the `intel_pstate` driver. Turbo is enabled on both.

## Clock behaviour during load

- **bl** ramped to 2.70 GHz within about 2 s and held there for the rest of the run, on all 4 cores.
- **p1** ran at 2.90 GHz for the first ~6 s, then dropped to 1.90 GHz on all 4 cores and stayed there for the rest of the run, while openssl was still running.
- Throttle counters (`thermal_throttle/core_throttle_count` and `package_throttle_count`) read 0 on both hosts after the run. Package temperature on p1 was about 40 °C after the load. These counters only record thermal events, so they do not rule out a power limit (RAPL PL1). The RAPL limit read 0 on both hosts, so it could not be checked.
- The cause of p1's drop to 1.9 GHz is not established. The data is consistent with a power limit, but nothing here proves it.

## Answer

Per-core performance is not the same on the two hosts in this run, and the gap has two parts.

- **Single core: bl is about 7 to 10% faster** (2.075 vs 1.894 to 1.941 MB/s-class units, a 1.07 to 1.10 ratio). The p1 clock was not sampled during the single-core run, so this cannot be split into per-clock hardware difference and clock difference. If p1 ran at 2.9 GHz during that run, bl would be about 18% faster per clock. A lower p1 clock would widen that gap. This is arithmetic on an unsampled clock, not a measurement, so I would not call it a hardware finding from one run.
- **4 threads: bl is about 17% faster** (6.67 to 6.69 vs 5.59 to 5.73, a 1.17 ratio). This gap is larger than the single-core gap. Most of the extra gap fits the environment: p1's clock fell from 2.9 to 1.9 GHz under sustained load, and p1 had background k3s and tailscaled activity during the same window. bl held 2.7 GHz throughout.

So: the single-core gap is small and may be hardware, or may be the clock. The multi-core gap is mostly environmental. Clock behaviour (p1 drop under load) and background load (k3s, tailscaled) on p1 explain more of it than the chip does. The laptop cannot separate these further without a clock-locked run on each host.

## Uncertainty

- Each configuration was run once per host and repeated once more. The two readings differ by 0.3% (bl multi-core) to 2.4% (p1 single-core), which is the only noise estimate available. The variation across days, thermal states, or a longer run is not measured.
- Clock was sampled at ~2 s intervals over a short window. A short drop or spike between samples would be missed.
- The single-core clock was not sampled on either host, so per-clock comparison is not possible from this data.
- The load-time `top` snapshot was not usable, so the list of top consumers during load is unknown. Only the pre-load snapshot is valid.
- Results reflect sha256 only. Other workloads (integer, memory, or branchy code) may rank the hosts differently.
- Both hosts were at low temperature when measured, so these results do not cover sustained hours-long load.

## Commands used

- Environment: `uptime`, `lscpu`, cpufreq sysfs reads, `top -bn1 | head -15` on each host.
- Single core: `openssl speed -seconds 10 -multi 1 -bytes 16384 sha256` (rerun), and the full-block run `openssl speed -seconds 10 -multi 1 sha256`.
- Multi core: `openssl speed -seconds 10 -multi 4 -bytes 16384 sha256`, with a second run inside the load sample.
- Clock during load: `sleep 20 &` (timer only, no load), `openssl speed -seconds 15 -multi 4 -bytes 16384 sha256` in the foreground, with `scaling_cur_freq` read for cpu0 to cpu3 every ~2 s.
- Throttle and temperature: `thermal_throttle/*_count`, `/sys/class/thermal/thermal_zone*`, `intel_pstate/no_turbo` (read only).
