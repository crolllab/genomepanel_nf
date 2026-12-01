nextflow.enable.dsl=2

// ---------------------
// Module includes
// ---------------------
include { SRAresolve } from '../modules/resolve_SRA'
include { SRAdownloadPE } from '../modules/download_SRA'
include { SRAdownloadSE } from '../modules/download_SRA'
// PacBio HiFi runs are resolved and downloaded by the same
// processes as Illumina runs, under aliases so that their resources and
// publish location can be set separately in nextflow.config.
include { SRAresolve as SRAresolveHiFi } from '../modules/resolve_SRA'
include { SRAdownloadSE as SRAdownloadHiFi } from '../modules/download_SRA'
include { pbmm2Index } from '../modules/pbmm2_mapping'
include { pbmm2Map } from '../modules/pbmm2_mapping'
include { hifiFlagstat } from '../modules/pbmm2_mapping'
include { trimSequencesPE } from '../modules/fastp_trimming'
include { trimSequencesSE } from '../modules/fastp_trimming'
include { filterReference } from '../modules/filter_reference'
include { bwaIndex } from '../modules/bwa_index'
include { gatkIndex } from '../modules/gatk_index'
include { fastaIndex } from '../modules/index_fasta'
include { bwaMap } from '../modules/bwa_mapping'
include { samtoolsSort } from '../modules/samtools_sort'
include { addRG } from '../modules/picard_add_read_groups'
include { dupRemoval } from '../modules/picard_duplicates_removal'
include { dupRemoval as dupRemovalMergedBamInput } from '../modules/picard_duplicates_removal'
include { mergeRunBAMs } from '../modules/merge_run_bams'
include { mergeRunBAMs as mergeRunBAMsBamInput } from '../modules/merge_run_bams'
include { loadBAMs } from '../modules/load_bams'
include { probeBAMSample } from '../modules/probe_bam_sample'
include { GATKHC } from '../modules/gatk4_hc'
include { cleanupBAMs } from '../modules/cleanup_bams'
include { GenomicsDBImport } from '../modules/genomicsdb_import'
include { GenotypeGVCFs } from '../modules/genotype_gvcfs'
include { FilterVCFs } from '../modules/filter_vcf'
include { CleanVCFs } from '../modules/clean_vcf'
include { ConcatVCFs } from '../modules/concat_vcf'
include { ConcatCleanVCFs } from '../modules/concat_clean_vcf'
include { RQualPlotting } from '../modules/r_plotting'
include { PopGenVCF } from '../modules/popgen_vcf'
include { PlinkPCA } from '../modules/plink_pca'
include { PlinkRelationships } from '../modules/plink_relationships'
include { PlinkLDPrune } from '../modules/plink_ld_prune'
include { RSummarizingBWA } from '../modules/r_process_summary_bwa'
include { RSummarizingFASTP } from '../modules/r_process_summary_fastp'
include { ReportIgnoredSamples } from '../modules/report_ignored'
include { MergeGVCFs } from '../modules/merge_gvcfs'
include { PipelineStatistics } from '../modules/pipeline_statistics'
include { deleteIntermediates } from '../modules/delete_intermediates'
include { cnv_wf } from './cnv_wf'

// ---------------------
// Main workflow
// ---------------------
workflow gp_wf {

    // ---------------------
    // Input checks
    // ---------------------
    // Parameter and input-file validation happens up front in main.nf, via
    // validateParams() in modules/validate_params.nf, so that every problem is
    // reported in one block before any task is submitted. The `checkIfExists`
    // flags below are a second line of defence: without them a missing file is
    // staged as a broken symlink and surfaces as a container error six retries
    // later, rather than as a Nextflow message naming the file.

    // ---------------------
    // Reference filtering (optional)
    // ---------------------
    if (params.min_contig_length && params.min_contig_length != false) {
        // Filter reference by contig length
        filterReference(channel.fromPath(params.reference, checkIfExists: true), params.min_contig_length)
        reference_to_use = filterReference.out.filtered_fasta.collect()
    } else {
        // Use original reference
        reference_to_use = channel.fromPath(params.reference, checkIfExists: true).collect()
    }

    // ---------------------
    // Reference indexes (needed for both read and BAM input)
    // ---------------------
    gatk_index  = gatkIndex(reference_to_use)
    fai_index   = fastaIndex(reference_to_use)

    // ---------------------
    // Input processing: BAM files OR reads (SRA/local)
    // ---------------------
    if (!params.bam_input) {
    // Process reads through full pipeline

    // ---------------------
    // SRR to Sample mapping (optional)
    // ---------------------
    // Read the map once, here in Groovy, rather than with a shell grep inside
    // addRG. That is what lets Nextflow see the RESOLVED sample name and group
    // runs by it below -- several runs mapped to the same Sample_Name are
    // merged into one BAM before duplicate marking, so HaplotypeCaller and
    // GenomicsDBImport ever see one gVCF per sample, never several sharing an
    // SM tag (the cause of the 2026-09-04 lepus run's GenomicsDBImport
    // failures: 85 intervals each rejecting a sample name repeated up to 9
    // times, because each run had produced -- and kept -- its own gVCF).
    // Resolved up here because the HiFi runs need their sample name before
    // mapping: pbmm2 writes the read group itself.
    //
    // A leading UTF-8 BOM (common in CSVs saved from Excel) is stripped from
    // the first line only, so it cannot silently break just that one lookup
    // and fall back to the raw run ID.
    //
    // The map's optional third column names the sequencing library explicitly
    // (Run_ID,Sample_Name,Library_ID). Without it, each run gets its own
    // library id: assuming every run of a sample is the same library, with no
    // evidence either way, is not safe, since duplicate marking scopes to the
    // library.
    def sample_of  = [:]
    def library_of = [:]
    if (params.SRR_sample_map && params.SRR_sample_map instanceof String) {
        file(params.SRR_sample_map).readLines().eachWithIndex { raw, idx ->
            def line = (idx == 0 && raw.startsWith('﻿') ? raw.substring(1) : raw).trim()
            if (!line || line.startsWith('#')) return
            def fields = line.tokenize(',')*.trim()
            if (fields.size() < 2) return
            sample_of[fields[0]] = fields[1]
            if (fields.size() >= 3 && fields[2]) library_of[fields[0]] = fields[2]
        }
    }

    // ---------------------
    // SRA metadata + downloads
    // ---------------------
    if (params.SRA_index) {

    // Input SRA index file
    // Step 0: Make a channel from the SRA index file
    sra_file_ch = channel.fromPath(params.SRA_index, checkIfExists: true)
    
    // First run SRAresolve to get SRR IDs and URLs
    SRAresolve(sra_file_ch)

    // Parse the URL file to create download channels with ENA URLs.
    // Long-read runs listed here would be trimmed with fastp and mapped with
    // bwa-mem2 as if they were single-end Illumina reads, so they are skipped
    // with a warning instead. An empty Platform (metadata without one) is kept.
    url_rows = SRAresolve.out.url_file
        .splitCsv(sep: '\t', header: true)
        .branch { row ->
            long_read: row.Platform in ['PACBIO_SMRT', 'OXFORD_NANOPORE']
            short_read: true
        }
    url_rows.long_read.subscribe { row ->
        def hint = row.Platform == 'PACBIO_SMRT' ? "List PacBio HiFi runs in --hifi_SRA_index instead." :
                                                     "Oxford Nanopore reads are not supported."
        log.warn "--SRA_index: SRA lists ${row.SRR_ID} as a ${row.Platform} run, not short-read data -- skipped. ${hint}"
    }
    url_data = url_rows.short_read
    
    // Split into PE and SE channels with URL information
    pe_with_urls = url_data
        .filter { row -> row.Layout == 'PE' }
        .map { row -> tuple(row.SRR_ID, row.URL_1 ?: "", row.URL_2 ?: "", row.Source ?: "NCBI") }
    
    se_with_urls = url_data
        .filter { row -> row.Layout == 'SE' }
        .map { row -> tuple(row.SRR_ID, row.URL_1 ?: "", row.Source ?: "NCBI") }

    // Every accession SRAresolve managed to resolve. Kept so that accessions
    // lost to the download step's 'ignore' strategy can be named at the end.
    sra_expected_ids = pe_with_urls.map { t -> t[0] }.mix(se_with_urls.map { t -> t[0] })

    // Now run downloads with URL information for hybrid approach
    SRAdownloadPE(pe_with_urls)
    SRAdownloadSE(se_with_urls)

    } else {
        sra_expected_ids = channel.empty()
    }

    // ---------------------
    // Local FASTQ reads
    // ---------------------
    if (params.reads) {
        // Support semicolon-separated list of glob patterns (e.g. 'path1/**/{1,2}.fastq.gz;path2/**/{1,2}.fastq.gz')
        def reads_patterns = params.reads.tokenize(';').collect { pat -> pat.trim() }
        // Create channel from read pairs - let Nextflow handle the pairing
        read_pairs_local_ch = channel.fromFilePairs(
            reads_patterns,
            flat: false, // keeps paired R1/R2 in a tuple
            size: 2,  // expect exactly 2 files per pair
            checkIfExists: true
        )
        
        // Reformat to extract proper sample IDs
        // Find common prefix between paired files to use as sample ID
        local_pe_formatted = read_pairs_local_ch.map { _sample_id, reads_list ->
            // Get basenames without extensions
            def name1 = reads_list[0].name.replaceAll(/\.(fastq|fq)(\.gz)?$/, '')
            def name2 = reads_list[1].name.replaceAll(/\.(fastq|fq)(\.gz)?$/, '')
            
            // Find longest common prefix (this is the true sample ID)
            def minLen = Math.min(name1.length(), name2.length())
            def commonPrefix = (0..<minLen).takeWhile { i -> name1[i] == name2[i] }.collect { i -> name1[i] }.join('')
            
            // Remove trailing separators (_, ., -)
            commonPrefix = commonPrefix.replaceAll(/[._-]+$/, '')
            
            // Last element: files to delete once trimming succeeds -- none,
            // user-provided reads are never deleted.
            return [commonPrefix, reads_list[0], reads_list[1], []]
        }
    } else {
        local_pe_formatted = channel.empty()
    }


    // Only create SRA channel if SRA processing was enabled
    if (params.SRA_index) {
        // Simple channel formatting - downloads that succeed will have outputs
        // Downloads that still fail after retries will not emit anything
        // Last element: the downloaded FASTQs, deleted once trimming succeeds
        // (see modules/delete_intermediates.nf).
        sra_pe_formatted = SRAdownloadPE.out.map { sample_id, r1, r2 -> [sample_id, r1, r2, [r1.toString(), r2.toString()]] }
        sra_se_formatted = SRAdownloadSE.out.map { sample_id, r1 -> [sample_id, r1, [r1.toString()]] }
    } else {
        sra_pe_formatted = channel.empty()
        sra_se_formatted = channel.empty()
    }

    combined_pe_ch = sra_pe_formatted.mix(local_pe_formatted)

    // ---------------------
    // PacBio HiFi reads: SRA downloads and/or local FASTQ
    // ---------------------
    // Each HiFi run is one FASTQ. Tuples: [run_id, reads, consumed].
    if (params.hifi_SRA_index) {
        SRAresolveHiFi(channel.fromPath(params.hifi_SRA_index, checkIfExists: true))
        // Only PacBio runs are mapped as HiFi. On 2026-11-24 a Nanopore run
        // listed here was mapped with pbmm2's HiFi preset and passed on to
        // HaplotypeCaller as if it were HiFi. An empty Platform (metadata
        // without one) is given the benefit of the doubt, as before.
        hifi_rows = SRAresolveHiFi.out.url_file
            .splitCsv(sep: '\t', header: true)
            .branch { row ->
                not_pacbio: row.Platform && row.Platform != 'PACBIO_SMRT'
                single: row.Layout == 'SE'
                paired: true
            }
        hifi_rows.not_pacbio.subscribe { row ->
            def hint = row.Platform == 'OXFORD_NANOPORE' ? "Oxford Nanopore reads are not supported." :
                                                            "Put short-read accessions in --SRA_index."
            log.warn "--hifi_SRA_index: SRA lists ${row.SRR_ID} as a ${row.Platform} run, not PacBio HiFi data -- skipped. ${hint}"
        }
        // PacBio runs are registered as SINGLE; a PAIRED one cannot be HiFi.
        hifi_rows.paired.subscribe { row ->
            log.warn "--hifi_SRA_index: ${row.SRR_ID} is a paired-end run, so it cannot be PacBio HiFi data -- skipped. Put Illumina accessions in --SRA_index."
        }
        hifi_with_urls = hifi_rows.single.map { row -> tuple(row.SRR_ID, row.URL_1 ?: "", row.Source ?: "NCBI") }
        hifi_sra_expected_ids = hifi_with_urls.map { t -> t[0] }

        SRAdownloadHiFi(hifi_with_urls)
        // The downloaded FASTQ is deleted once pbmm2Map succeeds.
        hifi_sra_reads = SRAdownloadHiFi.out.map { run_id, reads -> tuple(run_id, reads, [reads.toString()]) }
    } else {
        hifi_sra_expected_ids = channel.empty()
        hifi_sra_reads        = channel.empty()
    }

    if (params.hifi_reads) {
        // One file per run; the run ID is the file name without its FASTQ
        // extension. User-provided reads are never deleted.
        def hifi_patterns = params.hifi_reads.tokenize(';').collect { pat -> pat.trim() }.findAll { pat -> pat }
        hifi_local = channel
            .fromPath(hifi_patterns, checkIfExists: true)
            .map { fq -> tuple(fq.name.replaceAll(/(?i)\.(fastq|fq)(\.gz)?$/, ''), fq, []) }
    } else {
        hifi_local = channel.empty()
    }

    hifi_reads_ch = hifi_sra_reads.mix(hifi_local)

    if (params.hifi_reads || params.hifi_SRA_index) {
        pbmm2_mmi = pbmm2Index(reference_to_use)

        // RG ID is the run ID, as for Illumina runs; SM is the resolved sample
        // name, so a HiFi run and the Illumina runs of the same sample are
        // merged into one BAM below. The default LB is per run and marked
        // HIFI, so MarkDuplicates never compares HiFi and Illumina reads.
        pbmm2Map(pbmm2_mmi, hifi_reads_ch.map { run_id, reads, consumed ->
            def sample_name = sample_of.getOrDefault(run_id, run_id)
            def library_id  = library_of.getOrDefault(run_id, "${sample_name}_${run_id}_HIFI_LB")
            tuple(run_id, sample_name, library_id, reads, consumed)
        })

        hifiFlagstat(pbmm2Map.out.bam.map { run_id, _sample_name, bam, _consumed -> tuple(run_id, bam) })

        // Release each HiFi BAM only once hifiFlagstat has read it: from here
        // it can be merged and deleted. A run whose flagstat fails is dropped
        // by the join and reported as failed during mapping.
        hifi_rg_bams = pbmm2Map.out.bam
            .join(hifiFlagstat.out.report)
            .map { run_id, sample_name, bam, consumed, _json ->
                deleteIntermediates(consumed)
                tuple(sample_name, run_id, bam)
            }
        hifi_reports = hifiFlagstat.out.report.map { _run_id, json -> json }
    } else {
        hifi_rg_bams = channel.empty()
        hifi_reports = channel.empty()
    }
    // Samples with any long-read data, left out of CNV calling (--cnv): one
    // 15 kb HiFi read counts as a single read start, so their coverage is not
    // comparable with that of short-read samples in one gCNV cohort.
    long_read_samples = hifi_rg_bams.map { t -> t[0] }.unique().toList()

    // ---------------------
    // Read trimming, reporting
    // ---------------------
    // Connect channels to trimming processes
    trimSequencesPE(combined_pe_ch)
    trimSequencesSE(sra_se_formatted)


    // Access trimmed outputs. Intermediate files are deleted here, from the
    // workflow, rather than by the task that read them: a task's output is
    // only emitted once Nextflow has accepted the task as successful, so a
    // failed or retried attempt always finds its inputs intact (see
    // modules/delete_intermediates.nf). The same pattern follows every step
    // down to duplicate marking.
    pe_trimmed = trimSequencesPE.out.reads.map { sample_id, reads, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_id, reads)
    }
    se_trimmed = trimSequencesSE.out.reads.map { sample_id, reads, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_id, reads)
    }
    pe_reports = trimSequencesPE.out.report
    se_reports = trimSequencesSE.out.report

    // Collect the JSON reports (second output channel, `emit: report`)
    pe_reports_ch = pe_reports.collect()
    se_reports_ch = se_reports.collect()

    // Merge SE + PE reports into one channel
    fastp_json_ch = se_reports_ch.concat(pe_reports_ch).collect()  // waits for both


    // Merge SE + PE trimmed reads into one channel
    trimmed_ch = pe_trimmed.mix(se_trimmed)

    // ---------------------
    // BWA index (only needed for read input)
    // ---------------------
    // Conditionally build or use provided BWA index
    if (params.bwa_index) {
        // Use provided BWA index files
        // Collect into value channels that can be reused for each sample
        bwa_amb = channel.fromPath("${params.bwa_index}.amb", checkIfExists: true).collect()
        bwa_ann = channel.fromPath("${params.bwa_index}.ann", checkIfExists: true).collect()
        bwa_bwt = channel.fromPath("${params.bwa_index}.bwt.2bit.64", checkIfExists: true).collect()
        bwa_pac = channel.fromPath("${params.bwa_index}.pac", checkIfExists: true).collect()
        bwa_0123 = channel.fromPath("${params.bwa_index}.0123", checkIfExists: true).collect()
    } else {
        // Build BWA index from reference - returns 5 separate outputs
        (bwa_amb, bwa_ann, bwa_bwt, bwa_pac, bwa_0123) = bwaIndex(reference_to_use)
    }
    
    // ---------------------
    // Mapping
    // ---------------------
    // Trimmed reads: one path for single-end, a list of two for paired-end.
    bwaMap(reference_to_use, bwa_amb, bwa_ann, bwa_bwt, bwa_pac, bwa_0123,
        trimmed_ch.map { sample_id, reads ->
            tuple(sample_id, reads, (reads instanceof List ? reads : [reads]).collect { r -> r.toString() })
        })
    mapped_sam = bwaMap.out.sam.map { sample_id, sam, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_id, sam, [sam.toString()])
    }


    // ---------------------
    // Post-processing BAM
    // ---------------------

    samtoolsSort(mapped_sam)
    bam_sorted = samtoolsSort.out.bam.map { sample_id, bam, bai, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_id, bam, bai)
    }

    // Illumina (samtoolsSort) and HiFi (hifiFlagstat) mapping statistics
    // share one summary table.
    bam_reports = samtoolsSort.out.report.mix(hifi_reports)
    bam_reports_ch = bam_reports.collect()

    bam_with_sample = bam_sorted.map { run_id, bam, bai ->
        def sample_name = sample_of.getOrDefault(run_id, run_id)
        def library_id  = library_of.getOrDefault(run_id, "${sample_name}_${run_id}_LB")
        tuple(run_id, sample_name, library_id, bam, bai, [bam.toString(), bai.toString()])
    }

    // ---------------------
    // Read-group tagging, then merge every run of one sample before marking
    // duplicates (GATK best practice: duplicates from the same physical DNA
    // fragment can only be recognised once all of a sample's reads are in one
    // BAM). Samples with a single run skip the merge process entirely.
    // ---------------------
    addRG(bam_with_sample)
    // HiFi runs join here, already read-grouped by pbmm2.
    rg_bams = addRG.out.bam.map { sample_name, run_id, bam, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_name, run_id, bam)
    }.mix(hifi_rg_bams)
    // How many runs each sample should end up with. This is known as soon as
    // the inputs are resolved (SRAresolve + the local read pairs), long before
    // any mapping, and it lets groupTuple release each sample the moment its
    // last run is read-group tagged. Without a size, groupTuple holds every
    // sample until the whole addRG channel has closed, so duplicate marking and
    // HaplotypeCaller could not start until the last sample in the panel had
    // been mapped. A run dropped on the way ('ignore' at download, trimming or
    // mapping) leaves its sample's group short; remainder: true still releases
    // it, with the runs that made it, once addRG has finished for everyone.
    runs_per_sample = sra_expected_ids
        .mix(local_pe_formatted.map { t -> t[0] })
        .mix(hifi_sra_expected_ids)
        .mix(hifi_local.map { t -> t[0] })
        .map { run_id -> sample_of.getOrDefault(run_id, run_id) }
        .collect()
        .map { samples -> samples.countBy { s -> s } }

    runs_by_sample = rg_bams
        .combine(runs_per_sample)
        .map { sample_name, _run_id, bam, expected -> tuple(groupKey(sample_name, expected[sample_name] ?: 1), bam) }
        .groupTuple(by: 0, remainder: true)
        .map { key, bams -> tuple(key.toString(), bams) }
        .branch { _sample_id, bams ->
            single: bams.size() == 1
            multi:  true
        }
    single_run_bam = runs_by_sample.single.map { sample_id, bams -> tuple(sample_id, bams[0], [bams[0].toString()]) }
    mergeRunBAMs(runs_by_sample.multi.map { sample_id, bams -> tuple(sample_id, bams, bams.collect { b -> b.toString() }) })
    merged_run_bam = mergeRunBAMs.out.bam.map { sample_id, bam, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_id, bam, [bam.toString()])
    }

    dupRemoval(single_run_bam.mix(merged_run_bam))
    dedup_with_index = dupRemoval.out.bam.map { sample_id, bam, bai, consumed ->
        deleteIntermediates(consumed)
        tuple(sample_id, bam, bai)
    }
    bams_to_cleanup = dedup_with_index   // pipeline-generated BAMs; deleted after all GATKHC tasks complete

    // ---------------------
    // Track silently dropped samples
    // ---------------------
    // Every per-sample step from download to duplicate marking switches to
    // 'ignore' once its retries run out, so a failed sample vanishes from the
    // channel instead of stopping the run. Compare the IDs entering each stage
    // with those leaving it, and write the difference to
    // 1_sra_downloads/ignored_samples.txt. Up to addRG the IDs are run IDs;
    // run merging and duplicate marking work on resolved sample names.
    // HiFi runs are not trimmed: they count as ready for mapping as soon as
    // their reads are in hand, so a pbmm2Map or hifiFlagstat failure is
    // reported as failed during mapping.
    entered_trimming_ids = combined_pe_ch.map { t -> t[0] }.mix(sra_se_formatted.map { t -> t[0] })
    downloaded_ids       = sra_pe_formatted.map { t -> t[0] }
        .mix(sra_se_formatted.map { t -> t[0] })
        .mix(hifi_sra_reads.map { t -> t[0] })
    ready_to_map_ids     = trimmed_ch.map { t -> t[0] }.mix(hifi_reads_ch.map { t -> t[0] })

    ReportIgnoredSamples(
        sra_expected_ids.mix(hifi_sra_expected_ids).collect().ifEmpty([]),
        downloaded_ids.collect().ifEmpty([]),
        entered_trimming_ids.collect().ifEmpty([]),
        ready_to_map_ids.collect().ifEmpty([]),
        rg_bams.map { t -> t[1] }.collect().ifEmpty([]),
        rg_bams.map { t -> t[0] }.unique().collect().ifEmpty([]),
        dedup_with_index.map { t -> t[0] }.collect().ifEmpty([])
    )
    ignored_report_ch = ReportIgnoredSamples.out.report

    } else {
    // ---------------------
    // Load pre-existing BAM files
    // ---------------------
    // Parse BAM files from glob pattern. Like --reads, several locations may
    // be given, separated by semicolons. Indexes are checked up front in
    // validateParams(); this repeats the lookup only to pick whichever of the
    // two naming conventions is actually present.
    //
    // orig_id (for tagging/logging only) still comes from the filename; the
    // sample identity that everything downstream keys on comes from the
    // BAM's own @RG SM tag (probeBAMSample), never the filename. Two files
    // named after different runs can legitimately share one SM -- e.g.
    // re-supplying this pipeline's own --keep_bam output, where
    // *_RG_dedup.bam is named by run but tagged by sample. Grouping by
    // filename there would silently treat them as distinct samples and feed
    // GenomicsDBImport duplicate SM entries at the interval level, exactly
    // the failure --SRR_sample_map runs can hit (see the note above).
    def bam_patterns = params.bam_input.tokenize(';').collect { pat -> pat.trim() }.findAll { pat -> pat }
    bam_ch = channel
        .fromPath(bam_patterns, checkIfExists: true)
        .map { bam_file ->
            def orig_id = bam_file.baseName.replaceAll(/_RG_dedup$/, '')
            def bai_file = [ file("${bam_file}.bai"),
                             file("${bam_file.parent}/${bam_file.baseName}.bai") ].find { f -> f.exists() }
            if (!bai_file) {
                error "No BAM index found for ${bam_file}.\nExpected ${bam_file}.bai or ${bam_file.parent}/${bam_file.baseName}.bai — create one with: samtools index ${bam_file}"
            }
            tuple(orig_id, bam_file, bai_file)
        }

    probed = probeBAMSample(bam_ch).bam

    // Samples with a PacBio or ONT read group, left out of CNV calling (--cnv;
    // see the note on long_read_samples in the read-input branch).
    long_read_samples = probed
        .filter { _orig_id, _sm, long_read, _bam, _bai -> long_read == 'true' }
        .map { _orig_id, sm, _long_read, _bam, _bai -> sm }
        .unique()
        .toList()

    // Group by the header's SM tag. A sample backed by a single BAM is passed
    // through untouched -- this pipeline already trusts --bam_input files to
    // be pre-processed and deduplicated, so nothing is re-run needlessly. A
    // sample spread across several BAMs is merged and put back through
    // dupRemoval, because duplicates shared between those BAMs were never
    // visible while each was deduplicated on its own.
    runs_by_sm = probed
        .map { _orig_id, sm, _long_read, bam, bai -> tuple(sm, bam, bai) }
        .groupTuple(by: 0)
        .branch { _sm, bams, _bais ->
            single: bams.size() == 1
            multi:  true
        }
    single_bam_input = loadBAMs(runs_by_sm.single.map { sm, bams, bais -> tuple(sm, bams[0], bais[0]) }).bam
    // The caller's BAMs are never deleted (empty consumed list); the merged BAM
    // is the pipeline's own and goes once duplicate marking has succeeded.
    mergeRunBAMsBamInput(runs_by_sm.multi.map { sm, bams, _bais -> tuple(sm, bams, []) })
    dupRemovalMergedBamInput(mergeRunBAMsBamInput.out.bam.map { sm, bam, _consumed -> tuple(sm, bam, [bam.toString()]) })
    merged_bam_input = dupRemovalMergedBamInput.out.bam.map { sm, bam, bai, consumed ->
        deleteIntermediates(consumed)
        tuple(sm, bam, bai)
    }

    dedup_with_index = single_bam_input.mix(merged_bam_input)
    bams_to_cleanup = channel.empty()   // user-provided BAMs are never deleted by the pipeline

    // When using BAM input, BWA indices aren't needed but GATKHC module expects them
    // Use the same BWA index logic as for read processing
    if (params.bwa_index) {
        bwa_amb = channel.fromPath("${params.bwa_index}.amb", checkIfExists: true).collect()
        bwa_ann = channel.fromPath("${params.bwa_index}.ann", checkIfExists: true).collect()
        bwa_bwt = channel.fromPath("${params.bwa_index}.bwt.2bit.64", checkIfExists: true).collect()
        bwa_pac = channel.fromPath("${params.bwa_index}.pac", checkIfExists: true).collect()
        bwa_0123 = channel.fromPath("${params.bwa_index}.0123", checkIfExists: true).collect()
    } else {
        // Build BWA index from reference even for BAM input (needed by GATKHC module)
        (bwa_amb, bwa_ann, bwa_bwt, bwa_pac, bwa_0123) = bwaIndex(reference_to_use)
    }
    
    }  // End of BAM input vs reads processing conditional

    // ---------------------
    // Parallel SNP calling by genome segments
    // ---------------------
    // Parse FAI file to create intervals based on params.reference_segments
    // FAI format: chr_name, length, offset, linebases, linewidth
    // If reference_segments is 0, use full chromosomes (no segmentation)
    segment_size = params.reference_segments as Integer
    
    intervals_ch = fai_index
        .splitCsv(sep: '\t')
        .flatMap { row ->
            def chr = row[0]
            def chr_length = row[1] as Integer
            def intervals = []
            
            if (segment_size == 0) {
                // No segmentation - use full chromosome
                def interval_name = chr  // Just chromosome name for GATK -L
                def interval_key = chr   // Key for grouping
                intervals.add([chr, interval_name, interval_key])
            } else {
                // Generate segments for this chromosome
                (1..chr_length).step(segment_size).each { start ->
                    def end = Math.min(start + segment_size - 1, chr_length)
                    def interval_name = "${chr}:${start}-${end}"
                    def interval_key = "${chr}_${start}_${end}"  // For grouping later
                    intervals.add([chr, interval_name, interval_key])
                }
            }
            return intervals
        }

    // ---------------------
    // GATK HaplotypeCaller (split by 1 Mb segments)
    // ---------------------
    // Combine each sample with each interval: [sample_id, bam, bai] × [chr, interval, key] → [sample_id, bam, bai, chr, interval, key]
    dedup_interval_ch = dedup_with_index.combine(intervals_ch)
    
    // dedup_interval_ch structure: [sample_id, bam, bai, chr, interval_name, interval_key]
    // GATKHC needs: [sample_id, bam, bai, interval_name, chr]
    dedup_for_gatk = dedup_interval_ch.map { sample_id, bam, bai, chr, interval_name, _interval_key ->
        [sample_id, bam, bai, interval_name, chr]
    }
    
    // Split GATKHC output: one sub-channel for downstream VCF processing, one to count
    // completions. .count() only resolves after ALL GATKHC tasks emit, making it a safe
    // barrier that proves every BAM has finished being used before we delete it.
    gvcf_mmap = GATKHC(reference_to_use, fai_index, gatk_index, bwa_amb, bwa_ann, bwa_bwt, bwa_pac, bwa_0123, dedup_for_gatk)
        .multiMap { sample_id, chr, files ->
            main:     [sample_id, chr, files]
            sentinel: chr
        }
    gvcf        = gvcf_mmap.main
    gatkhc_done = gvcf_mmap.sentinel.count()

    // ---------------------
    // Copy-number variant calling (optional)
    // ---------------------
    // Short-read samples only (see long_read_samples above). Read counting is
    // the only CNV step that reads the BAMs, so cleanupBAMs waits for it too.
    if (params.cnv) {
        long_read_samples.subscribe { ids ->
            if (ids)
                log.warn "--cnv: ${ids.size()} sample(s) with PacBio/ONT long-read data are left out of CNV calling: ${ids.sort().take(10).join(', ')}${ids.size() > 10 ? ', ...' : ''}"
        }
        cnv_bams = dedup_with_index
            .combine(long_read_samples.map { ids -> [ids] })
            .filter { sample_id, _bam, _bai, long_read_ids -> !(sample_id in long_read_ids) }
            .map { sample_id, bam, bai, _long_read_ids -> tuple(sample_id, bam, bai) }
        cnv_wf(reference_to_use, fai_index, gatk_index, cnv_bams)
        bams_released = gatkhc_done.combine(cnv_wf.out.counts_done).map { n_gatkhc, _n_cnv -> n_gatkhc }.first()
        cnv_done = cnv_wf.out.summary
    } else {
        bams_released = gatkhc_done
        cnv_done = channel.empty()
    }

    // Delete dedup BAM files once ALL GATKHC (and CNV read-counting) tasks
    // have completed. bams_to_cleanup is empty for --bam_input runs (user
    // files are never deleted).
    cleanupBAMs(bams_to_cleanup, bams_released)

    // ---------------------
    // Merge per-segment GVCFs into single per-sample GVCF
    // Only when keep_gvcf is enabled AND reference_segments > 0 (sub-chromosomal segmentation)
    // ---------------------
    if (params.keep_gvcf && segment_size > 0) {
        gvcf_by_sample = gvcf
            .map { sample_id, _chr, files -> [sample_id, files] }
            .groupTuple(by: 0)
            .map { sample_id, file_lists -> [sample_id, file_lists.flatten()] }
        MergeGVCFs(gvcf_by_sample)
    }

    // ---------------------
    // Combine, genotype, filter VCFs (per 1 Mb segment)
    // ---------------------

    // Group GVCFs by segment (collect all samples for each 1 Mb segment)
    // GATKHC outputs: tuple val(chr), path("${sample_id}_${interval_safe}.g.vcf.gz*")
    // We need to group by [chr, interval] to keep segments separate
    // First, add back interval information for grouping
    gvcf_with_interval = gvcf.combine(intervals_ch)
        .filter { _sample_id, gvcf_chr, gvcf_files, int_chr, _int_name, int_key ->
            // Match GVCF files with their corresponding interval
            // Check if any file contains the interval key
            gvcf_chr == int_chr && gvcf_files.any { f -> f.name.contains(int_key.replaceAll('[:\\-]', '_')) }
        }
        .map { _sample_id, _gvcf_chr, gvcf_files, int_chr, int_name, _int_key ->
            // Return [interval_name, chr, files] for processing
            [int_name, int_chr, gvcf_files]
        }
    
    // Group all samples for the same segment together
    gvcf_grouped = gvcf_with_interval
        .groupTuple(by: 0)  // Group by interval_name (first element)
        .map { interval, chr_list, file_lists ->
            // Take first chr (they're all the same), flatten files
            [chr_list[0], interval, file_lists.flatten()]
        }
    
    // Import all GVCFs per interval into a GenomicsDB workspace (batch-aware, scales to 1000s of samples)
    // Output: tuple val(chr), val(interval), path(genomicsdb_dir)
    genomicsdb = GenomicsDBImport(gvcf_grouped, reference_to_use, fai_index, gatk_index)

    // Run GenotypeGVCFs against the GenomicsDB workspace
    vcf = GenotypeGVCFs(genomicsdb, reference_to_use, fai_index, gatk_index)

    // ---------------------
    // Run FilterVCFs based on hard filters - process each 1 Mb segment independently
    // ---------------------
    fvcf = FilterVCFs(vcf, reference_to_use, fai_index, gatk_index)

   // ---------------------
   // Clean VCFs - process each 1 Mb segment independently
   // ---------------------
    clean_vcf = CleanVCFs(fvcf, reference_to_use, fai_index, gatk_index)
    
    // ---------------------
    // Concatenate all segments to create final VCFs
    // ---------------------
    // Extract just the file paths from the tuples (drop chr and interval) before collecting
    clean_vcf_ch = clean_vcf.map{ _chr, _interval, files -> files }.collect()
    concat_clean_vcf = ConcatCleanVCFs(clean_vcf_ch)

    // Use clean VCF to produce a MAF, thinned VCF for e.g. PCA/clustering analyses
    popgen_vcf = PopGenVCF(concat_clean_vcf)

    // ---------------------
    // Optional PLINK analyses on the pop. gen. VCF
    // ---------------------
    plink_done = channel.empty()
    if (params.plink_pca) {
        PlinkPCA(popgen_vcf)
        plink_done = plink_done.mix(PlinkPCA.out[0])
    }
    if (params.plink_relationships) {
        PlinkRelationships(popgen_vcf)
        plink_done = plink_done.mix(PlinkRelationships.out[0])
    }
    if (params.plink_ld_prune) {
        PlinkLDPrune(popgen_vcf)
        plink_done = plink_done.mix(PlinkLDPrune.out[0])
    }

    // ---------------------
    // Concat all variants (incl. low qual)
    // ---------------------
    // Extract just the file paths from the tuples before collecting
    fvcf_ch = fvcf.map{ _chr, _interval, files -> files }.collect()
    concat_vcf = ConcatVCFs(fvcf_ch)

    // ---------------------
    // R QC report + optional FASTP/BWA summaries
    // ---------------------
    fastp_summary_script = channel.value(file("${projectDir}/modules/r_process_summary_fastp.R"))
    bwa_summary_script   = channel.value(file("${projectDir}/modules/r_process_summary_bwa.R"))
    qual_plot_script     = channel.value(file("${projectDir}/modules/r_plotting.R"))

    if (!params.bam_input) {
        // HiFi runs are not trimmed, so a HiFi-only run has no fastp reports.
        // Collecting none emits nothing, which would leave RSummarizingFASTP
        // -- and with it the report -- waiting forever; pass an empty summary,
        // as for BAM input.
        if (params.reads || params.SRA_index) {
            fastp_tsv = RSummarizingFASTP(fastp_json_ch, fastp_summary_script)
        } else {
            fastp_tsv = channel.value([])
        }
        RSummarizingBWA(bam_reports_ch, bwa_summary_script)
        // Pass TSV summary files to the plotting process
        RQualPlotting(concat_vcf, fastp_tsv, RSummarizingBWA.out,
            ignored_report_ch, qual_plot_script,
            channel.value(workflow.manifest.version),
            channel.value(workflow.start.format('yyyy-MM-dd HH:mm')))

        // Mix all final outputs including R summaries and the HTML report
        all_done = concat_clean_vcf.mix(concat_vcf)
            .mix(fastp_tsv)
            .mix(RSummarizingBWA.out)
            .mix(RQualPlotting.out.report)
            .mix(plink_done)
            .mix(cnv_done)
            .collect()
    } else {
        // For BAM input, no FASTP/BWA TSV files available. Nothing can be
        // dropped by download or trimming either, so no ignored-sample report.
        RQualPlotting(concat_vcf, channel.value([]), channel.value([]),
            channel.value([]), qual_plot_script,
            channel.value(workflow.manifest.version),
            channel.value(workflow.start.format('yyyy-MM-dd HH:mm')))

        all_done = concat_clean_vcf.mix(concat_vcf)
            .mix(RQualPlotting.out.report)
            .mix(plink_done)
            .mix(cnv_done)
            .collect()
    }

    // ---------------------
    // Generate pipeline execution statistics
    // ---------------------
    PipelineStatistics(all_done, workflow.launchDir.resolve(params.outdir).resolve("10_reports").resolve("pipeline_trace.txt"))

}
