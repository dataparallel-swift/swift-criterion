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
