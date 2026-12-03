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

## Collect CPU hardware counters on ARM Linux

Use `--diagnostics hardware` for the same fixed-operation pass with a grouped
pair of user-space CPU cycles and retired instructions. The worker must start
with an affinity mask fully covered by one supported ARM CPU PMU. On Linux,
the devices' CPU masks are listed in
`/sys/bus/event_source/devices/armv8_pmuv3_*/cpus`.

```sh
taskset -c 0-3 .build/release/Benchmarks --diagnostics hardware \
    --filter reduce --operations 1000 -o hardware.json
```

Choose the CPU list for your machine. Keep worker threads within the initial
affinity throughout the run. The worker checks thread affinity before and
after the batch. The benchmark can narrow its affinity within this mask.
Hardware counts cover the worker's threads and exclude subprocesses. CPU time
still comes from the OS and can include the counter-control calls at the
edges of the batch.

The Linux kernel and host policy must allow process-local
`perf_event_open` hardware events. If the startup topology, permissions, or
observed thread affinity prevent collection, the result records the reason
and still includes resource evidence. Each hardware reading includes raw
counts and enabled and running time. When the kernel multiplexes an event,
the command and report flag the raw count. Both views leave derived
hardware ratios to the reader.
