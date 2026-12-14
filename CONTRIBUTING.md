# Contributing

Use GitHub issues to report bugs or propose changes. Use pull requests to submit
changes. Report suspected security vulnerabilities privately as described in
[SECURITY.md](SECURITY.md).

For a bug report, include the Criterion version or revision, `swift --version`,
the operating system and architecture, and steps to reproduce it. For measurement
issues, include the workload, build configuration, benchmark command and saved
result JSON if you can share it. Review saved results before attaching them.
They can contain local paths, command arguments and build or machine details.

Keep changes focused. Add tests for changed behavior and update the DocC guides
or examples when public usage changes. Run `scripts/preflight.sh` and the checks
relevant to the change. See the [development guide](docs/DEVELOPMENT.md) for
Linux and macOS validation and documentation builds.

Contributions to swift-criterion are submitted under the
[Apache License 2.0](LICENSE).
