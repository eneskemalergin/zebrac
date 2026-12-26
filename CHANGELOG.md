<!-- markdownlint-disable MD024 -->
# Changelog

All notable changes to zebrac are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project follows [Semantic Versioning](https://semver.org/). Until 1.0, any version may change the command line, the report, or the JSON output.

zebrac is a fork of [poop](https://github.com/andrewrk/poop). The versions from 0.3.0 to 0.5.0 are poop's own; zebrac's changes start at 0.5.1.

## [Unreleased]

### Added

- **Machines without CPU counters**: zebrac runs in virtual machines and containers too. It leaves out the counters that are missing and says why; in the JSON they are `null`.
- **A command before every run** (`--prepare COMMAND`): it can remove the files that a program writes, or restore those it changes. It runs before warmups too, and is not measured. If it fails, zebrac stops. The JSON names it as `prepare` in `config`.
- **Zig 0.17**: zebrac builds from source with Zig 0.17.1 as well as 0.16.0. Both builds report the same times, memory, and instructions. The ready-made binaries are still built with 0.16.0.

### Fixed

- **Stopped benchmarks**: the running program ends together with zebrac.
- **Unknown option**: the error is no longer followed by the whole help.

## [0.6.7] - 2026-12-19

0.6.7 can give every run the same input, and adds CPU time and two counter ratios to the JSON. The table and all existing JSON fields are the same as in 0.6.6.

One change needs action:

- **Use `--input FILE` in place of redirected input.** With `zebrac 'gzip -c' < data.txt`, only the first run sees the data, and it is usually a warmup. All measured runs then work on empty input.

### Added

- **Input for every run** (`--input FILE`): every run, warmups included, reads the file from its start. zebrac opens it before the time starts. The JSON names the file as `input` in `config`.
- **CPU time** (`--json`): `cpu_time` is a metric like the others, with its summary, its samples, and its comparison. It counts all cores together, so it shows whether a program does less work or only spreads it.
- **Counter ratios** (`--json`): each result has `ratios`, with `instructions_per_cycle` and `cache_misses_per_reference`.
  - Both divide the totals of all samples, so a short unusual run does not weigh as much as a long one.
  - A ratio is `null` when the command has no cycles or no cache references.

## [0.6.6] - 2026-12-08

0.6.6 puts less of zebrac into what it measures: programs start faster, small programs show their own memory, and a program measures the same by its name and by its full path. It also says why a CPU counter cannot be used. Instructions, faults, and the JSON format are the same as in 0.6.5.

Two changes need action:

- **Compare the times of very short programs only between files of the same zebrac version.** Every time is lower by a fraction of a millisecond, which matters for programs of a few milliseconds or less. The same holds for memory below 1 MB.
- **Update any script that reads large percentages from the table.** From 1000% on, a change has no decimal, and from 10,000% on it ends in a letter, as in `+546K%`.

### Changed

- **Start of a program** (`wall_time`): zebrac prepares the arguments, the environment, and the search through `PATH` before the time starts.
- **Memory of small programs** (`peak_rss`): zebrac needs less than half the memory it did. Before, every program below about 650 KB showed zebrac's memory instead of its own.
- **Denied counters**: the advice asks for `kernel.perf_event_paranoid` at 2 or lower and names the current value. The earlier advice was -1, which opens far more than zebrac needs, so you can set it back to 2. When the value is low enough already, zebrac names a container or a security policy as the possible cause.
- **Counter check**: zebrac opens the counters once before the warmups, so a machine without them costs no runs.
- **Help and README**: both are shorter. They also say that the two cache counters can count a different cache on another CPU, so compare them only on the same machine.

### Fixed

- **Program given by name**: the search through `PATH` was part of the measured time. The same program, once by name and once by full path, could show a clear difference of several percent.
- **Counter errors**: a counter that the CPU or a virtual machine does not offer is reported as such. Before, the message was only `Unexpected`, and other causes had misleading names such as `TooManyBreakpoints`.

## [0.6.5] - 2026-11-28

0.6.5 tells you how far to trust a comparison: next to each change, the table shows a range that very likely holds the true one. It can also save every measured sample. What zebrac measures is the same as in 0.6.4, but some medians, upper quartiles, and outlier counts come out differently, because their calculation was corrected.

Two changes need action:

- **Compare saved medians, upper quartiles, and outlier counts only between files of the same zebrac version.** All other values in the JSON keep their meaning.
- **Update any script that reads the table.** The columns `change` and `95% range` take the place of `delta`, and an outlier count can stand more than one space from its percentage.

### Added

- **Range of the change** (`95% range`): about 95 of 100 such ranges hold the true change, and a range that holds 0% shows no clear difference. It needs 6 samples.
- **Comparison in the JSON** (`compared_to_first`): each later command has the change and its range for every metric, as fractions. The JSON had no comparison before.
- **Raw samples** (`--samples`): together with `--json`, the file also holds every measured sample by round, with its position in the round and its exit code.

### Changed

- **Comparison** (`change`): commands are compared inside every round instead of by their means, so a slow moment on the machine reaches both and misleads less. A metric with a zero in any round shows `n/a`.
- **Table**: outliers, changes, and ranges line up by their digits.
- **Default samples** (`--min-samples`): the default minimum is 6 instead of 5, because the range needs 6. A lower `--max-samples` lowers it, so `--max-samples 3` works on its own.
- **Outlier note**: the note, and the highlight in the table, need at least two outliers in a metric.
- **One sample**: the table shows `n/a` for its spread. The JSON keeps 0.

### Fixed

- **Median**: with an even number of samples, it is the midpoint of the two middle values. Before, it was the upper one.
- **Upper quartile**: it was one position too high from 4 samples on. With 4 to 7 samples, a slow run was therefore never counted as an outlier.
- **Rounded values**: a value that rounds up keeps three digits, as in `10.0ms` and `1.00K`. Before, 9.996 ms showed as `10.00ms` and 999.7 as `1000`.
- **Lost results** (`--json`): an output path that cannot be written is refused before the first run. Before, the benchmark ran to its end and its results were lost.

## [0.6.4] - 2026-10-17

0.6.4 protects your programs and your results: `--json` no longer overwrites a program, and it writes its file even when something cannot be printed. What zebrac measures, how it summarizes the samples, and the JSON format are the same as in 0.6.3.

One change needs action:

- **Leave out `--json` for a command whose text is not valid UTF-8.** Together they now stop with an error before anything runs. Without `--json`, the command runs as before.

### Added

- **One-sample note**: when each command has only one measured sample, a note on stderr says that one sample cannot show spread.

### Changed

- **Help and README**:
  - All runs share one standard input, so only the first run that reads it gets the data. Both texts show how to give every run the same input.
  - The five CPU counters cover user-mode work only.
  - The README starts with an example report and the ready-made binaries.
- **Logo**: zebrac has a new logo, drawn for light and dark pages. The files that carry the Z of the Zig logo are licensed under CC BY-SA 4.0, as `NOTICE` explains.

### Fixed

- **Overwritten programs** (`--json`): zebrac refuses an output path that names a program, before anything runs. Before, `zebrac --json ./app-old ./app-new` took `./app-old` as the path and replaced that program with JSON.
- **Lost results** (`--json`): the file is written even when the table or a note cannot be printed, as in `zebrac --json=r.json ./app | head -1`.
- **Command text** (`--json`): `command` and `argv` are always text. Before, text that is not valid UTF-8 became a list of numbers.
- **Failed warmups**:
  - A command that crashes in a warmup is named together with its signal.
  - A command that fails in a warmup gets the same `--allow-failures` hint as in a measured run.

## [0.6.3] - 2026-09-30

0.6.3 aligns columns across command tables and clarifies what zebrac reports. Command syntax, statistical calculations, and JSON schema v1 are unchanged from 0.6.2.

Upgrades from 0.6.1 also receive the 0.6.2 measurement repairs: fresh perf counters per execution, saved samples kept out of later targets, and balanced equal-count sampling across commands.

### Fixed

- Result tables share column widths across commands and omit trailing padding after the final cell. Labels, values, units, statistics, and JSON remain unchanged.
- Help and README now explain that RSS and fault counts can include descendants the command waited for. RSS is a maximum, not total simultaneous process-tree memory; background work can still outlive the direct command.
- The perf-reset regression test now requires the expected failure instead of accepting an incorrect successful reset.

### Added

- Regression tests for complete result tables, shared columns, valid UTF-8 command text, quoting, empty arguments, nullable JSON configuration, progress widths, and color resets.
- Documentation of exact sample counts, median/quartile selections, sample standard deviation, failure reporting, and the existing single-sample zero-spread convention.
- Documentation of the JSON v1 defect that serializes invalid UTF-8 command bytes as arrays. Accepted commands and JSON behavior are unchanged.
- README link to isocost for speed and memory figures from zebrac JSON.

## [0.6.2] - 2026-08-10

0.6.2 is the precision repair I did not expect to need. Identical commands exposed plausible but wrong comparisons in 0.6.1: counters included earlier runs, saved samples affected later processes, and commands ran in separate blocks. Measured runs now get fresh counters, old samples stay out of later processes, and commands run in balanced, equal-count rounds.

Counter reuse and old samples entering later processes affected 0.5.5 through 0.6.1. Page-fault fields did not cause the memory bug, but their larger sample record made the RSS error grow faster.

I am least happy about the comparison stats. The old pooled range could look precise around a wrong result. For now, the table keeps per-command stats and a signed mean delta, but makes no statistical conclusion while I develop something I trust.

Zebrac still waits only for the direct command. Commands that start background work must wait for it themselves, and peak RSS is not total memory for the process tree.

### Changed

- Multi-command sampling: balanced complete rounds for warmups and measurements; exact fixed counts; one checked shared duration budget that stops after a complete round
- `--allow-failures`: the same bounded child-stderr capture and direct-child wait path for every run; saved failure details print after collection or before an error exit
- Comparison tables: signed mean delta only; per-command stats unchanged; `major_faults` shown for every command when any command reports a nonzero maximum

### Fixed

- Perf counters included earlier executions or events that ran for only part of a sample; each measured target now gets one complete counter group
- Stored samples and progress storage entered later targets; both now stay out of child processes
- Errors after target start could discard and repeat real work; they now stop collection, with target failures reported first
- Missing `wait4` data now stops the run; x86 uses the correct i386 layout instead of reading zero RSS and faults
- Duration overflow is rejected before target start, and the final repeated flag value controls behavior, notes, and JSON
- Comparisons with too few samples or a zero or near-zero baseline now show `n/a`
- Child waits no longer add 50 ms on older kernels or leave a target running after a wait failure; timing stops before cleanup
- Fast progress now draws its final frame and stays aligned at large run counts
- Benchmark headings preserve quoted argument boundaries and label one sample as `1 run`
- JSON replaces only after a complete write, keeps existing permissions, replaces symlink paths instead of their targets, and names failures

### Removed

- Pooled comparison ranges, the 1% warning rule, and the `!` / `*` comparison marks. (They will likely be back at some point, when I finish my research on some additional stats work.)

## [0.6.1] - 2026-08-06

Display and terminal polish: sampling and stats are unchanged, but what you see is more honest at the edges (unit labels before rounding mislabels a tier, `n/a` instead of `nan`/`inf`, progress bar tied to stderr TTY and resize). stderr outlier notes wait for several bad metrics, not one. Local `zig build` is one stripped ReleaseFast binary; four Linux arches build in CI and on tag release only.

### Changed

- stderr outlier `note:` requires at least two metrics at ≥10% outlier rate (tunable `outlier_rate_threshold_percent` and `outlier_note_min_metrics` in `main.zig`); per-metric outliers column and yellow highlight unchanged
- Progress bar: show when stderr is a TTY (not stdout); bar colors from stderr TTY detection; terminal width refreshed on each draw
- Default build is ReleaseFast (stripped, native only); CI matrix and tag release cross-build all four Linux targets with ReleaseFast; local `zig build release` is for tag workflow only (not preflight)

### Fixed

- Unit scaling promotes one tier before values round to `1000` in the table (`printNum3SigFigs` uses `{d:.0}` from 100 upward); applies to bytes/count (KB through TB) and wall-time (µs through hours)
- `printNum3SigFigs` renders non-finite values as `n/a` instead of `nan`/`inf` in the results table
- Read Linux perf counters as `u64` on every target, preserving perf-counter reads on 32-bit x86 where `usize` is only 32 bits

## [0.6.0] - 2026-06-28

### Added

- `failed_sample_count` per command in JSON `results[]` (always present); table header `(N runs, M failed)` when `M > 0`, else `(N runs)`; failed measured runs still contribute to means; warmup not counted
- `--` ends option parsing; operands after it are commands even when they look like flags
- `--json=<path>` as an alternative to `--json <path>`
- JSON `config.max_samples_cap` (always `10000`)
- Stderr hints when `--warmup 0` or any metric outlier rate is ≥10% (same `note:` block as clamp messages)
- CI: `check` runs fmt + tests; `build` matrix cross-compiles four Linux targets; tag push runs `release` workflow (binaries + CHANGELOG notes on GitHub Releases)

### Changed

- Results table unit columns: suffixes (`µs`, `KB`, `K`, …) are only the abbreviation; one space before `±` and `…`, then one space after (no extra padding spaces in the suffix slot)
- With `-f` / `--allow-failures`, `wall_time` ends when the child exits; draining stderr for failure notes happens after timing and is not included in `wall_time`
- Progress bar renders after each measured sample (not before spawn); terminal width is cached at bar init
- Piped stdout automatically skips the progress bar during sampling (same as `--quiet` for stderr animation); results table still prints unless `-q`
- CLI table row visibility uses comptime `measurementFieldMeta`; `major_faults` row still hidden when `max == 0`; JSON always emits all nine metrics
- `help.version`, README badge, and JSON `zebrac_version` aligned to `0.6.0`
- `zig build` adds `ci`, `preflight`, `cross`, and `release` (see README)
- `main.zig` refactors (sampling loop, table layout helpers, tests); behavior unchanged except table formatting notes above
- Simplified main README so it is less overwhelming and more useful for new users (might consider adding wiki docs later for more detailed usage and troubleshooting)

### Fixed

- Results table `±` and `…` columns stay aligned in plain and color modes after suffix layout change
- Check perf group `DISABLE` / `RESET` ioctl results; warn once per command and skip the measured sample instead of recording unreliable counters; abort the command after repeated ioctl failures
- Report a clear stderr hint when a perf counter read returns fewer than eight bytes (`ShortPerfRead`)
- Open perf group leader with `disabled=true` and child counters with `disabled=false` per `perf_event_open(2)`
- Under `-f`, only the first failing sample prints full stderr; later failures summarize as `N more failed samples` (stderr omitted)
- Under `-f`, reuse one stderr capture buffer per run instead of retaining each sample in the arena
- Under `-f`, after the first failure stderr note, later samples use `stderr: .ignore` and normal `child.wait` (no per-sample pipe drain); 1 MiB capture buffer allocated only if a failure note is needed
- CLI errors: invalid numeric flags use `requires a number`; spawn and JSON write failures print clear messages (no Debug stack traces)

## [0.5.6] - 2026-06-25

### Fixed

- Compare delta shows `0%` without a minus when means are equal; no compare CI on zero-diff; skips pooled half-width calc when `|diff%| < 1e-9`
- Reject `--min-samples 0` before spawn; same rule as `--max-samples`

### Changed

- `help.version`, README badge, and JSON `zebrac_version` aligned to `0.5.6`
- Help Comparison section documents σ vs delta `±`, zero-diff `0%`, and when `n/a` applies
- Help and README document `major_faults` table hide vs JSON always emit
- README Output semantics: CLI vs JSON v1 parity; JSON has no compare deltas
- README binary size (~290 KB ReleaseSmall x86_64) and CI instructions match `.github/workflows/ci.yml`

### Removed

- Skipped placeholder tests from `src/main.zig`

## [0.5.5] - 2026-06-24

### Added

- Progress bar layout tests in `src/progress.zig` (property checks, render smoke); CI runs them via a dedicated `build.zig` test target
- Results table alignment test for color mode (`escape_codes`)
- Page fault metrics: `minor_faults` and `major_faults` from child `rusage` (table, JSON, help)

### Changed

- Progress bar writes to **stderr**; results table stays on **stdout** (piped stdout is clean JSON/table only)
- Unit formatting uses one plain-text path; color applied via `Io.Terminal.setColor` only (no embedded ANSI in measured widths)
- Perf counter fds: one `perf_event_open` group per command (after warmup), not per sample, should reduce syscalls on fast benchmarks
- Child stderr: `.ignore` on measured runs by default; pipe and capture only with `--allow-failures`
- Compare deltas: show `n/a` when baseline mean is ~0 or sample counts are too low for a CI (no `nan`/`inf` in table)

### Fixed

- Progress bar usize underflow at 100% fill (ReleaseSmall could hang or corrupt the row)
- Progress bar erase in `--color never`: use EL (`\x1b[2K\r`) so the benchmark header is not left with stale bar characters
- Final progress frame renders at 100% before the bar is cleared
- Colored results table misalignment: `σ` / min / max columns drifted because ANSI bytes were counted as column width

## [0.5.4] - 2026-06-23

### Added

- `--version` flag; help text moved to `src/help.zig`
- JSON output: `schema_version`, `zebrac_version`, and `config` (sampling flags) alongside `results`

### Changed

- `--help` rewritten: metrics, sampling, quoting, poop credit, shorter missing-arg errors
- Sample limit validation: reject `min > max` and `max == 0` before run; clamp note on stderr
- Results tables print after all commands finish measuring (notes stay off stdout)
- Results table column alignment (`±`, `…` anchors; outliers/delta left-aligned under headers)
- Wall-clock display units: use `m`/`h` for long durations; drop `ks` suffix (hard to interpret)
- README Usage section aligned with `--help`

## [0.5.3] - 2026-06-01

### Added

- Unit tests and CI format check (`zig fmt --check`, `zig build test`)
- Actionable `perf_event_open` error messages
- Shell-like argv parsing: single quotes, double quotes, and backslash escapes outside quotes (`src/argv_parse.zig`)
- Fuzz tests for argv roundtrip and measurement invariants (`zig build test --fuzz`)
- `Measurement.StatsError` for empty samples or short scratch buffers

### Changed

- Default build uses **ReleaseSmall** with strip enabled; use `-Doptimize=Debug` for development
- `zig build release` and CI cross-builds use ReleaseSmall
- Tests compile in Debug for clearer failures
- Measurement stats API: `summarizeAll` / `summarizeField` with caller-owned scratch (removed `compute` wrapper)
- Sample stats reuse one arena scratch buffer per command (seven fewer alloc/free pairs)
- Heap-backed sample list and stderr capture (1 MiB cap) instead of large stack buffers

### Fixed

- Progress bar buffer deinit on exit
- Perf event fds closed on every sample iteration via `defer`
- Mean calculation uses `f64` accumulation so huge counter values cannot overflow `u64` in debug builds
- `getStatScore95(0)` no longer indexes before the t-table

## [0.5.2] - 2026-05-23

### Fixed

- Student's t-table values for df=28 and df=29 were swapped (2.045↔2.048)
- `printNum3SigFigs` printed exact integer values without decimals, losing a significant figure (e.g., 5.0 rendered as "5" instead of "5.00")
- Column alignment in measurement table was off by 2 to 47 characters due to stale magic constants; headers now properly align with data columns
- ANSI escape code overhead was double-counted in column width calculations, misaligning output regardless of color mode
- `NO_COLOR` and `CLICOLOR_FORCE` env vars with empty values were ignored; now any presence disables or forces color per spec
- Removed dead `prog_name` allocation (50 bytes per command, never used)
- Progress bar estimate guarded against division by zero on extremely fast commands

## [0.5.1] - 2026-05-08

### Added

- `--json [<path>]` output flag - writes structured results to a JSON file for CI and tooling
- `-i, --min-samples <n>` flag - set minimum samples per command (default: 5)
- `-a, --max-samples <n>` flag - set maximum samples per command (default: 10000)
- `-w, --warmup <n>` flag - run unmeasured iterations before sampling (default: 3)
- `-f, --allow-failures` flag - benchmark despite non-zero exit codes
- Better error messages when a command cannot be executed

### Changed

- Renamed from **poop** to **zebrac** (Zig Extended Benchmarking & Resource Analysis with memory Checking)
- Updated to Zig 0.16.0 (tracked master through 0.12.0, 0.15.0, 0.16.0)
- CI now cross-compiles for x86-linux, x86_64-linux, aarch64-linux, and riscv64-linux
- `build.zig` supports `-Dstrip` and `zig build release` for multi-target upstream binary releases
- Updated `.gitignore`
- README overhaul

### Fixed

- `--color` argument parsing regression

## [0.5.0] - 2024-09-06

### Added

- Show command stderr on failure

### Changed

- Updated to Zig 0.11.0
- Updated for latest Zig standard library
- Updated for latest breaking Zig changes (std.os -> std.posix)

## [0.4.0] - 2023-06-21

### Added

- Fancy progress bar - animated bar with spinner and estimated completion
- Metric prefix formatting - auto-scaling (ns/us/ms/s, bytes/KB/MB/GB, K/M/G/T for counts), limited to 3 significant figures
- `--color auto|never|ansi` flag to control color mode
- `-d, --duration <ms>` shorthand for sampling duration
- Print usage text on no or unrecognized arguments
- Show command stderr on failure (reverted after release)
- Improved CLI argument error messages
- `build.zig` release step for easy binary distribution

### Changed

- Use stdout instead of stderr for TTY detection
- Updated to Zig 0.11.0-dev.3771

## [0.3.0] - 2023-06-16

### Added

- **Hardware counters** - CPU cycles, instructions, cache references, cache misses, branch misses via `perf_event_open`
- **Wall time** measurement with nanosecond precision
- **Peak RSS** tracking per run via `getrusage`
- **Statistical analysis** - mean, standard deviation, min, max, median, Q1, Q3, outlier count (Tukey's fences)
- **95% confidence interval** with Student's t-test for significance between commands
- **Color-coded deltas** - first command is the reference; subsequent results show % difference with confidence interval
- **Multi-command comparison** - run N commands, compare all against the first
- **Configurable sampling duration** via `--duration <ms>` (default: 5000)
- **Outlier detection and reporting** with count and percentage
- **Progress indicator** - shows current run count
- **CI pipeline** via GitHub Actions
- **MIT license**
- `--help` flag with grouped Sampling and Output sections

[0.6.7]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.7
[0.6.6]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.6
[0.6.5]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.5
[0.6.4]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.4
[0.6.3]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.3
[0.6.1]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.1
[0.6.0]: https://github.com/eneskemalergin/zebrac/releases/tag/v0.6.0
