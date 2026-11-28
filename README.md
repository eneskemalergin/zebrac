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
  <a href="#build"><img src="https://img.shields.io/badge/Zig-0.16.0-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Built with Zig 0.16.0"></a>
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
  measurement         mean ± σ          min … max     outliers    change       95% range
  wall_time          501ms ± 19.7ms   478ms … 556ms    1  (6%)        0%
  peak_rss          1.84MB ± 131KB   1.69MB … 1.96MB   0  (0%)        0%
  minor_faults         210 ± 1.09       208 … 211      0  (0%)        0%
  cpu_cycles         2.01G ± 38.4M    1.97G … 2.10G    2 (11%)        0%
  instructions       2.20G ± 41.3     2.20G … 2.20G    1  (6%)        0%
  cache_references    274M ± 8.30M     264M … 295M     2 (11%)        0%
  cache_misses        549K ± 233K      219K … 1.10M    1  (6%)        0%
  branch_misses      23.1M ± 87.1K    22.9M … 23.2M    0  (0%)        0%
Benchmark 2 (18 runs): zstd -c data.txt
  measurement         mean ± σ          min … max     outliers    change       95% range
  wall_time         65.6ms ± 4.00ms  60.2ms … 73.5ms   0  (0%)    -86.9%    -87.4% … -86.5%
  peak_rss          15.9MB ± 241KB   15.6MB … 16.2MB   0  (0%)   +771.4%   +719.3% … +788.0%
  minor_faults       3.63K ± 0.98     3.63K … 3.64K    1  (6%)  +1634.7%  +1630.3% … +1639.0%
  cpu_cycles          231M ± 12.6M     220M … 272M     2 (11%)    -88.6%    -88.8% … -88.4%
  instructions        453M ± 44.7      453M … 453M     1  (6%)    -79.4%    -79.4% … -79.4%
  cache_references   23.1M ± 330K     22.1M … 23.5M    1  (6%)    -91.5%    -91.7% … -91.4%
  cache_misses       8.40M ± 126K     8.12M … 8.64M    2 (11%)  +1555.6%  +1240.6% … +1962.2%
  branch_misses      1.29M ± 7.37K    1.28M … 1.31M    0  (0%)    -94.4%    -94.4% … -94.4%
```

Here `zstd` takes 87% less time than `gzip` and more than eight times the memory, and both ranges are far from 0%. The numbers depend on the machine and the file.

## Quick start

zebrac runs on Linux and needs `perf_event_open` (if counters fail, `--help` mentions `perf_event_paranoid`).

The [latest release](https://github.com/eneskemalergin/zebrac/releases/latest) has a ready-made static binary for each CPU type: `x86_64`, `aarch64`, `riscv64`, and `x86`. Download the archive for yours, unpack it, and run it. `SHA256SUMS` lists the checksums.

```bash
tar -xzf zebrac-*-linux.tar.gz
./zebrac ./app-old ./app-new
```

Or build it with [Zig](https://ziglang.org/) 0.16.0:

```bash
git clone https://github.com/eneskemalergin/zebrac
cd zebrac
zig build
./zig-out/bin/zebrac ./app-old ./app-new
```

You pass one quoted command string per program. With several commands, the first is the baseline and later ones show their change in the table. Warmups run first and are not measured. Zebrac then runs every command once per round in a changing order. Equal minimum and maximum sample limits give an exact count. With several commands, the time budget is `--duration` multiplied by the command count, and zebrac finishes the current round before stopping. Every command therefore keeps the same sample count. Flags and defaults: `zebrac --help`.

While samples run, a progress bar prints on stderr when stderr is a TTY (unless you pass `-q`). Piping stdout alone does not hide it. The results table still shows unless you use `--quiet`.

All command tables in one report share column widths, so the same fields line up across commands. A command with wider values can make the other tables wider too.

## What it measures

Nine fields per sample: `wall_time`, `peak_rss`, `minor_faults`, `major_faults`, and five perf counters (`cpu_cycles`, `instructions`, `cache_references`, `cache_misses`, `branch_misses`). Wall time starts just before zebrac starts the program and ends when that program exits. Starting it is part of the time, a fraction of a millisecond that is the same for every command. It makes the change between two very short programs look smaller. Each measured sample gets a new perf counter group. Zebrac rejects the counters unless the kernel reports that they ran for all of their enabled time. The counters cover user-mode work only: time in the kernel is part of `wall_time` but not of `cpu_cycles`. `perf stat -e cycles:u` counts the same way.

`peak_rss` is the maximum RSS returned by Linux `wait4`, converted from KiB to bytes. It can include descendants the command waited for; it is not total simultaneous process-tree memory. Memory inherited before `exec` can also set the high-water mark, so a program that needs less than about 1 MB shows the memory of its start instead. Fault counts can include waited-for descendants. Minor faults require no I/O; major faults require I/O.

Zebrac waits only for the program it starts. If that program starts background work, it must wait for the work before it exits. Otherwise the background process can overlap later samples. Waiting keeps that work inside the wall-time sample. Resource accounting and hardware counters need not cover the same processes or interval.

All runs share zebrac's standard input, warmups included. The first run that reads it uses it up, and later runs see its end. To give every run the same data, name the file in the command, or open it there: `zebrac "sh -c 'sha256sum < data.bin'"`. The shell is then part of what you measure.

`major_faults` drops out of the printed tables only if every command reported zero. JSON always keeps it. Each metric gets mean, σ, min, max, quartiles, and an outlier count. With two or more commands, each command keeps its own samples and summary.

Later commands are compared with the first one inside every round, so a slow moment on the machine reaches both. `change` is the typical ratio of the two values: `+N%` means more of that measurement and `-N%` means less. It can differ from the ratio of the two printed means. Only wall time maps directly to slower or faster.

`95% range` tells how far to trust the change: about 95 of 100 such ranges hold the true change. When the range holds 0%, the runs show no clear difference, and more samples make it narrower. A range needs 6 samples, which is the default minimum. It is not widened when several commands are compared. If any command has fewer than two samples, every table shows `n/a`, and so does a metric with a zero in any round. The center is the Hodges-Lehmann estimate of the logarithms of the ratios, and the range is that of the signed-rank test.

For `n` sorted samples, `q1` and `q3` are the values at positions `n / 4` and `n - 1 - n / 4`, counted from zero with integer division. The median is the middle value; an even count takes the midpoint of the two middle values, rounded down. `[10, 20, 30, 40]` gives `q1 = 20`, `median = 25`, and `q3 = 30`. Outliers lie more than 1.5 times `q3 - q1` outside the quartiles; they are counted, never removed. Standard deviation uses the sample formula with divisor `n - 1`.

One sample cannot estimate spread. The table shows `n/a` for it, `std_dev` in the JSON is 0, and a note on stderr says so. A zero outlier count in a small sample does not establish stability.

Zebrac starts your program directly without `/bin/sh`. Paths with spaces need quoting ([below](#quoting)).

## Examples

```bash
# two builds; the change compares the second command with the first
zebrac ./app-old ./app-new

# exactly 20 measured runs and 3 unmeasured warmups per command
zebrac --duration 0 --min-samples 20 --max-samples 20 --warmup 3 ./app-old ./app-new

# spaced executable path; inner quotes must reach zebrac
zebrac "'./build/my app'" "'./build/my app' --release"

# stop sampling after ~2s of wall time (still honors --min-samples)
zebrac --duration 2000 'curl https://example.com'

zebrac --warmup 10 --min-samples 20 './myapp'

# CI: no table, write JSON
zebrac --quiet --json ./ci-results.json --duration 5000 './myapp'

# keep sampling when exit code != 0; count failed measured runs
# after collection, print the first measured failure's stderr per command
# report later measured failures as a count; exclude warmup failures
zebrac -f './might-fail.sh' './baseline.sh'

# operand looks like a flag; everything after -- is the command
zebrac -d 500 -- '/bin/true --version'
```

## Quoting

Your shell handles zebrac's flags. Each command string is split again inside zebrac before exec. Quotes needed by the command must remain inside that string:

- `foo bar` - two words; unquoted spaces, tabs, newlines, carriage returns, form feeds, and vertical tabs separate words
- `'...'` and `"..."` - literal text, no escapes inside
- `\x` - outside quotes, takes the next character literally (`\\` -> `\`)
- `echo'hi'` - adjacent quote and text glue into one word (`echohi`)

No `$VAR`, backticks, globs, pipes, or redirects.

## JSON output

`--json` writes summaries to `zebrac-results.json` by default. When it comes before the command, use `--json -- './myapp'` so the command is not mistaken for a path. zebrac refuses a path that names a program. Use `--json=path` when the path starts with `-`.

Zebrac checks the destination before the first run, so a mistyped path costs no benchmark. It finishes the JSON in the destination directory before it replaces the requested path. If writing fails, an existing regular file stays unchanged. A successful replacement keeps that file's permissions. The destination path itself is replaced, so a symlink at that path is not followed.

The CLI table scales numbers (ms, KB) and compares commands. JSON keeps raw units (nanoseconds, bytes, counts). It always includes `major_faults` even when the table hid that row. Under `-f`, JSON has `failed_sample_count`; the table shows `(N runs, M failed)` when M > 0.

```bash
zebrac --json --duration 3000 './myapp'
jq '.results[0].wall_time.mean' zebrac-results.json
jq '.results[0].major_faults.mean' zebrac-results.json
```

```python
import json
data = json.load(open("zebrac-results.json"))
print(data["results"][0]["minor_faults"]["mean"])
```

Each result has `sample_count`, `failed_sample_count`, `argv`, and the nine metrics above. Each metric object carries `mean`, `std_dev`, `min`, `max`, `median`, `q1`, `q3`, `outlier_count`, `sample_count`, `unit`. Root also has `schema_version`, `zebrac_version`, and `config` (duration, sample limits, warmup, `allow_failures`, `max_samples_cap`, and nullable `max_samples_requested`).

`max_samples_requested` is always present: it is `null` unless the requested maximum was clamped. `command` and each `argv` entry are always strings. A JSON string cannot hold text that is not UTF-8, so `--json` refuses such a command before anything runs. The command still runs without `--json`.

Every result also has `compared_to_first`. It is `null` for the first command. For a later one it holds, for each metric, the `change` against the first command and the `low` and `high` end of its 95% range, as fractions: `0.02` is 2% more. A metric is `null` where the table shows `n/a`, and `low` and `high` are `null` with fewer than 6 samples.

```bash
jq '.results[1].compared_to_first.wall_time' zebrac-results.json
```

`--samples` together with `--json` adds every measured sample to the same file. Each result gets a `samples` object with one list per metric, and with `position` and `exit_code`. Entry `i` of every list belongs to round `i`, so the lists of two commands pair up by round. `position` is the place of the command in that round. Warmups are not included. The root gets `collection`, with the number of `rounds` and `stopped_by` (`duration` or `max_samples`).

```bash
zebrac --json=r.json --samples ./app-old ./app-new
jq '.results[0].samples.wall_time' r.json
```

To compare tools on run time and peak memory together, [isocost](https://github.com/eneskemalergin/isocost) reads this JSON and draws speed and memory figures relative to a reference tool, with a Markdown report and a JSON summary.

## Build

[Zig](https://ziglang.org/) 0.16.0.

```bash
git clone https://github.com/eneskemalergin/zebrac
cd zebrac
zig build
./zig-out/bin/zebrac --help
```

Default `zig build` installs one stripped ReleaseFast binary to `zig-out/bin/zebrac` (native arch only). Debug: `zig build -Doptimize=Debug`. `zig build test` runs Debug tests; `zig build test-release` runs the same tests in ReleaseFast. Before a tag, run `zig build preflight` (fmt + both test modes). CI cross-builds all four Linux targets on every push; tag push also runs `zig build release` for tarballs (`zig-out/{arch}-linux-zebrac`).

## Releasing

1. Bump `version` in `src/help.zig` and add a `CHANGELOG.md` section.
2. Commit on `main`, then tag and push: `git tag v0.6.5 && git push origin v0.6.5`
3. [release.yml](.github/workflows/release.yml) runs CI, builds all four Linux targets, packages `zebrac-<tag>-<arch>-linux.tar.gz` plus `SHA256SUMS`, and opens a GitHub Release with the matching CHANGELOG section as release notes.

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
