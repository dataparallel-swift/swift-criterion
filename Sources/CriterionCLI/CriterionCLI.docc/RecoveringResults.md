# Recover benchmark results

Find completed measurements after collection or publication fails.

When a run fails, check stderr for the path to any recovered JSON. With
`-o results.json`, the command tries `results.partial.json` beside the
requested output. If that path is occupied, it tries `results.partial-2.json`
and successive numbers. Recovery preserves the requested output and existing
recovery files, including under `--force`.

Memory-only and diagnostics runs can publish incomplete evidence directly to
the requested output if they can create it as a new file. If that write fails,
look for the sidecar path on stderr.

Without `-o`, or if writing beside the output fails, the command tries a
uniquely named file in the system temporary directory. Move or copy the file
before the system cleans temporary storage. If that write also fails, copy
the JSON between the BEGIN/END markers on stderr.

The command exits nonzero even when it saves recoverable evidence. Use
`criterion report` to inspect the recovered file.
