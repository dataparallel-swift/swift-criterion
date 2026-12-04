# Collect process diagnostics

Measure CPU usage, page faults and scheduling activity for a fixed number of
benchmark operations.

```sh
swift run -c release Benchmarks --diagnostics resources \
    --filter reduce --operations 1000 -o diagnostics.json
criterion report diagnostics.json -o diagnostics.html
```

The command runs each selected occurrence in a fresh process. Filters select
individual occurrences, including members of comparisons. Use
`--diagnostics resources --list` to see the occurrence numbers before running,
or specify one with `--occurrence`. The default is one measured operation
after one warmup operation. For fast kernels, increase `--operations` so
the observation window is much longer than the cost and resolution of
reading the counters.

On Linux and macOS, the worker measures user CPU time, system CPU time, minor
page faults and total context switches around the operation batch. Setup,
warmup and teardown take place outside the window. The counters cover all
threads in the worker, including runtime activity during the batch. Parallel
CPU time can exceed elapsed time. The OS reports CPU time in microseconds, so
a short batch can report zero even when it did work. Read the raw totals
alongside the operation count and elapsed batch time.

The JSON describes each diagnostic worker independently. You can include
diagnostics alongside timing and memory files in one HTML report. Reports
display the evidence separately and saved-run comparisons use timing and
memory results. Diagnostics do not enter the timing estimator.

## Collect multiple profiles

Repeat `--diagnostics` to collect several distinct profiles with the same
selection, operation count and warmup. Each profile runs in its own fresh
workers, in the order you request it.

```sh
taskset -c 0-3 .build/release/Benchmarks --diagnostics cache --diagnostics branches \
    --filter reduce --operations 1000 -o profiles.json
criterion report profiles.json -o profiles.html
```

With two or more profiles, `-o` writes one bundle after the passes finish.
The report shows a table for each profile and offers one download of the
bundle. With one profile, the command writes a standalone diagnostics
document. `--list` lists the shared selection once.

A worker failure, timeout, interruption or invalid worker response stops
collection. The command prints completed records and exits nonzero. It
writes the incomplete evidence to `-o` if given, or recovers it to a
temporary file. The report identifies where the collection stopped. If the
bundle cannot be assembled, the command recovers validated profiles as
individual temporary files.

## Collect CPU hardware counters on ARM Linux

Use `--diagnostics hardware` for the same fixed-operation pass with a grouped
pair of user-space CPU cycles and retired instructions. The worker must start
with an affinity mask fully covered by one supported ARM CPU PMU. On Linux,
look for `armv8_*` or `armv9_*` devices under
`/sys/bus/event_source/devices` and check their `cpus` files.

```sh
taskset -c 0-3 .build/release/Benchmarks --diagnostics hardware \
    --filter reduce --operations 1000 -o hardware.json
```

Choose the CPU list for your machine. Keep worker threads within the initial
affinity throughout the run. The worker checks thread affinity before and
after the batch. Changes during the batch can escape these checks. The
benchmark can narrow its affinity within the mask. Hardware counts cover the
worker's threads and exclude subprocesses. CPU time comes from the OS and
can include the counter-control calls at the edges of the batch.

The kernel and host policy must allow `perf_event_open` hardware events
with thread-only inheritance (introduced in Linux 5.13). The PMU must
expose the `cpu_cycles` and `inst_retired` aliases in sysfs. A virtual PMU
can lack the aliases even when the kernel could open those raw events.
If a requirement is unmet, the result records the reason and still includes
resource evidence. Each hardware reading includes raw counts and enabled
and running time. The command and report flag a count when running time is
below enabled time. This can indicate multiplexing. Both views leave derived
hardware ratios to the reader.

## Investigate cache locality or branch prediction

Use `--diagnostics cache` to collect L1 data cache accesses
(`l1d_cache`) and refills (`l1d_cache_refill`). A refill can be served by
another cache or by memory. Use `--diagnostics branches` to collect retired
branches (`br_retired`) and retired branch mispredictions
(`br_mis_pred_retired`). Each profile opens its pair as one group and
applies the same CPU affinity requirements as `--diagnostics hardware`.
The selected PMU must expose both of the profile's event aliases in sysfs.

Compare counts under the same profile, processor, PMU, affinity and
workload settings. Record the operation count alongside the totals.
For a fully scheduled group with a positive denominator, refills per
L1 access can indicate changes in locality and mispredictions per
retired branch can indicate changes in predictability. These ratios
describe the PMU events in the worker window. Read the raw counts alongside
their scheduling time and the recorded CPU scope.
