<!-- markdownlint-disable MD033 MD036 MD038 MD041 -->
<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-readme-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-readme-light.svg">
    <img src="assets/logo-readme-light.svg" alt="zebrac logo: a zebra's head whose stripes run out as benchmark bars, above the name zebrac" width="180">
  </picture>
</p>

<p align="center">
  <strong>Compare commands by time, memory, page faults and CPU counters, on Linux.</strong>
</p>

<p align="center">
  <em><strong>Z</strong>ig <strong>E</strong>xtended <strong>B</strong>enchmarking & <strong>R</strong>esource <strong>A</strong>nalysis (with memory <strong>C</strong>hecking)</em>
</p>

<p align="center">
  <a href="https://github.com/eneskemalergin/zebrac/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/eneskemalergin/zebrac/ci.yml?branch=main&amp;style=flat-square&amp;label=CI&amp;logo=githubactions&amp;logoColor=white" alt="CI status"></a>
  <a href="https://github.com/eneskemalergin/zebrac/releases/latest"><img src="https://img.shields.io/github/v/release/eneskemalergin/zebrac?style=flat-square&amp;label=release&amp;color=8B5CF6" alt="Latest release"></a>
  <a href="#quick-start"><img src="https://img.shields.io/badge/Linux-x86%20%7C%20x86__64%20%7C%20aarch64%20%7C%20riscv64-64748B?style=flat-square" alt="Linux on x86, x86_64, aarch64, and riscv64"></a>
  <a href="#build"><img src="https://img.shields.io/badge/Zig-0.16%20%7C%200.17-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Builds with Zig 0.16 and 0.17"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4B9D6E?style=flat-square" alt="MIT License"></a>
</p>

<p align="center">
  <a href="https://github.com/eneskemalergin/zebrac/releases/latest"><img src="https://img.shields.io/badge/download-binaries-0F766E?style=flat-square" alt="Download ready-made binaries"></a>
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/changelog-history-E05D44?style=flat-square" alt="Changelog"></a>
  <a href="#json-output"><img src="https://img.shields.io/badge/JSON%20output-schema%201-0066CC?style=flat-square" alt="JSON output, schema 1"></a>
  <a href="https://github.com/andrewrk/poop"><img src="https://img.shields.io/badge/fork%20of-poop-7C3AED?style=flat-square" alt="Fork of poop"></a>
  <a href="https://github.com/eneskemalergin/zebrac/issues"><img src="https://img.shields.io/badge/issues-GitHub-8B5CF6?style=flat-square" alt="GitHub issues"></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

zebrac runs your commands directly, without a shell, and reports wall time, peak memory, page faults, and five CPU counters for each. With two or more commands, it runs them in balanced rounds and shows how each one differs from the first.

It is a fork of [poop](https://github.com/andrewrk/poop) by Andrew Kelley. It adds page faults, warmup runs, sample limits, balanced rounds, command quoting, and JSON output.

```bash
zebrac 'gzip -c data.txt' 'zstd -c data.txt'
```

```text
Benchmark 1 (18 runs): gzip -c data.txt
  measurement         mean ± σ          min … max     outliers   change      95% range
  wall_time          501ms ± 19.7ms   478ms … 556ms    1  (6%)       0%
  peak_rss          1.84MB ± 131KB   1.69MB … 1.96MB   0  (0%)       0%
  minor_faults         210 ± 1.09       208 … 211      0  (0%)       0%
  cpu_cycles         2.01G ± 38.4M    1.97G … 2.10G    2 (11%)       0%
  instructions       2.20G ± 41.3     2.20G … 2.20G    1  (6%)       0%
  cache_references    274M ± 8.30M     264M … 295M     2 (11%)       0%
  cache_misses        549K ± 233K      219K … 1.10M    1  (6%)       0%
  branch_misses      23.1M ± 87.1K    22.9M … 23.2M    0  (0%)       0%
Benchmark 2 (18 runs): zstd -c data.txt
  measurement         mean ± σ          min … max     outliers   change      95% range
  wall_time         65.6ms ± 4.00ms  60.2ms … 73.5ms   0  (0%)   -86.9%   -87.4% … -86.5%
  peak_rss          15.9MB ± 241KB   15.6MB … 16.2MB   0  (0%)  +771.4%  +719.3% … +788.0%
  minor_faults       3.63K ± 0.98     3.63K … 3.64K    1  (6%)   +1635%   +1630% … +1639%
  cpu_cycles          231M ± 12.6M     220M … 272M     2 (11%)   -88.6%   -88.8% … -88.4%
  instructions        453M ± 44.7      453M … 453M     1  (6%)   -79.4%   -79.4% … -79.4%
  cache_references   23.1M ± 330K     22.1M … 23.5M    1  (6%)   -91.5%   -91.7% … -91.4%
  cache_misses       8.40M ± 126K     8.12M … 8.64M    2 (11%)   +1556%   +1241% … +1962%
  branch_misses      1.29M ± 7.37K    1.28M … 1.31M    0  (0%)   -94.4%   -94.4% … -94.4%
```

Here `zstd` takes 87% less time than `gzip` and more than eight times the memory, and both ranges are far from 0%. The numbers depend on the machine and the file.

## Quick start

zebrac runs on Linux. The CPU counters need `kernel.perf_event_paranoid` at 2 or lower, and virtual machines and containers often hide them. Without some or all of them, zebrac says why and reports the rest.

The [latest release](https://github.com/eneskemalergin/zebrac/releases/latest) has a ready-made static binary for each CPU type: `x86_64`, `aarch64`, `riscv64`, and `x86`. Download the archive for yours, unpack it, and run it. `SHA256SUMS` lists the checksums.

```bash
tar -xzf zebrac-*-linux.tar.gz
./zebrac ./app-old ./app-new
```

Or [build it](#build) with Zig. You pass one quoted command string per program, and the first one is the baseline. `zebrac --help` lists every option.

## How it samples

Commands run in rounds. Each round runs every command once, in a changing order. Warmup rounds come first and are not measured. Rounds go on until `--min-samples` and `--duration` are both reached, or until `--max-samples`. With several commands, the time budget is `--duration` times their number. A round is always finished, so every command gets the same number of samples. Equal limits give an exact count. A progress bar shows meanwhile, if stderr is a terminal.

zebrac waits only for the program it starts. Work that the program leaves in the background can overlap later samples, so let the program wait for it.

All runs share zebrac's standard input, warmups included. The first run that reads it uses it up, and later runs see its end. For a program that reads its input, use `--input FILE`: zebrac opens the file anew for every run, before the time starts.

`--prepare COMMAND` runs one more command before every run, warmups included, such as `rm -f out` for programs that write a file. It is not measured, but its time is part of the budget. If it fails, zebrac stops. It leaves the CPU caches cold, so a program of less than a millisecond gets a little slower. That is the same for every command, but compare saved times only when the preparation was the same.

## What it measures

- `wall_time`: from just before zebrac starts the program until that program exits. Starting it is part of the time, a fraction of a millisecond that is the same for every command. It makes the change between two very short programs look smaller.
- `cpu_time`, in the JSON only: the time on all CPU cores together, in the program and in the kernel, including children the program waited for. More than `wall_time` means that several cores worked at once.
- `peak_rss`: the maximum resident memory that Linux `wait4` returns. It is the largest single process among the program and the children it waited for, not their sum. Linux adds memory up in batches for each CPU core, so on a machine with many cores the value can be several hundred KB too low. A program of only a few pages can show 0. Take care when you compare programs of less than a few MB.
- `minor_faults` and `major_faults`: page faults without and with I/O, including those of children the program waited for. The table leaves `major_faults` out when every command has none. Starting a program adds about ten minor faults of zebrac's own. That number is the same for every command of one run, but can differ by one or two between runs, so compare fault counts within one run.
- `cpu_cycles`, `instructions`, `cache_references`, `cache_misses`, and `branch_misses`: CPU counters for user-mode work, as `perf stat -e cycles:u` counts it. Time in the kernel is part of `wall_time` but not of `cpu_cycles`.

Every run gets new counters, and zebrac refuses a count that does not cover the whole run. The two cache events are the CPU's generic ones. They usually count the last-level cache, but this differs between CPUs, so compare them only on the same machine. Counting makes every run a fraction of a millisecond longer, so compare very short programs only between runs with the same counters.

## How it compares

Later commands are compared with the first one inside every round, so a slow moment on the machine reaches both. `change` is the typical ratio of the two values: `+N%` means more of that measurement and `-N%` means less. It can differ from the ratio of the two printed means. Only for wall time does more always mean slower.

About 95 of 100 such `95% range`s hold the true change. A range that holds 0% shows no clear difference, and more samples make it narrower. It needs 6 samples, which is the default minimum, and it is not widened when several commands are compared. The change is the Hodges-Lehmann estimate of the logarithms of the ratios, and the range is that of the signed-rank test.

A change is `n/a` when a round has a zero, or when there are fewer than two samples. With one sample, σ is `n/a` too; in the JSON, `std_dev` is then 0.

For `n` sorted samples, `q1` and `q3` are the values at positions `n / 4` and `n - 1 - n / 4`, counted from zero with integer division. The median is the middle value, or the midpoint of the two middle values rounded down. Outliers lie more than 1.5 times `q3 - q1` outside the quartiles; they are counted, never removed. σ is the sample standard deviation, with divisor `n - 1`.

## Examples

```bash
# two builds; the first is the baseline
zebrac ./app-old ./app-new

# exactly 20 measured runs and 3 warmups per command
zebrac --min-samples 20 --max-samples 20 --warmup 3 ./app-old ./app-new

# a path with a space; the inner quotes must reach zebrac
zebrac "'./build/my app'" "'./build/my app' --release"

# programs that read standard input; every run gets the whole file
zebrac --input data.txt 'gzip -c' 'zstd -c'

# programs that write files; every run starts without them
zebrac --prepare "sh -c 'rm -rf out && mkdir out'" './pack-old out' './pack-new out'

# CI: no table, only JSON
zebrac --quiet --json ./ci-results.json './myapp'

# keep runs that exit with an error, and count them
zebrac --allow-failures './might-fail.sh' './baseline.sh'

# everything after -- is a command
zebrac --json -- './myapp'
```

## Quoting

Your shell handles zebrac's options. zebrac then splits each command string itself, so quotes that the command needs must stay inside that string:

- `foo bar`: two words, separated by any unquoted white space
- `'...'` and `"..."`: literal text, no escapes inside
- `\x`: outside quotes, takes the next character literally (`\\` gives `\`)
- `echo'hi'`: adjacent quote and text make one word (`echohi`)

`$VAR`, backticks, globs, pipes, and redirects stay plain text.

## JSON output

`--json` writes to `zebrac-results.json`, or to the path you name. Before a command, write `--json -- './myapp'`, so the command is not taken for a path. Use `--json=path` when the path starts with `-`.

zebrac checks the path before the first run and refuses one that names a program. It finishes the file next to its destination and then replaces the old one, so a failed write leaves the old file unchanged. The new file keeps the old one's permissions. A symlink at that path is replaced, not followed.

```bash
zebrac --json --duration 3000 './myapp'
jq '.results[0].wall_time.mean' zebrac-results.json
```

- The root has `schema_version`, `zebrac_version`, `config`, and `results`.
- Each result has `command`, `argv`, `sample_count`, `failed_sample_count`, and the metrics in nanoseconds, bytes, and counts.
- Each metric has `mean`, `std_dev`, `min`, `max`, `median`, `q1`, `q3`, `outlier_count`, `sample_count`, and `unit`.
- `config` has the options of the run. `input` and `prepare` are the path and the command given with those options, or `null`, and `max_samples_requested` is `null` unless the requested maximum was above the cap of 10,000.
- `ratios` in each result has `instructions_per_cycle` and `cache_misses_per_reference`. They divide the totals of all samples, and are `null` when there is nothing to divide by.
- A counter that the machine does not offer is `null` wherever its values would be.
- `compared_to_first` in each later result has the `change`, and the `low` and `high` end of its 95% range, for every metric. They are fractions: `0.02` is 2% more. A metric is `null` where the table shows `n/a`, and the first result has only `null`.
- JSON holds only UTF-8 text, so `--json` refuses a command with other bytes before anything runs.

`--samples` adds every measured sample. Each result gets a `samples` object with one list per metric, and with `position` and `exit_code`. Entry `i` of every list belongs to round `i`, so the lists of two commands pair up by round. `position` is the place of the command in that round. The root gets `collection`, with the number of `rounds` and `stopped_by` (`duration` or `max_samples`).

```bash
zebrac --json=r.json --samples ./app-old ./app-new
jq '.results[0].samples.wall_time' r.json
```

To compare tools on run time and peak memory together, [isocost](https://github.com/eneskemalergin/isocost) reads this JSON and draws speed and memory figures relative to a reference tool.

## Build

The same source builds with [Zig](https://ziglang.org/) 0.16.0 and 0.17.1. The ready-made binaries are built with 0.16.0.

```bash
git clone https://github.com/eneskemalergin/zebrac
cd zebrac
zig build
./zig-out/bin/zebrac --help
```

- `zig build` makes an optimized, stripped binary for this machine. For a Debug one, use `-Doptimize=Debug` with 0.16 or `-Doptimize=debug` with 0.17.
- `zig build test` and `zig build test-release` run the tests in Debug and ReleaseFast. `zig build ci` runs both and the format check, which needs 0.16.0.
- `zig build release` makes the binaries for all four CPU types, as `zig-out/<arch>-linux-zebrac`.

## Releasing

1. Set `version` in `src/help.zig` and add the section to `CHANGELOG.md`.
2. Commit on `main`, tag the commit `vX.Y.Z`, and push the tag.
3. [release.yml](.github/workflows/release.yml) runs CI, builds the four binaries, and opens a GitHub release with the archives, `SHA256SUMS`, and the changelog section.

## Compared to Hyperfine

[Hyperfine](https://github.com/sharkdp/hyperfine) is the usual cross-platform wall-clock tool. zebrac stays on Linux because it pulls perf counters and page-fault counts Hyperfine does not report. Hyperfine often shells out; zebrac execs argv directly (you can still run `sh -c '...'` as your command). With multiple inputs, Hyperfine sorts by time and lets you pick a reference; zebrac always compares with the first command.

Related: [poop](https://github.com/andrewrk/poop) (upstream), [perf](https://perf.wiki.kernel.org/) (kernel tooling underneath).

## License

MIT. See [LICENSE](LICENSE). The logo files in `assets/` that carry the Z of the Zig logo are licensed CC BY-SA 4.0, as [NOTICE](NOTICE) details.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

<p align="center"><em>
Cold gates swing in time,<br>
Cache and branch laid bare to see;<br>
Truth in every tick.
</em></p>
