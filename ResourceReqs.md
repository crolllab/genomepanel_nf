# Resource requirements

Resource directives for every process in `modules/`, as actually configured.
`time`, `cpus`, `memory` and `maxForks` come from the `withName:` blocks in
`nextflow.config`; `errorStrategy` and `maxRetries` come from the process
definitions in `modules/`.

Memory written as `N GB × attempt` is a closure (`{ N.GB * task.attempt }`): the
request grows with each retry, so a task killed for running out of memory comes
back with more. A task that needs more than the ladder reaches should have its
base value raised rather than its retry count.

### Input resolution and reference indexing

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `SRAresolve` | 7d | 1 | 1 GB | — | `retry` | 6 |
| `SRAdownloadPE` | 7d | 1 | 2 GB × attempt | 10 | `retry` → **`ignore`** after attempt 5 | 6 |
| `SRAdownloadSE` | 7d | 1 | 2 GB × attempt | 10 | `retry` → **`ignore`** after attempt 5 | 6 |
| `SRAresolveHiFi` | 7d | 1 | 1 GB | — | `retry` | 6 |
| `SRAdownloadHiFi` | 7d | 1 | 2 GB × attempt | 10 | `retry` → **`ignore`** after attempt 5 | 6 |
| `ReportIgnoredSamples` | 1h | 1 | 1 GB × attempt | — | `retry` | 6 |
| `loadBAMs` | 1h | 1 | 1 GB × attempt | — | `retry` | 6 |
| `probeBAMSample` | 1h | 1 | 1 GB × attempt | — | `retry` | 6 |
| `filterReference` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `bwaIndex` | 1d | 1 | 16 GB × attempt | — | `retry` | 6 |
| `fastaIndex` | 1d | 1 | 2 GB × attempt | — | `retry` | 6 |
| `gatkIndex` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `pbmm2Index` | 1d | 4 | 16 GB × attempt | — | `retry` | 6 |

`SRAresolveHiFi` and `SRAdownloadHiFi` are `SRAresolve` and `SRAdownloadSE`
included under an alias for `--hifi_SRA_index` (PacBio HiFi, experimental).
`SRAresolveHiFi` publishes to `1_sra_downloads/hifi/` so that it does not
overwrite the Illumina accession lists. `SRAdownloadHiFi` raises both
sra-tools timeouts to 14400 s through `ext.prefetch_timeout` /
`ext.fasterq_timeout`.

### Read processing and mapping

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `trimSequencesPE` | 1d | — | 2 GB × attempt | 20 | `retry` → **`ignore`** after attempt 4 | 6 |
| `trimSequencesSE` | 1d | — | 2 GB × attempt | 20 | `retry` → **`ignore`** after attempt 4 | 6 |
| `bwaMap` | 7d | — | 8 GB × attempt | — | `retry` → **`ignore`** after attempt 7 | 6 |
| `samtoolsSort` | 1d | 1 | 2 GB × attempt | — | `retry` → **`ignore`** after attempt 7 | 6 |
| `addRG` | 1d | 1 | 4 GB × attempt | — | `retry` → **`ignore`** after attempt 7 | 6 |
| `pbmm2Map` | 7d | — | 24 GB × attempt | — | `retry` → **`ignore`** after attempt 7 | 6 |
| `hifiFlagstat` | 1d | 2 | 2 GB × attempt | — | `retry` → **`ignore`** after attempt 7 | 6 |
| `mergeRunBAMs` | 1d | 2 | 4 GB × attempt | — | `retry` → **`ignore`** after attempt 4 | 3 |
| `mergeRunBAMsBamInput` | 1d | 2 | 4 GB × attempt | — | `retry` | 3 |
| `dupRemoval` | 1d | 1 | 4 GB × attempt | — | `retry` → **`ignore`** after attempt 7 | 6 |
| `dupRemovalMergedBamInput` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `cleanupBAMs` | 1h | 1 | 256 MB | — | — | — |

`mergeRunBAMsBamInput` and `dupRemovalMergedBamInput` are the same processes as
`mergeRunBAMs` and `dupRemoval`, included under an alias so the `--bam_input`
path (several caller-supplied BAMs sharing one `@RG SM` tag) can run them a
second time, independently of the read-processing path's own merge/dedup step.
See gp_wf.nf.

### Variant calling

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `GATKHC` | 7d | 1 | 4 GB × attempt | 500 | `retry` on OOM (137/143/247) or 141; other failures retried once, then **`finish`** | 6 |
| `GenomicsDBImport` | 7d | 2 | 16 GB × attempt | 150 | `retry` on OOM (137/143/247), else **`finish`** | 6 |
| `GenotypeGVCFs` | 7d | 1 | 16 GB × attempt | 150 | `retry` on OOM (137/143/247), else **`finish`** | 6 |
| `MergeGVCFs` | 1d | 1 | 2 GB × attempt | — | `retry` | 6 |

### VCF post-processing

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `FilterVCFs` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `CleanVCFs` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `ConcatVCFs` | 7d | 1 | 2 GB × attempt | — | `retry` | 6 |
| `ConcatCleanVCFs` | 7d | 1 | 2 GB × attempt | — | `retry` | 6 |
| `PopGenVCF` | 7d | 1 | 1 GB × attempt | — | `retry` | 6 |

### Population genetics (opt-in)

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `PlinkPCA` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `PlinkRelationships` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `PlinkLDPrune` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |

### Copy-number variant calling (opt-in, `--cnv`)

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `CNVPreprocessIntervals` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `CNVAnnotateIntervals` | 1d | 1 | 4 GB × attempt | — | `retry` | 6 |
| `CNVCollectReadCounts` | 1d | 1 | 4 GB × attempt | 100 | `retry` → **`ignore`** after attempt 7 | 6 |
| `CNVFilterIntervals` | 1d | 1 | 8 GB × attempt | — | `retry` on OOM (137/143/247), else **`finish`** | 6 |
| `CNVContigPloidy` | 2d | 4 | 8 GB × attempt | — | `retry` on OOM (137/143/247), else **`finish`** | 6 |
| `CNVGermlineCaller` | 7d | 4 | 8 GB × attempt | 50 | `retry` on OOM (137/143/247), else **`finish`** | 6 |
| `CNVPostprocess` | 1d | 2 | 8 GB × attempt | 50 | `retry` on OOM (137/143/247), else **`finish`** | 6 |
| `CNVSummary` | 1d | 1 | 8 GB × attempt | — | `retry` on OOM (137/143/247), else **`finish`** | 6 |

All `CNV*` processes except `CNVSummary` run in `docker://broadinstitute/gatk:4.6.2.0`
rather than the biocontainers GATK image, which lacks the Python environment
(gcnvkernel) of the gCNV model steps. Memory of `CNVContigPloidy` and
`CNVGermlineCaller` scales with samples × bins (`--cnv_shard_bins` bins per
`CNVGermlineCaller` task).

### Summaries and reporting

| Process | Time | CPUs | Memory | maxForks | errorStrategy | maxRetries |
|---------|------|------|--------|----------|---------------|------------|
| `RSummarizingFASTP` | 1h | 1 | 1 GB × attempt | — | `retry` | 6 |
| `RSummarizingBWA` | 1h | 1 | 1 GB × attempt | — | `retry` | 6 |
| `RQualPlotting` | 24h | 1 | 16 GB × attempt | — | `retry` | 6 |
| `PipelineStatistics` | 4h | 1 | 1 GB × attempt | — | `retry` | 6 |

---

## Notes

### CPUs marked "—"

`trimSequencesPE`, `trimSequencesSE`, `bwaMap` and `pbmm2Map` set no `cpus`
directive, so they inherit the profile default: **4** under `-profile local`,
**8** under `-profile slurm`, **16** under `-profile local_highCPU`. `bwaMap`
passes this to `bwa-mem2 mem -t`, so the mapping thread count follows the
profile. `pbmm2Map` splits it between alignment (`-j`) and sorting (`-J`, a
quarter of the CPUs, at least one).

### Processes that give up instead of failing the run

Every per-sample step on the read path falls back to `ignore` once its retries
are exhausted. The task fails, the run continues, and the sample is **absent
from the final VCF** while the pipeline still reports success:

| Process | Gives up after |
|---------|----------------|
| `SRAdownloadPE`, `SRAdownloadSE`, `SRAdownloadHiFi` | attempt 5 |
| `trimSequencesPE`, `trimSequencesSE` | attempt 4 |
| `bwaMap`, `samtoolsSort`, `addRG`, `dupRemoval` | attempt 7 |
| `pbmm2Map`, `hifiFlagstat` | attempt 7 |
| `CNVCollectReadCounts` (sample left out of CNV calling only) | attempt 7 |
| `mergeRunBAMs` | attempt 4 |

A run dropped at `bwaMap`, `samtoolsSort` or `addRG` only removes the whole
sample if it was that sample's only run; with `--SRR_sample_map`, the sample's
other runs are still merged and called.

The `--bam_input` counterparts (`mergeRunBAMsBamInput`,
`dupRemovalMergedBamInput`) deliberately do **not** fall back to `ignore` (set in
`nextflow.config`): those BAMs are the caller's own, a failure means the input
needs fixing, and no ignored-sample report covers that path.

Steps that work on a genome segment or on the whole panel (`GATKHC`,
`GenomicsDBImport`, `GenotypeGVCFs`, `FilterVCFs`, `CleanVCFs`, the concat and
reference steps) never `ignore`. Dropping one there does not remove a sample
cleanly — it leaves a sample uncalled in one segment, or removes a segment for
every sample -- and nothing downstream would notice.

`cleanupBAMs` is the one exception: it only deletes BAMs once every variant
call has been made, so it uses plain `ignore`. A failed delete leaves the file
behind rather than aborting the run.

Dropped samples and runs are named in `<outdir>/1_sra_downloads/ignored_samples.txt`, split by the stage that dropped them, and in
the **Sample completeness** section of the HTML report, both written by
`ReportIgnoredSamples`. Check one of them before treating a run as complete.

`GenomicsDBImport` and `GenotypeGVCFs` retry **only** on out-of-memory exit
statuses (137, 143, 247); anything else is a GATK user error that a retry will
not fix (most commonly two gVCFs claiming the same sample name), and now
`finish` — not `ignore` — lets already-running tasks complete but stops the
workflow and reports failure, rather than dropping the interval from the
final VCF while reporting success (the 2026-09-04 lepus incident: 85 tasks
failed this way and were ignored 85 times).

An OOM kill does not always produce one of those statuses: GATK can die of a
secondary error instead (on 2026-10-04 a GenotypeGVCFs task that Slurm recorded
as `OUT_OF_MEMORY` exited 135, SIGBUS). These two processes, `RQualPlotting`
and the cohort-wide CNV steps (`CNVFilterIntervals`, `CNVContigPloidy`,
`CNVGermlineCaller`, `CNVPostprocess`) therefore compare the `oom_kill`
counter in the task's own cgroup (`memory.events`) before and after the main
command, and report any failure
that coincides with an OOM kill as 247 so it is retried with more memory.
Where that counter cannot be read (no cgroup v2), the original status is kept.

`GATKHC` follows the same rule, with two additions: exit 141 is retried too
(SIGPIPE in Nextflow's task wrapper when `/scratch` stalls as a task ends,
although the task itself succeeded), and any other failure gets one more
attempt before the run stops. Until v1.2.0 it retried everything: on
2026-11-24 a HaplotypeCaller crash that recurs at the same locus on every
attempt was retried six times at 4 → 28 GB, about 35 hours of compute, before
the run died anyway.

That crash is also why `GATKHC` runs Java with `-Xss256m` and
`OMP_STACKSIZE=256M`, and pins `--native-pair-hmm-threads` to the task's CPUs.
GATK's native (Intel GKL) PairHMM keeps its matrices on the calling thread's
stack, sized by read × haplotype length. With long reads (PacBio HiFi, ONT) at
loci that differ from the reference this can exceed the JVM's default 1 MB
thread stack, and the JVM dies of SIGSEGV with no error message: exit 245,
which is `-11` as the `gatk` wrapper reports it. 2 MB was enough at the loci
that failed; the stack is reserved address space, so the larger setting costs
no job memory.

### The SRA download retry loop

`SRAdownloadPE`/`SRAdownloadSE` also retry *inside* the task, independently of
Nextflow's `maxRetries`. Each Nextflow attempt runs up to 4 internal attempts
with backoffs of 10, 30 and 60 minutes (plus jitter), trying ENA first and
falling back to NCBI `prefetch` + `fasterq-dump`. Both sra-tools steps are
wrapped in a 3600 s `timeout`; raise it for unusually large accessions with
`ext.prefetch_timeout` / `ext.fasterq_timeout` in the process's `withName:`
block, as `SRAdownloadHiFi` does. A completed `.sra` is
kept between internal attempts so a failed extraction does not re-download it.

One Nextflow attempt can therefore take a couple of hours, most of it sleeping.

### Unused module

`modules/combine_gvcfs.nf` (`CombineGVCFs`) is not included by any workflow and
has no `withName:` block. It is dead code and is intentionally absent above.

### Keeping this file accurate

The tables were derived from the code, not written by hand, and they go stale as
soon as a `withName:` block or a process directive changes. When updating, read
the values back out of `nextflow.config` and `modules/*.nf` rather than editing
individual cells — the previous version of this file had drifted to the point of
listing the wrong memory for six processes and the wrong `maxRetries` for nearly
all of them.
