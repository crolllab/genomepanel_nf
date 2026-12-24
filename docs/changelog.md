# Changelog

## v1.2.2 — 2026-12-25

### Fixes

- **`FilterVCFs` and `CleanVCFs` no longer crash at random when many jobs share a node.** `gatk IndexFeatureFile` was the one GATK command still running without `-XX:-UsePerfData`. Java processes in different containers could then overwrite each other's performance-counter file in `/tmp/hsperfdata_<user>/` and die with a SIGBUS (exit 250). Affected tasks succeeded when retried, so results are not affected. The option is now set for every GATK command, and for the Picard commands (`gatkIndex`, `addRG`, `dupRemoval`), which had the same gap.

### Changes

- Resuming a run started with an earlier version (`-resume`) repeats the Picard steps and everything after them, because their commands changed.

---

## v1.2.1 — 2026-12-01

### Fixes

- **HaplotypeCaller no longer crashes on long reads.** With PacBio HiFi data, GATK's native PairHMM could overflow the Java thread stack at loci that differ from the reference, and GATK died without an error message (exit 245) at the same place on every retry. `GATKHC` now runs with a 256 MB thread stack.
- **`GATKHC` stops retrying failures that will not go away.** Out-of-memory kills are still retried with more memory; any other failure is retried once, then stops the run with the GATK error.
- **Runs in the wrong accession list are skipped.** A non-PacBio run (e.g. Oxford Nanopore) in `--hifi_SRA_index`, or a PacBio/Nanopore run in `--SRA_index`, is skipped with a warning instead of being mapped as the wrong data type. `NCBI_download_urls.tsv` gains a `Platform` column.
- **Short SLURM partitions are caught at startup.** A job asking for more walltime than its partition allows stays pending forever. The pipeline now checks the partition's limit with `sinfo` and stops with an explanation.

### New features

- **`--slurm_max_time`** caps every task's walltime, for partitions with a limit under 7 days.

### Changes

- PacBio HiFi input is no longer labelled experimental.
- Requires Nextflow 24.04 or later.

---

## v1.2.0 — 2026-10-30

### New features

- **Copy-number variant calling (`--cnv`).** The duplicate-marked BAMs of all short-read samples go through GATK's germline CNV workflow (gCNV) in cohort mode, with the panel itself as the cohort, so no panel of normals is needed. Results are in `11_cnv/`:
  - per-sample segments (`cnv_segments.tsv`, plus GATK's per-bin and per-segment VCFs);
  - per-gene copy numbers from a GTF/GFF3 annotation (`--cnv_gene_annotation`: `cnv_genes.tsv`, `cnv_genes_long.tsv`);
  - per-contig ploidy, which shows aneuploidy and accessory chromosomes (`cnv_contig_ploidy.tsv`);
  - a per-sample summary;
  - optionally, a bin × sample matrix (`--cnv_bin_matrix`).

  The options are `--cnv_bin_length`, `--cnv_gene_feature`, `--cnv_contig_ploidy_priors`, `--cnv_exclude_intervals`, `--cnv_max_copy_number`, `--cnv_min_mapq`, `--cnv_min_qs`, `--cnv_shard_bins` and `--cnv_gc_correction`.
- **gCNV settings tuned for whole-genome panels.** `GermlineCNVCaller` runs with the GATK-SV whole-genome settings, adjusted for panels, and `FilterIntervals` keeps bins unless more than 90% of samples have almost no reads in them. GATK's own defaults miss deletions carried by many samples. GC-bias correction in the model is off by default (`--cnv_gc_correction`). See [Model settings](configuration.md#model-settings).

### Changes

- **PacBio HiFi samples are left out of CNV calling.** With `--bam_input`, this covers any sample with a `PL:PACBIO` or `PL:ONT` read group. gCNV counts read starts per bin, so long-read coverage cannot share the short-read model.
- Options given through `ext.args` for `CNVFilterIntervals` and `CNVGermlineCaller` replace the pipeline's own value for that option.

---

## v1.1.2 — 2026-10-06

### New features

- **PacBio HiFi input.** `--hifi_reads` (local FASTQ) and `--hifi_SRA_index` (SRA/ENA accessions) add HiFi runs, mapped with pbmm2 and merged with Illumina runs of the same sample. Treat indel calls in samples with HiFi data with caution.

### Fixes

- **Out-of-memory kills are always retried.** `GenomicsDBImport`, `GenotypeGVCFs` and `RQualPlotting` now detect an OOM kill from the task's cgroup, so it is retried with more memory even when GATK exits with an unexpected status (e.g. 135).
- **HTML report works with `--call_invar_sites`.** Invariant sites no longer break the variant-quality plots.

### Changes

- **SRA download timeouts can be set per process** via `ext.prefetch_timeout` / `ext.fasterq_timeout`.

---

## v1.1.1 — 2026-09-18

### Fixes

- **A retried task no longer finds its input already deleted.** Each read-processing step (`trimSequencesPE/SE`, `bwaMap`, `samtoolsSort`, `addRG`, `mergeRunBAMs`, `dupRemoval`) used to delete its input at the end of its own script. When the script succeeded but the task was still reported as failed — as happened on 2026-09-18, when storage stalls made Nextflow's job wrapper exit 141 after `addRG` had finished — every retry failed with `Cannot read non-existent file` and the run aborted. Intermediates are now deleted by the workflow, only after Nextflow has accepted the task's output, and only inside the work directory.
- **`--bam_input` no longer deletes the caller's BAMs.** When several input BAMs shared one `@RG SM` tag, `mergeRunBAMs` deleted the original files after merging them.
- **Samples no longer wait for the whole panel before duplicate marking.** Grouping runs by sample (to merge runs of one sample) held every sample until the last one in the run had finished `addRG`, so duplicate marking and HaplotypeCaller could not start until all mapping was done. Each sample's expected run count is now known from the resolved inputs, and a sample is released as soon as its last run is read-group tagged. A sample whose run was dropped along the way is still released, with the runs that made it, once `addRG` has finished for everyone.
- **`samtoolsSort` fails on a truncated SAM instead of writing a truncated BAM.** A failing `samtools view` in the `view | sort` pipe previously went unnoticed.

### Changes

- **Runs of the same sample are merged before duplicate marking.** Several runs mapped to one sample with `--SRR_sample_map`, or several `--bam_input` files sharing one `@RG SM` tag, used to produce one gVCF each, which `GenomicsDBImport` rejects as a duplicate sample. They are now merged (new `mergeRunBAMs`) and duplicate-marked together, giving one gVCF per sample. With `--bam_input`, the sample name now comes from the BAM's `@RG SM` tag (new `probeBAMSample`), not the filename. `--SRR_sample_map` accepts an optional third `Library_ID` column and ignores a leading UTF-8 BOM.
- **GATK errors in `GenomicsDBImport` and `GenotypeGVCFs` stop the run.** They used to be ignored, which could report success with intervals missing from the final VCF. Out-of-memory exits are still retried.
- **The work directory is only deleted after a clean run.** `cleanup = true` is replaced by a check that deletes it only when no task failed or was ignored; otherwise it is kept for inspection and `-resume`.
- **Higher HaplotypeCaller concurrency on SLURM.** `GATKHC` `maxForks` 150 → 500, `executor.queueSize` 300 → 500 and `submitRateLimit` 240 → 500 per minute, so the queue keeps a pending backlog.
- **Mapping and BAM processing drop a failing sample instead of aborting the run.** `bwaMap`, `samtoolsSort`, `addRG`, `mergeRunBAMs` and `dupRemoval` now fall back to `ignore` once their retries are exhausted, like downloading and trimming already did. `ignored_samples.txt` and the HTML report gained *Failed during mapping* and *Failed during duplicate marking* sections. `cleanupBAMs` now ignores its own failures.

---

## v1.1.0 — 2026-09-01

### New features

- **Optional PLINK 2 analyses on the population-genetics VCF.** `--plink_pca` computes a PCA (eigenvectors and eigenvalues), `--plink_relationships` produces GRM and KING relatedness matrices, and `--plink_ld_prune` writes an LD-pruned variant set. Results are published to `9_plink/`.
- **`--help`.** `nextflow run main.nf --help` prints the full parameter list.
- **Multiple input locations.** `--reads` and `--bam_input` accept several patterns separated by a semicolon, e.g. `--reads '/data/runA/*_{1,2}.fq.gz;/data/runB/*_{1,2}.fq.gz'`. A comma cannot be used, as it already means alternation inside a glob.

### Changes

- **All parameters and input files are validated before any task is submitted.** The new `validate_params` module reports every problem in a single block instead of failing partway through a run, and the startup banner gained a `Resolved inputs` section listing the read pairs, BAM files and accessions actually found. All input channels use `checkIfExists`, and both BAM index naming conventions (`sample.bam.bai` and `sample.bai`) are accepted.
- **Outputs are reorganised into numbered directories** following the order of the pipeline: `1_sra_downloads/`, `2_reference/`, `3_fastq_stats/`, `4_bwa_mapping/`, `5_bam_files/`, `6_gvcf_files/`, `7_variants/`, `8_popgen_vcf/`, `9_plink/` and `10_reports/`.
- **`--workdir` removed.** It was never used; set the work directory with Nextflow's own `-work-dir`.
- **Nextflow 26 language compatibility.** The pipeline parses cleanly under the strict language parser that became the default in Nextflow 26.04. Constructs it no longer accepts — `switch`, C-style `for`, `while`, `++`/`--` and assignments inside expressions — have been rewritten, and every deprecation warning (implicit closure parameters, `Channel` in place of `channel`, unused closure parameters) is resolved. `nextflow lint` reports no errors and no warnings.

### Improvements

- **Samples dropped during a run are now reported.** Downloading and trimming fall back to an `ignore` strategy once their retries are exhausted, so a failed sample used to disappear silently. The new `ReportIgnoredSamples` process names them in `1_sra_downloads/ignored_samples.txt` and at the top of `pipeline_report.html`.
- **More robust SRA downloads.** A completed `.sra` is reused across retries instead of re-fetched, `prefetch` and `fasterq-dump` timeouts were raised from 10 to 60 minutes, timeouts are distinguished from other failures in the log, `--NCBI_API_key` is now passed to the E-utilities queries, and `SRAresolve` stops the run if no accession resolves to a sequencing run.

---

## v1.0.11 — 2026-07-06

### Changes

- **Samtools and Picard no longer filter out reads before variant calling.** `samtoolsSort` no longer discards alignments below MAPQ 10, and `dupRemoval` now only marks duplicates (`REMOVE_DUPLICATES false`) instead of removing them. All reads are retained in the BAM files.

### New features

- **`--use_duplicate_reads` option.** Disables GATK HaplotypeCaller's default `NotDuplicateReadFilter`, allowing reads flagged as duplicates by `dupRemoval` to be used in variant calling. Useful for reduced-representation sequencing (e.g. ddRAD, RAD-seq) where shared fragment start/end positions are expected and do not indicate PCR duplication.

---

## v1.0.10 — 2026-06-24

### Bug fixes

- **VCF sample names now correctly follow `--SRR_sample_map`.** `GenomicsDBImport` was reassigning names from gVCF filenames, discarding the biological names set by Picard.
- **`filterReference` rewritten as a two-pass streaming parser** to avoid loading the entire genome into RAM.
- **Fixed QC report crash** when sample names share a common prefix (duplicate factor levels in `r_plotting.R`).

### Improvements

- Memory scaling broadened across all processes; `GenomicsDBImport` and `GenotypeGVCFs` start at 16 GB.
- `genomicsdb_batch_size` default raised from 50 → 200.
- Pipeline exits immediately on unrecognised `--params`.
- Added `MergeGVCFs` module for `--keep_gvcf` runs with sub-chromosomal segmentation.

---

## v1.0.9 — 2026-05-13

### Improvements

- **SLURM partition compatibility.** Added `--slurm_queue` parameter (required with `-profile slurm`) to specify the target SLURM partition. The pipeline now exits immediately with a clear error message if this parameter is missing when running on SLURM. The partition should allow a maximum walltime of at least 7 days; shorter limits (1–2 days) may work for small genomes or low-depth sequencing.

---

## v1.0.8 — 2026-05-06

### Bug fixes

- **BAM files are now deleted mid-run after all GATKHC tasks complete.**  
  A new `cleanupBAMs` process receives a count-based sentinel that resolves only after every `GATKHC` task across all intervals has emitted. This guarantees that no BAM is removed while any interval job still needs it, yet reclaims the space as soon as the last GATKHC finishes — without waiting for the full pipeline to succeed. BAMs from `--bam_input` runs are never touched.
- **Fixed zero-length vector crash in `r_process_summary_fastp.R` for SE samples.**  
  `as.numeric(NULL)` produces a zero-length vector, which silently corrupted the summary matrix. Both `duplication$rate` and `insert_size$peak` now use an explicit `length(v) == 0` guard before assignment.

---

## v1.0.7 — 2026-05-05

### New features

- **Replaced `CombineGVCFs` with `GenomicsDBImport` for GVCF consolidation.**  
  The legacy `CombineGVCFs` step has been replaced by GATK's `GenomicsDBImport`, which uses on-disk TileDB storage instead of in-memory merging. This eliminates GC-thrashing at large sample counts (tested at 1,605 samples). Batch size is configurable via `--genomicsdb_batch_size` (default: 50, the Broad production default).

### Compatibility fixes (Nextflow ≥ 26.x)

- `log.info` banner moved inside the `workflow` block — top-level executable statements are no longer permitted in Nextflow 26.x.
- C-style `for (int i = ...)` and `while` loops replaced with Groovy functional expressions (`takeWhile`/`collect`, `.step().each`).
- `${HOME}` environment variable interpolation in `nextflow.config` replaced with `env('HOME')` — bare env-var interpolation was removed in Nextflow 26.x.

### Improvements

- JVM flags `-XX:-UsePerfData --enable-native-access=ALL-UNNAMED` added to all GATK processes to suppress Java 17+ module-restriction warnings and `/tmp/hsperfdata_*` lock conflicts under concurrent Singularity jobs.
- `gatkIndex` base memory increased from 2 GB to 4 GB to prevent a `-Xmx0g` crash on the first attempt.
- Fixed `r_process_summary_fastp.R` crash on single-end samples: `j$insert_size$peak` is `NULL` for SE data; `as.numeric(NULL)` produces a zero-length vector that silently failed the matrix assignment. Now handled with an explicit length check.

---

## v1.0.6 — 2026-04-10

### New features

- **Automatic Singularity image download.**  
  All container images are pulled automatically by Nextflow on the first run — no manual `singularity pull` step is needed. Images are fetched from [quay.io/biocontainers](https://quay.io/organization/biocontainers) and cached in `$HOME/.singularity/cache` (configurable via `singularity.cacheDir`). Subsequent runs reuse the cached images without re-downloading.

- **Bundled example dataset.**  
  The repository ships with a ready-to-run *E. coli* LTEE example (`example/`) that lets you verify your setup end-to-end. Three public SRA samples (SRR2589044, SRR2584863, SRR2584866) mapped against the REL606 reference genome serve as the test case. See [Getting started → Step 4](getting-started.md#step-4-try-the-example-dataset) for instructions.

### Improvements

- Switched all R processes to `rocker/tidyverse:4.4.3` for a reliable, actively maintained R environment.
- Improved QC HTML report: accessible Okabe-Ito colour palette, version and runtime metadata in the header, auto-zoomed BWA mapping-rate axis, violin + jitter distribution plot.
- Fastp JSON summary parsing rewritten with `jsonlite` to correctly separate before- and after-filtering statistics.
- Fixed `geom_vline(linewidth=)` for ggplot2 ≥ 3.5 compatibility.
- Singularity `autoMounts` enabled and environment whitelist added for seamless APPTAINER/SINGULARITY work-directory binding on HPC.
- Pipeline statistics report (`pipeline_statistics.nf`) consolidated from per-process output files.

---

## v1.0.5 and earlier

See the [GitHub commit history](https://github.com/crolllab/genomepanel_nf/commits/main) for changes prior to v1.0.6.
