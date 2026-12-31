# zround

Zero-dependency Java scripts that show whether one change made a project faster or smaller, without making anything else worse. `zround` measures the project before and after the change in turn, on the same machine, and keeps a log of what was expected, measured and decided.

| Script | Does |
|---|---|
| `zround` | leads through a round, compares releases, and calls the other two |
| `zcompare` | compares measurements, and decides what counts as better or worse |
| `zprofile` | shows with JDK Flight Recorder which methods cost the most time and memory |

## A Round

A round is one change. Run it in the folder of the project, starting from the last commit:

```bash
zround start "Resolve columns once" "select by key"
```

1. `start` runs all tests, profiles the named workload, and adds an entry to `benchmarks/rounds.md`.
2. Replace `open` behind `Expectation:` in that entry. Then change the code.
3. `zround check` runs all tests, measures both sides in turn, and adds the comparison and a new profile to the entry.
4. Replace `open` behind `Decision:` with kept or discarded, and why. Then commit the change together with the log.

- `check` needs the expectation first, so the result cannot shape it. The next `start` needs the decision.
- Leave the machine alone while it measures: other load distorts the result.
- A metric among many can seem worse by chance. `zround confirm "insert"` measures one workload alone, four times on each side.
- Another `check` of the same change adds measurements. A different change starts over.

## Releases

A comparison with the last release shows a sudden loss, but not a slow one: many small losses each pass as noise. So `zround release` also compares with an anchor, an older release that stays the same:

```bash
zround anchor     # once: take the newest release as the anchor
zround release    # before each release
```

- `release` downloads both JARs from the GitHub releases of the project, and keeps the metrics as `benchmarks/<version>.tsv`. Set `version.txt` first.
- When the project has become much better than the anchor, it could get worse again unnoticed. `release` tells you, and `zround anchor` moves the anchor after the release.
- Moving the anchor accepts every small loss since the earlier one. `zround anchor` lists them, and refuses when a loss is beyond the limit.
- To compare with other JARs, name them: `zround release last.jar anchor.jar`.
- Speeds compare only on the same machine and JDK, sizes compare well everywhere. Each file names its environment.

## Exit Codes

| Exit code | Meaning |
|---|---|
| 0 | nothing got worse |
| 1 | something got worse |
| 2 | it cannot go on, for example because a test fails |
| 3 | a trial, which proves nothing |

A change counts from 10 % on, and for sizes from 64 KB on. When the ranges of both sides overlap, the change is unclear.

`--trial` measures once and without warm-up. It works with `check` and `release`, to try the scripts and not the project, and nothing of it gets into `benchmarks`.

`zround` commits nothing and takes no change back. Everything but the log and the metrics is in `target/rounds` and `target/releases`, which it keeps out of git.

## The Benchmark

Only the project knows what is worth measuring, so it brings its own benchmark: one script in its folder with a name that ends with `Bench`. Start with a copy of [`templateBench`](templateBench), named after your project:

```bash
cp ../zround/templateBench ./shopBench
```

Set the JAR in its first line, import your classes, and replace the workloads. `zround` needs this from it:

| Call | Prints |
|---|---|
| `--tsv` | `# Measured: …`, a line with how often it measured, then the header and one line for each metric, separated by tabs |
| `--tsv --trial` | the same, measured once; the first line then starts with `# Measured: trial` |
| `--only <name> --seconds <n>` | a last line that ends with `<number> operations per second` |
| `-help` | the names of the workloads, one on each line, the first behind `Names:` |

- A metric has seven fields: `benchmark`, `metric`, `unit`, `better` (`higher` or `lower`), `median`, `lower quartile`, `upper quartile`. For a size, the unit is `bytes`.
- `zprofile` counts only what runs in a method named `rate` of the benchmark, so the preparation stays out of the profile.
- [`zdbBench`](https://github.com/AdamBien/zdb/blob/main/zdbBench) is a larger example, with sizes, memory and several table sizes.

## Installation

Requires Java 25, git, and [zunit](https://github.com/AdamBien/zunit) on the PATH.

```bash
git clone https://github.com/AdamBien/zround
cd zround
chmod +x zround zcompare zprofile
for script in zround zcompare zprofile; do sudo ln -s "$(pwd)/$script" /usr/local/bin/$script; done
```

The project needs sources in `src/main/java` or `src`, and zunit tests in `src/test/java` or `test`. The name of the JAR comes from `.zb`, the address of the releases from the git remote `origin`. Other dependencies are not supported.

## References

- [zfix](https://github.com/AdamBien/zfix) — Proves that a test catches a bug and that the fix removes it
- [zunit](https://github.com/AdamBien/zunit) — Zero-dependency test runner
- [zb](https://github.com/AdamBien/zb) — Zero-dependency Builder
- [zcl](https://github.com/AdamBien/zcl) — Zero-dependency Colour Logger
