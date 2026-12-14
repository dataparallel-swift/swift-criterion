# Criterion command-line tool

Export timing diagnostics, compose offline reports, and compare saved runs.

@Metadata {
    @TechnologyRoot
}

## Overview

Build the `criterion` executable with `swift build -c release --product criterion`.
Use `criterion --help` for available subcommands or `criterion help report` for
a subcommand's arguments and options.

The tool reads saved JSON. Plot specifications need no renderer. SVG and
interactive HTML charts use `vl-convert` 1.9.x. See <doc:ComposingReports>
for installation and renderer selection.

## Shell completion

With `criterion` on your `PATH` and Zsh completion initialized, load completions
for the current shell:

```sh
source <(criterion --generate-completion-script zsh)
```

The same flag generates completion for Bash and Fish. Generate a separate
script from each benchmark executable so its completions match its command name.

## Topics

- <doc:PlottingResults>
- <doc:ComposingReports>
- <doc:ComparingSavedRuns>
- <doc:GatingRegressions>
