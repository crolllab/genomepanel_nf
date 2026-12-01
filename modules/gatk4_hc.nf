process GATKHC {
    tag "GATK4 HaplotypeCaller"
    // Until v1.2.0 every failure was retried. A crash that recurs at the same
    // locus on every attempt (see the -Xss note below) was therefore retried
    // six times at 4 -> 28 GB, ~35 h of wasted compute, before the run died.
    // Now: OOM signatures (137/143/247; an OOM kill reported under another
    // status is mapped to 247 below) and 141 (SIGPIPE in the Nextflow wrapper
    // when /scratch stalls at task exit, the task itself having succeeded)
    // are retried up to maxRetries; any other status gets one more try, in
    // case it was a node-level hiccup, and then stops the run ('finish')
    // with the GATK error in front of the user.
    errorStrategy { task.exitStatus in [137, 141, 143, 247] || task.attempt < 2 ? 'retry' : 'finish' }
    maxRetries 6
    publishDir "${params.outdir}/6_gvcf_files",
        mode: 'copy',
        pattern: "*.g.vcf.gz*",
        enabled: params.keep_gvcf && (params.reference_segments as Integer) == 0
    
    input:
    path reference
    file "${reference}.fai"
    file "${reference.baseName}.dict"
    file "${reference}.amb"
    file "${reference}.ann"
    file "${reference}.bwt.2bit.64"
    file "${reference}.pac"
    file "${reference}.0123"
    tuple val(sample_id), path(dedup_bam), path(dedup_bai), val(interval), val(chr)
    
    output:
    tuple val(sample_id), val(chr), path("${sample_id}_${interval.replaceAll('[:\\-]', '_')}.g.vcf.gz*")
    
    script:
    """
    set -e  # Exit immediately on error - prevents cleanup if command fails

    oom_kills() {
        local ev="/sys/fs/cgroup\$(sed -n 's/^0:://p' /proc/self/cgroup)/memory.events"
        if [ -r "\$ev" ]; then awk '\$1 == "oom_kill" { print \$2 }' "\$ev"; else echo 0; fi
    }
    oom_before=\$(oom_kills)
    
    # Create tmp directory in current location (NXF_SCRATCH, which is bind-mounted)
    mkdir -p ./gatk_tmp
    
    # Create safe filename from interval (replace : and - with _)
    interval_safe=\$(echo "${interval}" | tr ':-' '__')
    
    # Set ERC mode based on invariant sites parameter
    if [ "${params.call_invar_sites}" = "true" ]; then
        ERC_MODE="BP_RESOLUTION"
    else
        ERC_MODE="GVCF"
    fi

    # By default GATK HaplotypeCaller applies NotDuplicateReadFilter, excluding
    # reads flagged as duplicates by the dupRemoval process. When
    # --use_duplicate_reads is set, disable that filter so flagged duplicate
    # reads are still used for calling.
    DUPLICATE_READ_FILTER_ARGS=""
    if [ "${params.use_duplicate_reads}" = "true" ]; then
        DUPLICATE_READ_FILTER_ARGS="--disable-read-filter NotDuplicateReadFilter"
    fi

    # -Xss / OMP_STACKSIZE: the native (Intel GKL) PairHMM keeps its
    # dynamic-programming matrices on the calling thread's stack, sized by
    # read x haplotype length. Long reads (PacBio HiFi, and above all ONT)
    # can need more than the JVM's default 1 MB thread stack at divergent
    # loci; the thread then overflows its stack and the JVM dies of SIGSEGV
    # without an error message (exit 245, -11 as reported by the gatk
    # wrapper), at the same locus on every attempt and whatever the memory.
    # Seen on 2026-11-24 in HiFi and ONT samples; 2 MB was enough there, so
    # 256 MB leaves a wide margin. It is reserved address space only: stack
    # pages that are never touched do not count against the job's memory.
    # The PairHMM threads are pinned to the task's CPUs so that the work runs
    # on the Java thread sized by -Xss (OMP_STACKSIZE covers any extra ones).
    export OMP_STACKSIZE=256M

    gatk --java-options "-Xmx${task.memory.toGiga()-2}g -Xss256m -XX:-UsePerfData --enable-native-access=ALL-UNNAMED" HaplotypeCaller \
        --tmp-dir ./gatk_tmp \
        --native-pair-hmm-threads ${task.cpus} \
        -R $reference \
        -L "${interval}" \
        --sample-ploidy $params.ploidy \
        -input ${dedup_bam} \
        -output ${sample_id}_\${interval_safe}.g.vcf.gz \
        -ERC \${ERC_MODE} \
        \${DUPLICATE_READ_FILTER_ARGS} \
        --create-output-variant-index || {
        rc=\$?
        if [ "\$(oom_kills)" -gt "\$oom_before" ]; then
            echo "Exit status \$rc coincides with a cgroup OOM kill; reporting it as 247" >&2
            rc=247
        fi
        exit \$rc
    }

    # BAM cleanup is handled by the cleanupBAMs process in the workflow,
    # which runs only after ALL GATKHC tasks across every interval complete.
    """
}
