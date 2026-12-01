// =============================================================================
//  Startup parameter validation and --help
// =============================================================================
//  Everything the user can get wrong on the command line is checked here,
//  before the workflow submits a single task.
//
//  Two failure modes motivated this module:
//
//    * raw tool errors  -- a mistyped --reference used to surface as a samtools
//      "No such file or directory" from inside a container, repeated over six
//      retries of three processes, dozens of lines away from the actual cause;
//
//    * silent success   -- a --reads glob matching nothing used to index the
//      reference and then exit 0, with no warning and no VCF.
//
//  So: every path and glob is resolved here (matching nothing is an error, not
//  a no-op), and checks accumulate into a list rather than aborting on the
//  first failure, so one launch reports every problem at once.
// =============================================================================


// ---------------------
// Parameter inventory
// ---------------------

// Parameters the pipeline accepts. Anything else is a typo.
def knownParams() {
    [
        'help',
        'outdir',
        'reference', 'reference_segments', 'min_contig_length', 'bwa_index',
        'reads', 'SRA_index', 'SRR_sample_map', 'NCBI_API_key', 'bam_input',
        'hifi_reads', 'hifi_SRA_index',
        'ploidy', 'call_invar_sites', 'use_duplicate_reads', 'genomicsdb_batch_size',
        'keep_bam', 'keep_gvcf',
        'plink_pca', 'plink_relationships', 'plink_ld_prune',
        'cnv', 'cnv_bin_length', 'cnv_gene_annotation', 'cnv_gene_feature',
        'cnv_contig_ploidy_priors', 'cnv_exclude_intervals', 'cnv_max_copy_number',
        'cnv_shard_bins', 'cnv_min_mapq', 'cnv_min_qs', 'cnv_bin_matrix', 'cnv_gc_correction',
        'slurm_queue', 'slurm_max_time'
    ] as Set
}

// Nextflow's own options take a single dash. Passing them with two dashes
// creates a pipeline parameter that is silently ignored -- `--workdir /scratch`
// in particular looks like it works and then writes to ./work anyway.
def nextflowOptionAliases() {
    [
        'workdir'      : '-work-dir',
        'work_dir'     : '-work-dir',
        'work-dir'     : '-work-dir',
        'resume'       : '-resume',
        'profile'      : '-profile',
        'config'       : '-c / -config',
        'params_file'  : '-params-file',
        'params-file'  : '-params-file',
        'with_report'  : '-with-report',
        'with_trace'   : '-with-trace',
        'bg'           : '-bg',
        'version'      : '-version'
    ]
}

// Parameters that take a text value. Given as a bare flag (`--reads --ploidy 2`,
// easy to hit when a line continuation is dropped) Nextflow sets them to the
// boolean `true`, which used to blow up later as "Missing process or function
// tokenize([;])".
def stringParams() {
    ['reference', 'reads', 'SRA_index', 'bam_input', 'bwa_index',
     'hifi_reads', 'hifi_SRA_index',
     'SRR_sample_map', 'slurm_queue', 'slurm_max_time', 'outdir', 'NCBI_API_key',
     'cnv_gene_annotation', 'cnv_gene_feature', 'cnv_contig_ploidy_priors', 'cnv_exclude_intervals']
}

// Parameters that are on/off switches.
def booleanParams() {
    ['keep_bam', 'keep_gvcf', 'call_invar_sites', 'use_duplicate_reads',
     'plink_pca', 'plink_relationships', 'plink_ld_prune', 'cnv', 'cnv_bin_matrix', 'cnv_gc_correction']
}


// ---------------------
// Small helpers
// ---------------------

// Record one problem: a one-line title plus optional explanatory lines.
def addProblem(List store, String title, List detail = []) {
    store << [title: title, detail: detail]
    return store
}

// Several locations can be given to one parameter by joining the patterns with a
// semicolon. Semicolon rather than comma because a comma already means brace
// alternation inside a glob -- '*_{1,2}.fastq.gz' -- and splitting on it would
// tear every ordinary read pattern in half.
def patternSeparator() { return ';' }

// A representative quoted pattern for each glob-valued parameter, used in messages.
def exampleGlob(String name) {
    def examples = ['reads'     : "'path/to/reads/*_{1,2}.fastq.gz'",
                    'hifi_reads': "'path/to/hifi/*.fastq.gz'",
                    'bam_input' : "'path/to/bams/*.bam'"]
    return examples.get(name?.replaceAll(/^--/, ''), "'path/to/files/*'")
}

def splitPatterns(value) {
    return value.toString().tokenize(patternSeparator()).collect { pat -> pat.trim() }.findAll { pat -> pat }
}

// True if the string contains a comma that is not inside {...} alternation.
def hasCommaOutsideBraces(String s) {
    def depth = 0
    def found = false
    s.each { c ->
        if (c == '{') depth += 1
        else if (c == '}') depth -= 1
        else if (c == ',' && depth <= 0) found = true
    }
    return found
}

// When a pattern matches nothing, work out whether the user reached for the wrong
// separator. Only ever called on failure, so a genuine comma or pipe in a filename
// that does resolve is never second-guessed.
def separatorHint(String name, String value) {
    def example = "--${name} 'runA/*_{1,2}.fastq.gz${patternSeparator()}runB/*_{1,2}.fastq.gz'"

    if (value.contains('|'))
        return ["This looks like two or more patterns joined with '|'. Use a semicolon:",
                "  ${example}"]

    if (hasCommaOutsideBraces(value))
        return ["This looks like two or more patterns joined with ','. Commas are reserved for",
                "brace alternation inside a glob (the {1,2} in '*_{1,2}.fastq.gz'), so patterns",
                "are separated with a semicolon instead:",
                "  ${example}"]

    def words = value.trim().split(/\s+/)
    if (words.size() > 1 && words.findAll { w -> w.contains('/') || w.contains('*') }.size() > 1)
        return ["This looks like two or more patterns separated by spaces. Join them with a",
                "semicolon, inside one set of quotes:",
                "  ${example}"]

    return []
}

// Resolve a path or glob to the list of files it actually matches.
// Returns an empty list for a glob that matches nothing *and* for a plain path
// that does not exist, so callers can treat both the same way.
def globMatches(String pattern) {
    try {
        def resolved = file(pattern.trim())
        if (resolved instanceof List)
            return resolved
        return resolved.exists() ? [resolved] : []
    }
    catch (Exception _e) {
        return []
    }
}

def hasGlobChars(String s) {
    return (s =~ /[\*\?\[\]\{\}]/).find()
}

// Absolute path for display, so "no such file" messages show where we looked.
def displayPath(String p) {
    try { return file(p.trim()).toAbsolutePath().toString() }
    catch (Exception _e) { return p }
}

def humanBytes(long n) {
    if (n < 1024)             return "${n} B"
    if (n < 1024L * 1024)     return String.format("%.1f KB", n / 1024.0)
    if (n < 1024L * 1024 * 1024) return String.format("%.1f MB", n / (1024.0 * 1024))
    return String.format("%.1f GB", n / (1024.0 * 1024 * 1024))
}

// Strip the FASTQ extension and any trailing read-number token, so that
// SRR123_1.fastq.gz and SRR123_2.fastq.gz collapse to the same key.
// Used only to count pairs and spot leftovers for the startup summary --
// the actual pairing is still done by Channel.fromFilePairs.
def readPairKey(String filename) {
    def base = filename.replaceAll(/(?i)\.(fastq|fq)(\.gz)?$/, '')
    def m = (base =~ /^(.+)[._-](?:R|r)?([12])$/)
    return m.matches() ? m.group(1) : base
}

// Integer parameter check. Returns the parsed value, or null if unusable.
// `allowFalse` covers --min_contig_length, whose "off" value is the boolean false.
def checkInteger(String name, value, Map opts, List problems) {
    def required   = opts.required   ?: false
    def min        = opts.min        != null ? opts.min : 0
    def allowFalse = opts.allowFalse ?: false
    def purpose    = opts.purpose    ?: ''
    def example    = opts.example    ?: ''

    if (allowFalse && (value == false || value?.toString()?.toLowerCase() == 'false'))
        return null

    if (value == null || value.toString().trim().isEmpty()) {
        if (required)
            addProblem(problems, "--${name} is required but was not given", [purpose, example].findAll { d -> d })
        return null
    }

    if (value instanceof Boolean) {
        addProblem(problems, "--${name} was given without a value",
                   ["A number must follow the flag. Check for a missing value or a dropped line continuation (\\).",
                    example].findAll { d -> d })
        return null
    }

    def text = value.toString().trim()
    if (!(text ==~ /^-?\d+$/)) {
        addProblem(problems, "--${name} must be a whole number, but was '${text}'",
                   ["Give a plain number of base pairs -- suffixes such as kb, Mb or Gb are not understood.",
                    example].findAll { d -> d })
        return null
    }

    def parsed = text as Integer
    if (parsed < min) {
        addProblem(problems, "--${name} must be ${min} or greater, but was ${parsed}",
                   [purpose, example].findAll { d -> d })
        return null
    }
    return parsed
}

// Boolean parameter check. Guards against `--call_invar_sites yes`, which is a
// truthy string in Groovy but is compared against the literal "true" inside the
// process scripts -- so the flag would appear to be set and do nothing.
def checkBoolean(String name, value, List problems) {
    if (value instanceof Boolean) return
    def text = value?.toString()?.trim()?.toLowerCase()
    if (text in ['true', 'false']) return
    addProblem(problems, "--${name} must be true or false, but was '${value}'",
               ["Write the flag on its own to switch it on (--${name}), or give it an explicit value (--${name} true)."])
}

// Report on a reference FASTA that exists but cannot be used as-is.
def fastaProblems(reference) {
    def problems = []
    def name = reference.name.toLowerCase()

    if (name.endsWith('.gz') || name.endsWith('.bz2') || name.endsWith('.zip')) {
        problems << "The file is compressed. BWA, samtools and GATK all need an uncompressed FASTA here -- decompress it first (gunzip)."
        return problems
    }
    if (!(name ==~ /.*\.(fasta|fa|fna|fas|fsa|seq)$/))
        problems << "The extension is not a recognised FASTA extension (.fasta, .fa, .fna, .fas)."

    try {
        if (reference.size() == 0) {
            problems << "The file is empty (0 bytes)."
            return problems
        }
        def firstLine = null
        reference.withReader { r -> firstLine = r.readLine() }
        if (firstLine != null && !firstLine.startsWith('>'))
            problems << "The first line is not a FASTA header (it does not start with '>')."
    }
    catch (Exception e) {
        problems << "The file could not be read: ${e.message}"
    }
    return problems
}

// Nearest ancestor of `p` that exists, or null. Recursive because the Nextflow
// language parser no longer supports `while` loops.
def nearestExisting(p) {
    if (p == null) return null
    if (p.exists()) return p
    return nearestExisting(p.getParent())
}

// ---------------------
// SLURM partition time limit
// ---------------------
// Every task asks SLURM for the walltime set in nextflow.config (up to 7 days).
// A partition with a shorter MaxTime does not reject such a job: it accepts it
// and leaves it pending for good (reason PartitionTimeLimit). On 2026-11-23 a
// run on a 12 h partition sat for a week without starting a single task.

// SLURM time strings: "infinite"/"UNLIMITED", "D-HH:MM:SS", "D-HH:MM", "D-HH",
// "HH:MM:SS", "MM:SS", "MM". Returns milliseconds, Long.MAX_VALUE for no limit,
// or null when the string is not a time.
def slurmTimeMillis(String raw) {
    def s = raw?.trim()
    if (!s) return null
    if (s.toLowerCase() in ['infinite', 'unlimited']) return Long.MAX_VALUE
    if (!(s ==~ /^(\d+-)?\d+(:\d+){0,2}$/)) return null
    def days = 0L
    def clock = s
    if (s.contains('-')) {
        days = s.tokenize('-')[0] as long
        clock = s.tokenize('-')[1]
    }
    def parts = clock.tokenize(':').collect { x -> x as long }
    // With a day count the fields are HH[:MM[:SS]]; without one they are
    // MM, MM:SS or HH:MM:SS.
    def seconds = 0L
    if (s.contains('-')) {
        seconds = parts[0] * 3600L + (parts.size() > 1 ? parts[1] * 60L : 0L) + (parts.size() > 2 ? parts[2] : 0L)
    } else if (parts.size() == 3) {
        seconds = parts[0] * 3600L + parts[1] * 60L + parts[2]
    } else if (parts.size() == 2) {
        seconds = parts[0] * 60L + parts[1]
    } else {
        seconds = parts[0] * 60L
    }
    return (days * 86400L + seconds) * 1000L
}

// The partition's MaxTime in milliseconds as sinfo reports it; null when sinfo
// is not available or does not know the partition (then nothing is checked).
def partitionMaxTimeMillis(String partition) {
    try {
        def proc = ['sinfo', '-h', '-p', partition, '-o', '%l'].execute()
        def out = new StringBuilder()
        proc.consumeProcessOutput(out, new StringBuilder())
        proc.waitForOrKill(15000)
        if (proc.exitValue() != 0) return null
        def limits = out.toString().readLines()*.trim().findAll { line -> line }
                        .collect { line -> slurmTimeMillis(line) }.findAll { ms -> ms != null }
        return limits ? limits.max() : null
    } catch (Exception _e) {
        return null
    }
}

// The longest `time` any process asks for in the configuration (nextflow.config
// plus any -c file). Dynamic (closure) values cannot be read here and are skipped.
def longestConfiguredTime() {
    def longest = null
    def processConfig = workflow.session.config.process
    if (!(processConfig instanceof Map)) return null
    processConfig.each { key, value ->
        if (!key.toString().startsWith('withName:') || !(value instanceof Map)) return
        try {
            def t = value.time
            if (t == null || t instanceof Closure) return
            def d = t as nextflow.util.Duration
            if (longest == null || d.toMillis() > longest.toMillis()) longest = d
        } catch (Exception _e) {
            // closure needing task context, or an unparsable value: not ours to judge
        }
    }
    return longest
}

def formatMillis(long ms) {
    if (ms == Long.MAX_VALUE) return 'no limit'
    return new nextflow.util.Duration(ms).toString()
}

def checkSlurmTime(List problems, List warnings) {
    def onSlurm = workflow.profile.tokenize(',').contains('slurm')
    def capRaw = params.slurm_max_time ? params.slurm_max_time.toString().trim() : ''
    def cap = null
    if (capRaw) {
        try {
            cap = capRaw as nextflow.util.Duration
        } catch (Exception _e) {
            addProblem(problems, "--slurm_max_time '${capRaw}' is not a duration",
                       ["Give it as a Nextflow duration, e.g.  --slurm_max_time 12h  or  --slurm_max_time 2d"])
            return
        }
        if (!onSlurm) {
            warnings << "--slurm_max_time has no effect without -profile slurm."
            return
        }
    }
    if (!onSlurm || !params.slurm_queue) return

    def limit = partitionMaxTimeMillis(params.slurm_queue.toString())
    if (limit == null) return
    def longest = longestConfiguredTime()
    if (longest == null) return
    long asked = cap ? Math.min(cap.toMillis(), longest.toMillis()) : longest.toMillis()
    if (asked <= limit) return

    def partitionLimit = formatMillis(limit)
    if (cap) {
        addProblem(problems, "--slurm_max_time ${capRaw} is longer than the time limit of partition '${params.slurm_queue}' (${partitionLimit})",
                   ["SLURM would leave every task asking for more than ${partitionLimit} pending forever.",
                    "Set --slurm_max_time to at most ${partitionLimit}, or choose a partition with a longer limit."])
    } else {
        addProblem(problems, "Partition '${params.slurm_queue}' has a time limit of ${partitionLimit}, but pipeline tasks ask for up to ${longest}",
                   ["SLURM accepts such jobs but never starts them (reason: PartitionTimeLimit), so the run",
                    "would wait forever. Either:",
                    "  * choose a partition that allows ${longest} or more, or",
                    "  * add  --slurm_max_time ${partitionLimit}  to cap every task at the partition limit.",
                    "    Most tasks finish well within a few hours, but any task that needs longer is",
                    "    killed when it reaches the cap, and fails again on retry.",
                    "",
                    "List partitions and their limits with:  sinfo -o '%P %l'"])
    }
}

// The output directory is only touched by publishDir, late in the run. Check it
// up front so a read-only path fails now rather than after the variant calling.
def outdirProblem(String outdir) {
    try {
        def target = file(outdir)
        if (target.exists() && !target.isDirectory())
            return "--outdir points at ${displayPath(outdir)}, which exists but is not a directory"

        def probe = nearestExisting(target)
        if (probe == null)
            return "--outdir ${displayPath(outdir)} cannot be resolved to a writable location"
        if (!java.nio.file.Files.isWritable(probe))
            return "--outdir ${displayPath(outdir)} is not writable (nearest existing directory: ${probe})"
        return null
    }
    catch (Exception e) {
        return "--outdir ${outdir} could not be checked: ${e.message}"
    }
}


// ---------------------
// Individual input checks
// ---------------------

// Returns the resolved reference Path, or null if it could not be used.
def checkReference(List problems, List _warnings, Map summary) {
    if (!params.reference) {
        addProblem(problems, "--reference is required but was not given",
                   ["The pipeline needs a reference genome in uncompressed FASTA format.",
                    "e.g.  --reference /data/genomes/my_genome.fasta"])
        return
    }
    if (params.reference instanceof Boolean) return   // already reported as a bare flag

    def pattern = params.reference.toString().trim()
    def matches = globMatches(pattern)

    if (matches.isEmpty()) {
        addProblem(problems, "--reference file not found: ${displayPath(pattern)}",
                   ["Nothing exists at that path. Check the spelling, and note that a relative",
                    "path is resolved against the directory you launched nextflow from."])
        return null
    }
    if (matches.size() > 1) {
        addProblem(problems, "--reference matched ${matches.size()} files, but exactly one is required",
                   ["Matched: ${matches.take(5).collect { m -> m.name }.join(', ')}${matches.size() > 5 ? ', ...' : ''}",
                    "Point --reference at a single FASTA file rather than a glob pattern."])
        return null
    }

    def reference = matches[0]
    def issues = fastaProblems(reference)
    if (issues) {
        addProblem(problems, "--reference ${reference.name} cannot be used as a reference genome", issues)
        return null
    }
    summary['Reference'] = "${reference.name} (${humanBytes(reference.size())})"
    return reference
}

// A --min_contig_length above every contig in the reference leaves filterReference
// with nothing to emit. Checking it here turns what was a Python traceback inside a
// container into a startup message. The scan stops at the first contig that clears
// the threshold, so the common (passing) case costs almost nothing and only the
// failing case reads the whole file -- which is exactly when the answer is wanted.
def checkMinContigLength(reference, List problems, List _warnings, Map _summary) {
    if (reference == null) return
    def raw = params.min_contig_length
    if (raw == null || raw == false || raw.toString().trim().toLowerCase() == 'false') return
    if (!(raw.toString().trim().isInteger())) return   // malformed: already reported

    def threshold = raw.toString().trim() as Integer
    def longest = 0
    def current = 0
    def kept    = 0
    def contigs = 0

    def SHORT_CIRCUIT = '__genomepanel_nf_contig_found__'
    try {
        reference.eachLine { line ->
            if (line.startsWith('>')) {
                if (contigs > 0) {
                    if (current > longest) longest = current
                    if (current >= threshold) kept += 1
                }
                contigs += 1
                current = 0
                if (kept > 0) throw new RuntimeException(SHORT_CIRCUIT)
            }
            else {
                current += line.trim().length()
            }
        }
        // Only reached when the file ended without any contig clearing the threshold.
        if (contigs > 0) {
            if (current > longest) longest = current
            if (current >= threshold) kept += 1
        }
    }
    catch (Exception e) {
        // Our own stop signal means a contig passed; anything else is a read failure,
        // which checkReference already reports.
        if (e.message != SHORT_CIRCUIT) return
    }

    if (kept == 0) {
        addProblem(problems, "--min_contig_length ${threshold} would remove every contig from the reference",
                   ["The longest contig in ${reference.name} is ${longest} bp, so nothing passes the filter.",
                    "Lower --min_contig_length, or drop it to use the reference unfiltered."])
    }
}

def checkReads(List problems, List warnings, Map summary) {
    if (!params.reads) return
    if (params.reads instanceof Boolean) return

    def raw = params.reads.toString()
    def patterns = splitPatterns(raw)
    if (patterns.isEmpty()) {
        addProblem(problems, "--reads was given an empty pattern")
        return
    }

    def allMatches = []
    def emptyPatterns = []
    patterns.each { pattern ->
        def matches = globMatches(pattern)
        if (matches.isEmpty()) emptyPatterns << pattern
        allMatches.addAll(matches)
    }

    if (allMatches.isEmpty()) {
        def detail = ["Looked for: ${patterns.collect { pat -> displayPath(pat) }.join('\n                 ')}",
                      "",
                      "The pipeline would otherwise index the reference and finish without calling",
                      "any variants, so this is treated as a fatal error.",
                      ""]

        def hint = separatorHint('reads', raw)
        if (hint) {
            detail.addAll(hint)
        }
        else {
            detail << "Common causes:"
            detail << "  * the pattern was not quoted, so the shell expanded it before Nextflow saw it"
            detail << "    -- always single-quote it: --reads 'data/*_{1,2}.fastq.gz'"
            detail << "  * the read-number token does not match the files, e.g. the pattern says"
            detail << "    {1,2} but the files are named _R1/_R2"
            detail << "  * a relative path resolved against the launch directory, not the script"
            if (!patterns.any { pat -> hasGlobChars(pat) })
                detail << "  * the pattern contains no wildcard at all, so it can only match one exact file"
        }
        addProblem(problems, "--reads matched no files", detail)
        return
    }

    if (emptyPatterns) {
        warnings << ("--reads: ${emptyPatterns.size()} of ${patterns.size()} patterns matched no files: " +
                     emptyPatterns.join(', '))
    }

    // Group by sample key to report pairs and, more usefully, leftovers.
    def grouped  = allMatches.unique { f -> f.toAbsolutePath().toString() }.groupBy { f -> readPairKey(f.name) }
    def pairs    = grouped.findAll { _k, v -> v.size() == 2 }
    def unpaired = grouped.findAll { _k, v -> v.size() == 1 }
    def crowded  = grouped.findAll { _k, v -> v.size() > 2 }

    if (pairs.isEmpty()) {
        def detail = ["Files found: ${allMatches.take(6).collect { f -> f.name }.join(', ')}${allMatches.size() > 6 ? ', ...' : ''}",
                      ""]
        if (allMatches.size() == 1 && !patterns.any { pat -> hasGlobChars(pat) }) {
            detail << "--reads was given one plain file path with no wildcard in it. If you meant to"
            detail << "pass a pattern, quote it so the shell hands it to Nextflow intact:"
            detail << "  --reads 'path/to/reads/*_{1,2}.fastq.gz'"
        }
        else {
            detail << "--reads accepts paired-end data only, and expects the two mates of a sample to"
            detail << "differ solely by a read-number token (_1/_2 or _R1/_R2) before the extension."
            detail << "Single-end data must be supplied through --SRA_index instead."
        }
        addProblem(problems, "--reads matched ${allMatches.size()} file(s) but could not form a single read pair", detail)
        return
    }

    if (unpaired) {
        warnings << ("--reads: ${unpaired.size()} file(s) have no mate and will be silently ignored: " +
                     unpaired.values().flatten().take(6).collect { f -> f.name }.join(', ') +
                     (unpaired.size() > 6 ? ', ...' : ''))
    }
    if (crowded) {
        warnings << ("--reads: ${crowded.size()} sample prefix(es) matched more than 2 files; " +
                     "Channel.fromFilePairs takes the first two of each: " +
                     crowded.keySet().take(6).join(', '))
    }

    def emptyFiles = allMatches.findAll { f -> f.size() == 0 }
    if (emptyFiles)
        warnings << ("--reads: ${emptyFiles.size()} matched file(s) are empty (0 bytes): " +
                     emptyFiles.take(4).collect { f -> f.name }.join(', '))

    summary['Local FASTQ'] = "${allMatches.size()} files -> ${pairs.size()} read pair${pairs.size() == 1 ? '' : 's'}" +
                             (patterns.size() > 1 ? " from ${patterns.size()} patterns" : "")
    return pairs.keySet() as List
}

// Shared by --SRA_index and --hifi_SRA_index. Returns the accessions listed,
// or null if the file could not be used.
def checkAccessionFile(String name, String summaryKey, List problems, List warnings, Map summary) {
    def value = params[name]
    if (!value) return
    if (value instanceof Boolean) return

    def pattern = value.toString().trim()
    def matches = globMatches(pattern)

    if (matches.isEmpty()) {
        addProblem(problems, "--${name} file not found: ${displayPath(pattern)}",
                   ["--${name} takes a plain-text file listing one accession per line",
                    "(SRR, ERR, DRR, SRX, SRP, PRJNA ...), not an accession itself."])
        return
    }
    if (matches.size() > 1) {
        addProblem(problems, "--${name} matched ${matches.size()} files, but exactly one is required")
        return
    }

    def accessionFile = matches[0]
    def accessions
    try {
        accessions = accessionFile.readLines().collect { l -> l.trim() }.findAll { l -> l && !l.startsWith('#') }
    }
    catch (Exception e) {
        addProblem(problems, "--${name} file ${accessionFile.name} could not be read: ${e.message}")
        return
    }

    if (accessions.isEmpty()) {
        addProblem(problems, "--${name} file ${accessionFile.name} contains no accessions",
                   ["The file is empty or contains only blank lines. List one accession per line."])
        return
    }

    def malformed = accessions.findAll { a -> !(a ==~ /^[A-Za-z]{2,6}[0-9]{3,}$/) }
    if (malformed)
        warnings << ("--${name}: ${malformed.size()} line(s) do not look like SRA/ENA accessions and " +
                     "will probably resolve to nothing: " + malformed.take(4).join(', '))

    summary[summaryKey] = "${accessions.size()} from ${accessionFile.name}"
    return accessions
}

// PacBio HiFi FASTQ files, one file per run. The run ID -- and,
// without --SRR_sample_map, the sample name -- is the file name minus its
// FASTQ extension. Returns those run IDs, or null if the input is unusable.
def hifiRunId(String filename) {
    return filename.replaceAll(/(?i)\.(fastq|fq)(\.gz)?$/, '')
}

def checkHifiReads(List problems, List warnings, Map summary) {
    if (!params.hifi_reads) return
    if (params.hifi_reads instanceof Boolean) return

    def raw = params.hifi_reads.toString()
    def patterns = splitPatterns(raw)
    if (patterns.isEmpty()) {
        addProblem(problems, "--hifi_reads was given an empty pattern")
        return
    }

    def matches = []
    def emptyPatterns = []
    patterns.each { pattern ->
        def found = globMatches(pattern)
        if (found.isEmpty()) emptyPatterns << pattern
        matches.addAll(found)
    }
    matches = matches.unique { f -> f.toAbsolutePath().toString() }

    if (matches.isEmpty()) {
        def detail = ["Looked for: ${patterns.collect { pat -> displayPath(pat) }.join('\n                 ')}",
                      ""]
        def hint = separatorHint('hifi_reads', raw)
        if (hint) detail.addAll(hint)
        else      detail << "Remember to single-quote the pattern: --hifi_reads 'hifi/*.fastq.gz'"
        addProblem(problems, "--hifi_reads matched no files", detail)
        return
    }

    if (emptyPatterns)
        warnings << ("--hifi_reads: ${emptyPatterns.size()} of ${patterns.size()} patterns matched no files: " +
                     emptyPatterns.join(', '))

    // pbmm2 reads unaligned PacBio BAM natively, but --rg (how the sample name
    // is set) applies to FASTA/FASTQ input only, so only FASTQ is accepted.
    def notFastq = matches.findAll { f -> !(f.name ==~ /(?i).*\.(fastq|fq)(\.gz)?$/) }
    if (notFastq) {
        def detail = ["--hifi_reads takes FASTQ files (.fastq, .fq, optionally .gz), one per run."]
        if (notFastq.any { f -> f.name.toLowerCase().endsWith('.bam') })
            detail << "For an unaligned PacBio hifi_reads.bam, convert it first:  samtools fastq in.bam | gzip > run.fastq.gz"
        detail << "Not FASTQ:"
        detail.addAll(notFastq.take(6).collect { f -> "  ${f.name}" })
        addProblem(problems, "--hifi_reads matched ${notFastq.size()} file(s) that are not FASTQ", detail)
        return
    }

    // The run ID becomes the read-group ID and the pbmm2 BAM's file name, so
    // two files with the same name in different folders would collide.
    def clashing = matches.groupBy { f -> hifiRunId(f.name) }.findAll { _id, files -> files.size() > 1 }
    if (clashing) {
        addProblem(problems, "--hifi_reads: ${clashing.size()} run ID(s) are shared by more than one file",
                   (["Each HiFi file's run ID is its file name without the FASTQ extension, and must be",
                     "unique. Rename the files; to combine them into one sample, give them the same",
                     "Sample_Name in --SRR_sample_map instead."] +
                    clashing.take(4).collect { id, files -> "  ${id}: ${files.collect { f -> f.toString() }.join(', ')}" }))
        return
    }

    def emptyFiles = matches.findAll { f -> f.size() == 0 }
    if (emptyFiles)
        warnings << ("--hifi_reads: ${emptyFiles.size()} matched file(s) are empty (0 bytes): " +
                     emptyFiles.take(4).collect { f -> f.name }.join(', '))

    summary['HiFi FASTQ'] = "${matches.size()} run${matches.size() == 1 ? '' : 's'}" +
                            (patterns.size() > 1 ? " from ${patterns.size()} patterns" : "")
    return matches.collect { f -> hifiRunId(f.name) }
}

def checkSampleMap(List problems, List _warnings, Map summary) {
    if (!params.SRR_sample_map) return
    if (params.SRR_sample_map instanceof Boolean) return

    def pattern = params.SRR_sample_map.toString().trim()
    def matches = globMatches(pattern)

    if (matches.isEmpty()) {
        addProblem(problems, "--SRR_sample_map file not found: ${displayPath(pattern)}",
                   ["Expected a CSV file with one 'Run_ID,Sample_Name' pair per line and no header."])
        return
    }

    def mapFile = matches[0]
    def rawLines
    try {
        rawLines = mapFile.readLines()
    }
    catch (Exception e) {
        addProblem(problems, "--SRR_sample_map file ${mapFile.name} could not be read: ${e.message}")
        return
    }

    // A leading UTF-8 BOM (common in CSVs saved from Excel) sits in front of
    // the first Run_ID otherwise, so that one lookup alone fails to match and
    // silently falls back to using the run ID as the sample name. Strip it
    // before anything else touches the first line.
    if (rawLines && rawLines[0].startsWith('\uFEFF')) rawLines[0] = rawLines[0].substring(1)
    def lines = rawLines.collect { l -> l.trim() }.findAll { l -> l }

    if (lines.isEmpty()) {
        addProblem(problems, "--SRR_sample_map file ${mapFile.name} is empty",
                   ["Expected one 'Run_ID,Sample_Name' pair per line."])
        return
    }

    // A tab-separated file is looked up with a comma-anchored grep in addRG, so
    // every lookup misses and every sample silently keeps its run ID.
    if (lines.every { l -> !l.contains(',') } && lines.any { l -> l.contains('\t') }) {
        addProblem(problems, "--SRR_sample_map file ${mapFile.name} is tab-separated, but must be comma-separated",
                   ["Sample names are looked up by comma, so a TSV would match nothing and every",
                    "sample would silently keep its original run ID.",
                    "e.g.  SRR2589044,REL2181A"])
        return
    }

    def malformed = lines.findAll { l -> l.tokenize(',').findAll { f -> f.trim() }.size() < 2 }
    if (malformed) {
        addProblem(problems, "--SRR_sample_map file ${mapFile.name} has ${malformed.size()} malformed line(s)",
                   ["Each line needs two (or three) comma-separated fields:",
                    "Run_ID,Sample_Name[,Library_ID]",
                    "First offending line: '${malformed[0]}'"])
        return
    }

    // Several runs may legitimately map to the same Sample_Name -- the
    // pipeline merges them into one BAM before duplicate marking (see
    // addRG / mergeRunBAMs in gp_wf.nf) rather than calling variants
    // separately per run. Surface that up front: it used to be invisible
    // until GenomicsDBImport rejected the repeated sample name late in the
    // run (the 2026-09-04 lepus incident).
    def bySample = lines.groupBy { l -> l.tokenize(',')[1].trim() }
    def merged   = bySample.findAll { _name, runLines -> runLines.size() > 1 }
    summary['Sample map'] = "${lines.size()} run IDs -> ${bySample.size()} sample names" +
                            (merged ? " (${merged.size()} span multiple runs and will be merged)" : "")
}

def checkBamInput(List problems, List warnings, Map summary) {
    if (!params.bam_input) return
    if (params.bam_input instanceof Boolean) return

    def raw = params.bam_input.toString()
    def patterns = splitPatterns(raw)
    if (patterns.isEmpty()) {
        addProblem(problems, "--bam_input was given an empty pattern")
        return
    }

    def matches = []
    def emptyPatterns = []
    patterns.each { pattern ->
        def found = globMatches(pattern)
        if (found.isEmpty()) emptyPatterns << pattern
        matches.addAll(found)
    }
    matches = matches.unique { f -> f.toAbsolutePath().toString() }

    if (matches.isEmpty()) {
        def detail = ["Looked for: ${patterns.collect { pat -> displayPath(pat) }.join('\n                 ')}",
                      "",
                      "The pipeline would otherwise index the reference and finish without calling",
                      "any variants, so this is treated as a fatal error.",
                      ""]
        def hint = separatorHint('bam_input', raw)
        if (hint) detail.addAll(hint)
        else      detail << "Remember to single-quote the pattern: --bam_input 'bams/*.bam'"
        addProblem(problems, "--bam_input matched no files", detail)
        return
    }

    if (emptyPatterns)
        warnings << ("--bam_input: ${emptyPatterns.size()} of ${patterns.size()} patterns matched no files: " +
                     emptyPatterns.join(', '))

    // Accept either BAM index convention: sample.bam.bai or sample.bai.
    def missingIndex = matches.findAll { bam ->
        !file("${bam}.bai").exists() && !file("${bam.parent}/${bam.baseName}.bai").exists()
    }
    if (missingIndex) {
        addProblem(problems, "${missingIndex.size()} of ${matches.size()} BAM file(s) have no index",
                   (["Every BAM needs a .bai alongside it (either <name>.bam.bai or <name>.bai)."] +
                    ["Index with:  samtools index <file.bam>", "Missing for:"] +
                    missingIndex.take(8).collect { f -> "  ${f.name}" } +
                    (missingIndex.size() > 8 ? ["  ... and ${missingIndex.size() - 8} more"] : [])))
        return
    }

    def emptyFiles = matches.findAll { f -> f.size() == 0 }
    if (emptyFiles)
        warnings << ("--bam_input: ${emptyFiles.size()} matched file(s) are empty (0 bytes): " +
                     emptyFiles.take(4).collect { f -> f.name }.join(', '))

    summary['BAM files'] = "${matches.size()} files (all indexed)" +
                           (patterns.size() > 1 ? " from ${patterns.size()} patterns" : "")
}

def checkBwaIndex(List problems, List _warnings, Map summary) {
    if (!params.bwa_index) return
    if (params.bwa_index instanceof Boolean) return

    def prefix     = params.bwa_index.toString().trim()
    def extensions = ['.amb', '.ann', '.bwt.2bit.64', '.pac', '.0123']
    def missing    = extensions.findAll { ext -> !file("${prefix}${ext}").exists() }

    if (missing) {
        def detail = ["Prefix used: ${displayPath(prefix)}",
                      "Missing:     ${missing.join(', ')}"]
        // The classic bwa (not bwa-mem2) index uses .bwt/.sa instead.
        if (file("${prefix}.bwt").exists() || file("${prefix}.sa").exists())
            detail << ("Found a .bwt/.sa index, which is from the original bwa. This pipeline uses " +
                       "bwa-mem2, whose index is not compatible -- rebuild with 'bwa-mem2 index', " +
                       "or drop --bwa_index and let the pipeline build it.")
        else
            detail << ("--bwa_index takes the path prefix the index was built with, not a directory " +
                       "and not one of the index files. Drop the flag to have the pipeline build the " +
                       "index itself.")
        addProblem(problems, "--bwa_index is incomplete: ${missing.size()} of ${extensions.size()} bwa-mem2 index files are missing", detail)
        return
    }
    summary['BWA index'] = "complete (5/5 files)"
}


// ---------------------
// CNV calling (--cnv)
// ---------------------

// Defaults of the --cnv_* options, to tell which were set without --cnv.
def cnvDefaults() {
    ['cnv_bin_length': 1000, 'cnv_gene_annotation': '', 'cnv_gene_feature': 'gene',
     'cnv_contig_ploidy_priors': '', 'cnv_exclude_intervals': '', 'cnv_max_copy_number': 5,
     'cnv_shard_bins': 10000, 'cnv_min_mapq': 30, 'cnv_min_qs': 50, 'cnv_bin_matrix': false,
     'cnv_gc_correction': false]
}

// Exactly one existing file for a --cnv_* path option, or null (reported).
def singleCnvFile(String name, String what, List problems) {
    def value = params[name]
    if (!value || value instanceof Boolean) return null
    def matches = globMatches(value.toString().trim())
    if (matches.isEmpty()) {
        addProblem(problems, "--${name} file not found: ${displayPath(value.toString())}", [what])
        return null
    }
    if (matches.size() > 1) {
        addProblem(problems, "--${name} matched ${matches.size()} files, but exactly one is required", [what])
        return null
    }
    return matches[0]
}

// Feature types, contig names and malformed lines of a GTF/GFF3 file (plain
// or gzipped). Reading stops at a ##FASTA section -- by exception, as in
// checkMinContigLength, since eachLine has no `break`.
def scanAnnotation(path) {
    def STOP   = '__genomepanel_nf_fasta_section__'
    def scan   = [types: [:], seqids: [] as Set, badLines: 0, first: null]
    def stream = path.newInputStream()
    if (path.name.toLowerCase().endsWith('.gz'))
        stream = new java.util.zip.GZIPInputStream(stream)
    stream.withCloseable { s ->
        try {
            new InputStreamReader(s).eachLine { raw ->
                // A UTF-8 byte-order mark (files saved on Windows) would
                // otherwise turn the first comment line into a "feature".
                def line = raw.startsWith('\uFEFF') ? raw.substring(1) : raw
                if (line.startsWith('##FASTA')) throw new RuntimeException(STOP)
                if (!line || line.startsWith('#')) return
                def fields = line.split('\t', -1)
                if (fields.size() < 9) {
                    scan.badLines += 1
                    if (scan.first == null) scan.first = line
                    return
                }
                scan.types[fields[2]] = (scan.types[fields[2]] ?: 0) + 1
                scan.seqids << fields[0]
            }
        }
        catch (Exception e) {
            if (e.message != STOP) throw e
        }
    }
    return scan
}

// Contig names of the reference, from its .fai when there is one (cheap),
// otherwise from the FASTA headers.
def referenceContigs(reference) {
    def fai = file("${reference}.fai")
    if (fai.exists())
        return fai.readLines().collect { l -> l.tokenize('\t')[0] } as Set
    def contigs = [] as Set
    reference.eachLine { line ->
        if (line.startsWith('>')) contigs << line.substring(1).trim().tokenize(' \t')[0]
    }
    return contigs
}

def checkCnvAnnotation(reference, List problems, List warnings, Map summary) {
    def annotation = singleCnvFile('cnv_gene_annotation',
        "--cnv_gene_annotation takes one GTF or GFF3 file (optionally gzipped).", problems)
    if (annotation == null) return

    def feature = params.cnv_gene_feature?.toString() ?: 'gene'
    def scan
    try {
        scan = scanAnnotation(annotation)
    }
    catch (Exception e) {
        addProblem(problems, "--cnv_gene_annotation ${annotation.name} could not be read: ${e.message}")
        return
    }
    def types    = scan.types
    def seqids   = scan.seqids
    def badLines = scan.badLines
    def first    = scan.first

    if (types.isEmpty()) {
        addProblem(problems, "--cnv_gene_annotation ${annotation.name} contains no GTF/GFF3 feature lines",
                   ["Each feature line needs 9 tab-separated columns (seqid, source, type, start, end,",
                    "score, strand, phase, attributes).",
                    first ? "First offending line: '${first.take(100)}'" : ""].findAll { d -> d })
        return
    }
    if (badLines)
        warnings << "--cnv_gene_annotation: ${badLines} line(s) do not have 9 tab-separated columns and are ignored."

    // The same rule as modules/r_cnv_summary.R: for the default 'gene', genes
    // are built from gene lines (Sequence Ontology subtypes such as
    // protein_coding_gene, ncRNA_gene and pseudogene included) together with
    // any transcript, exon and CDS lines, grouped by the gene they belong to.
    def geneTypes = types.findAll { t, _n -> t == feature || (feature == 'gene' && (t.endsWith('_gene') || t == 'pseudogene')) }
    def nGene = geneTypes.values().sum() ?: 0
    def nTx   = feature == 'gene' ? (types['mRNA'] ?: 0) + (types['transcript'] ?: 0) : 0
    def nExon = feature == 'gene' ? (types['exon'] ?: 0) + (types['CDS'] ?: 0) : 0
    if (nGene + nTx + nExon == 0) {
        addProblem(problems, "--cnv_gene_annotation ${annotation.name} has no '${feature}' features",
                   ["Genes are taken from features of type '${feature}' (column 3)" +
                    (feature == 'gene' ? ", or else from mRNA/transcript or exon/CDS features." : "."),
                    "Set --cnv_gene_feature to one of the types present:",
                    "  ${types.sort { a, b -> b.value <=> a.value }.take(12).collect { k, v -> "${k} (${v})" }.join(', ')}"])
        return
    }
    if (nGene == 0)
        warnings << ("--cnv_gene_annotation has no gene lines: genes are rebuilt from its " +
                     "${nTx ? 'mRNA/transcript' : 'exon/CDS'} features, grouped by the gene they belong to " +
                     "(GTF gene_id, GFF3 Parent or geneID), each spanning the outermost of them.")
    if (reference != null) {
        def contigs = referenceContigs(reference)
        def shared  = seqids.intersect(contigs)
        if (shared.isEmpty()) {
            addProblem(problems, "--cnv_gene_annotation: none of its contig names occur in the reference",
                       ["Annotation contigs: ${seqids.take(4).join(', ')}${seqids.size() > 4 ? ', ...' : ''}",
                        "Reference contigs:  ${contigs.take(4).join(', ')}${contigs.size() > 4 ? ', ...' : ''}",
                        "The annotation must use the reference's own contig names (e.g. 'chr1' vs '1')."])
            return
        }
        def missing = seqids - contigs
        if (missing)
            warnings << ("--cnv_gene_annotation: ${missing.size()} of ${seqids.size()} annotation contigs are not in the " +
                         "reference, and their genes get no CNV calls: ${missing.take(5).join(', ')}${missing.size() > 5 ? ', ...' : ''}")
    }
    summary['Gene annotation'] = "${annotation.name}: " +
        (feature == 'gene' ? "${nGene} gene, ${nTx} mRNA/transcript, ${nExon} exon/CDS lines" : "${nGene} '${feature}' lines")
}

def checkCnvPriors(List problems) {
    def priors = singleCnvFile('cnv_contig_ploidy_priors',
        "--cnv_contig_ploidy_priors takes one tab-separated table of per-contig ploidy priors.", problems)
    if (priors == null) return

    def lines = priors.readLines().findAll { l -> l.trim() }
    def header = lines ? lines[0].split('\t') as List : []
    def example = ["Expected a tab-separated table, one row per contig, e.g. for a diploid:",
                   "  CONTIG_NAME  PLOIDY_PRIOR_0  PLOIDY_PRIOR_1  PLOIDY_PRIOR_2  PLOIDY_PRIOR_3",
                   "  chr1         0.01            0.01            0.97            0.01",
                   "Every contig of the reference must have a row, and each row must sum to 1."]
    if (header.size() < 2 || header[0] != 'CONTIG_NAME' ||
        !header.drop(1).every { h -> h ==~ /PLOIDY_PRIOR_\d+/ }) {
        addProblem(problems, "--cnv_contig_ploidy_priors ${priors.name} does not have the expected header", example)
        return
    }
    def bad = lines.drop(1).findAll { l ->
        def f = l.split('\t')
        if (f.size() != header.size()) return true
        try { return Math.abs(f.drop(1).collect { v -> v as Double }.sum() - 1.0) > 0.01 }
        catch (Exception _e) { return true }
    }
    if (bad)
        addProblem(problems, "--cnv_contig_ploidy_priors ${priors.name}: ${bad.size()} row(s) are malformed or do not sum to 1",
                   ["First offending row: '${bad[0]}'"] + example)
}

def checkCnv(reference, Integer ploidy, List problems, List warnings, Map summary) {
    if (!(params.cnv in [true, 'true'])) {
        def defaults = cnvDefaults()
        def setAnyway = defaults.findAll { k, v -> params[k] != null && params[k].toString() != v.toString() }.keySet()
        if (setAnyway)
            warnings << "${setAnyway.collect { k -> "--${k}" }.join(', ')} ${setAnyway.size() == 1 ? 'has' : 'have'} no effect without --cnv."
        return
    }

    def binLength = checkInteger('cnv_bin_length', params.cnv_bin_length,
                 [min: 100,
                  purpose: "Length in base pairs of the bins in which reads are counted for CNV calling.",
                  example: "e.g.  --cnv_bin_length 1000"], problems)
    def maxCopy = checkInteger('cnv_max_copy_number', params.cnv_max_copy_number,
                 [min: 1,
                  purpose: "Highest copy number gCNV can call.",
                  example: "e.g.  --cnv_max_copy_number 5"], problems)
    checkInteger('cnv_shard_bins', params.cnv_shard_bins,
                 [min: 100,
                  purpose: "Number of bins per GermlineCNVCaller task.",
                  example: "e.g.  --cnv_shard_bins 10000"], problems)
    checkInteger('cnv_min_mapq', params.cnv_min_mapq,
                 [min: 0,
                  purpose: "Reads below this mapping quality are not counted.",
                  example: "e.g.  --cnv_min_mapq 30"], problems)
    checkInteger('cnv_min_qs', params.cnv_min_qs,
                 [min: 0,
                  purpose: "CNV segments with a quality (QS) below this are flagged LowQual.",
                  example: "e.g.  --cnv_min_qs 50"], problems)

    if (binLength != null && binLength < 250)
        warnings << ("--cnv_bin_length ${binLength} is shorter than a typical sequenced fragment: neighbouring bins " +
                     "then share reads, and each bin holds few of them. 500-2000 bp suits most panels.")
    if (maxCopy != null && ploidy != null && maxCopy <= ploidy)
        addProblem(problems, "--cnv_max_copy_number ${maxCopy} leaves no room for duplications at --ploidy ${ploidy}",
                   ["gCNV can only call copy numbers up to --cnv_max_copy_number, so it must be at least",
                    "--ploidy + 1 for any duplication to be callable.",
                    "e.g.  --cnv_max_copy_number ${ploidy + 3}"])

    def shortReads = params.reads || params.SRA_index || params.bam_input
    if (!shortReads)
        addProblem(problems, "--cnv needs short-read samples, but only PacBio HiFi input was given",
                   ["Samples with long-read data are left out of CNV calling: gCNV counts read starts per",
                    "bin, and one 15 kb HiFi read counts once, so their coverage cannot share a cohort",
                    "model with short reads. Add Illumina input or drop --cnv."])
    else if (params.hifi_reads || params.hifi_SRA_index)
        warnings << ("--cnv with PacBio HiFi input: every sample with any HiFi data is left out of CNV calling, " +
                     "including samples that also have Illumina runs.")

    if (!params.min_contig_length || params.min_contig_length.toString() == 'false')
        warnings << ("--cnv without --min_contig_length: gCNV fits a ploidy model per contig, so an assembly with " +
                     "many small contigs makes CNV calling slow and its ploidy calls unstable. Consider " +
                     "--min_contig_length (e.g. 50000) for fragmented assemblies.")

    singleCnvFile('cnv_exclude_intervals',
        "--cnv_exclude_intervals takes one BED (.bed), Picard interval list (.interval_list) or GATK " +
        "interval file (.intervals/.list, one 'contig' or 'contig:start-end' per line).", problems)
    def exclude = params.cnv_exclude_intervals?.toString()?.toLowerCase()
    if (exclude && !(exclude ==~ /.*\.(bed|interval_list|intervals|list)$/))
        addProblem(problems, "--cnv_exclude_intervals must end in .bed, .interval_list, .intervals or .list",
                   ["GATK picks the parser from the extension."])

    checkCnvPriors(problems)
    checkCnvAnnotation(reference, problems, warnings, summary)

    summary['CNV calling'] = "GATK gCNV, ${params.cnv_bin_length} bp bins"
}


// An unquoted glob is expanded by the shell before Nextflow ever sees it: the first
// path becomes the parameter value and the rest arrive as positional arguments, which
// Nextflow silently discards. That is the one mistake that can quietly process a
// single sample out of ninety, so the leftovers are turned into an error naming the
// parameter that swallowed them.
def checkStrayArguments(List problems, strayArgs) {
    def strays = (strayArgs ?: []) as List
    if (!strays) return

    // The parameter immediately before the strays on the command line is the culprit.
    def culprit = null
    try {
        def tokens = workflow.commandLine.tokenize(' ')
        def firstStray = tokens.indexOf(strays[0].toString())
        if (firstStray > 0)
            culprit = tokens.take(firstStray).reverse().find { tok -> tok.startsWith('--') }
    }
    catch (Exception _e) { /* best effort only */ }

    def existing = strays.findAll { s -> file(s.toString()).exists() }
    def detail = []

    if (culprit && existing.size() == strays.size()) {
        detail << "${strays.size() == 1 ? 'It is an existing file' : 'They are all existing files'}, so ${culprit} was almost certainly given an"
        detail << "unquoted glob pattern: the shell expanded it, ${culprit} received only the"
        detail << "first file, and the ${strays.size() == 1 ? 'remaining one was' : "remaining ${strays.size()} were"} dropped."
        detail << ""
        detail << "Put the pattern in single quotes so Nextflow expands it instead:"
        detail << "  ${culprit} ${exampleGlob(culprit)}"
    }
    else {
        detail << "Nextflow ignores positional arguments, so these had no effect."
        detail << "Every value must be attached to a parameter, and any glob pattern must be quoted."
    }

    detail << ""
    detail << "Ignored:"
    strays.take(5).each { s -> detail << "  ${s}" }
    if (strays.size() > 5) detail << "  ... and ${strays.size() - 5} more"

    addProblem(problems,
               strays.size() == 1 ? "1 argument was not attached to any parameter"
                                  : "${strays.size()} arguments were not attached to any parameter",
               detail)
}


// ---------------------
// Main entry point
// ---------------------

def validateParams(strayArgs = null) {

    def problems = []
    def warnings = []
    def summary  = [:]

    checkStrayArguments(problems, strayArgs)

    // --- unknown, misspelled and single-dash-option parameters ---------------
    def aliases = nextflowOptionAliases()
    def unknown = (params.keySet() as Set) - knownParams()

    def misusedOptions = unknown.findAll { u -> aliases.containsKey(u) }
    misusedOptions.each { name ->
        addProblem(problems, "--${name} is not a pipeline parameter; you probably meant '${aliases[name]}'",
                   ["Nextflow's own options take a single dash. Passed with two dashes they become",
                    "an unused pipeline parameter and have no effect at all."])
    }

    def realUnknown = unknown - misusedOptions
    if (realUnknown) {
        addProblem(problems, "Unknown parameter(s): ${realUnknown.sort().join(', ')}",
                   ["Valid parameters are:"] +
                   knownParams().sort().collect { k -> "  --${k}" } +
                   ["", "Run with --help for a description of each."])
    }

    // --- value-taking parameters given as bare flags --------------------------
    stringParams().each { name ->
        if (params[name] instanceof Boolean) {
            addProblem(problems, "--${name} was given without a value",
                       ["A value must follow the flag. This usually means a value was omitted or a",
                        "line continuation (\\) was dropped, so the next flag was read as the value."])
        }
    }

    // --- on/off switches ------------------------------------------------------
    booleanParams().each { name -> checkBoolean(name, params[name], problems) }

    // --- numeric parameters ---------------------------------------------------
    def ploidy = checkInteger('ploidy', params.ploidy,
                 [required: true, min: 1,
                  purpose: "GATK HaplotypeCaller needs the sample ploidy to call genotypes: 1 for haploid organisms (most fungi, bacteria), 2 for diploids, higher for pooled samples.",
                  example: "e.g.  --ploidy 2"], problems)

    def segments = checkInteger('reference_segments', params.reference_segments,
                 [min: 0,
                  purpose: "Size in base pairs of the genome segments used for parallel variant calling; 0 disables segmentation.",
                  example: "e.g.  --reference_segments 1000000"], problems)

    checkInteger('min_contig_length', params.min_contig_length,
                 [min: 1, allowFalse: true,
                  purpose: "Contigs shorter than this many base pairs are dropped from the reference; false disables filtering.",
                  example: "e.g.  --min_contig_length 10000"], problems)

    checkInteger('genomicsdb_batch_size', params.genomicsdb_batch_size,
                 [min: 1,
                  purpose: "Number of samples GenomicsDBImport loads per batch.",
                  example: "e.g.  --genomicsdb_batch_size 200"], problems)

    if (segments != null && segments > 0 && segments < 10000)
        warnings << ("--reference_segments ${segments} is very small: variant calling is split into one task " +
                     "per segment per sample, so this will create an enormous number of short tasks. " +
                     "Values around 1000000 (1 Mb) are typical.")

    // --- input selection ------------------------------------------------------
    def readInput = params.reads || params.SRA_index || params.hifi_reads || params.hifi_SRA_index
    if (!readInput && !params.bam_input) {
        addProblem(problems, "No input data was provided",
                   ["Supply at least one of:",
                    "  --reads      'path/to/*_{1,2}.fastq.gz'   local paired-end FASTQ files",
                    "  --SRA_index  accessions.txt               SRA/ENA accessions, one per line",
                    "  --bam_input  'path/to/*.bam'              pre-processed, indexed BAM files",
                    "and/or PacBio HiFi reads:",
                    "  --hifi_reads     'path/to/*.fastq.gz'     local HiFi FASTQ, one file per run",
                    "  --hifi_SRA_index hifi_accessions.txt      HiFi SRA/ENA accessions, one per line"])
    }
    if (params.bam_input && readInput) {
        addProblem(problems, "--bam_input cannot be combined with --reads, --SRA_index, --hifi_reads or --hifi_SRA_index",
                   ["--bam_input skips trimming and mapping entirely, so it is either BAM input or",
                    "read input, not both. (Duplicate marking still runs again for any sample split",
                    "across several --bam_input files -- see --bam_input above.)"])
    }

    // --- files and globs ------------------------------------------------------
    def reference = checkReference(problems, warnings, summary)
    checkMinContigLength(reference, problems, warnings, summary)
    def illuminaRunIds = checkReads(problems, warnings, summary)
    def illuminaAccessions = checkAccessionFile('SRA_index', 'SRA accessions', problems, warnings, summary)
    def hifiRunIds = checkHifiReads(problems, warnings, summary)
    def hifiAccessions = checkAccessionFile('hifi_SRA_index', 'HiFi SRA IDs', problems, warnings, summary)
    checkSampleMap(problems, warnings, summary)

    if ((params.SRA_index || params.hifi_SRA_index) && !params.NCBI_API_key)
        warnings << ("SRA accessions without --NCBI_API_key: NCBI throttles anonymous E-utilities requests to " +
                     "3/second, so metadata lookup for large accession lists is slow and prone to retries. " +
                     "A free key (https://account.ncbi.nlm.nih.gov/) raises this to 10/second.")

    // A run ID is the read-group ID and names the run's BAM, so a HiFi run and
    // an Illumina run must never share one. Only local files and accessions
    // listed verbatim can be compared here; runs resolved from a project or
    // experiment accession are only known once SRAresolve has run.
    def sharedRuns = ((illuminaRunIds ?: []).intersect(hifiRunIds ?: []))
    if (sharedRuns)
        addProblem(problems, "${sharedRuns.size()} run ID(s) are given both as Illumina (--reads) and HiFi (--hifi_reads) input",
                   ["Each run needs its own ID. Rename the HiFi files, and give both the same",
                    "Sample_Name in --SRR_sample_map to call them as one sample.",
                    "Shared: ${sharedRuns.take(6).join(', ')}"])
    def sharedAccessions = ((illuminaAccessions ?: []).intersect(hifiAccessions ?: []))
    if (sharedAccessions)
        addProblem(problems, "${sharedAccessions.size()} accession(s) are listed in both --SRA_index and --hifi_SRA_index",
                   ["A run is either Illumina or PacBio HiFi data; list each accession in one file only.",
                    "Shared: ${sharedAccessions.take(6).join(', ')}"])
    // A local HiFi file named after an accession that is also downloaded
    // (e.g. a pre-fetched ERR123.fastq.gz plus ERR123 in an accession file)
    // would be counted as two runs of one sample and its reads merged twice.
    def downloadedTwice = ((hifiRunIds ?: []).intersect((illuminaAccessions ?: []) + (hifiAccessions ?: []))) +
                          ((illuminaRunIds ?: []).intersect(hifiAccessions ?: []))
    if (downloadedTwice)
        addProblem(problems, "${downloadedTwice.size()} run(s) are given both as a local file and as an accession to download",
                   ["The same run would be mapped twice and merged into its sample twice. Give each run",
                    "once: either the local file (--reads / --hifi_reads) or the accession",
                    "(--SRA_index / --hifi_SRA_index).",
                    "Both: ${downloadedTwice.unique().take(6).join(', ')}"])

    // Indels in particular: HiFi's dominant residual error is a wrong
    // homopolymer length, and HaplotypeCaller's indel error model (its default
    // --pcr-indel-model CONSERVATIVE, which the pipeline does not change) was
    // built for short reads. That has not been benchmarked here.
    if (params.hifi_reads || params.hifi_SRA_index)
        warnings << ("PacBio HiFi input: reads are mapped with pbmm2 (--preset CCS), not " +
                     "trimmed, and called with GATK HaplotypeCaller alongside any Illumina runs. Treat INDEL calls " +
                     "in samples with HiFi data as less trustworthy than SNPs: HiFi's main error is a wrong " +
                     "homopolymer length, and HaplotypeCaller's indel error model was built for short reads and " +
                     "has not been benchmarked on HiFi data in this pipeline. Only PacBio HiFi (CCS) reads are " +
                     "supported: Oxford Nanopore and PacBio CLR data are not.")
    checkBamInput(problems, warnings, summary)
    checkBwaIndex(problems, warnings, summary)
    checkCnv(reference, ploidy, problems, warnings, summary)

    // --- execution environment -------------------------------------------------
    if (workflow.profile.tokenize(',').contains('slurm') && !params.slurm_queue) {
        addProblem(problems, "--slurm_queue is required when using -profile slurm",
                   ["Give the name of the SLURM partition to submit to, e.g.  --slurm_queue long",
                    "Tasks ask for up to 7 days, so the partition should allow that. On a partition",
                    "with a shorter limit, add --slurm_max_time <limit> to cap every task at it.",
                    "",
                    "List partitions and their limits with:  sinfo -o '%P %l'"])
    }
    checkSlurmTime(problems, warnings)

    def outdirIssue = outdirProblem(params.outdir.toString())
    if (outdirIssue)
        addProblem(problems, outdirIssue,
                   ["Results are copied here at the end of each step; an unwritable path would only",
                    "fail once there were results to publish."])

    // --- combinations that are valid but rarely intended -----------------------
    if (params.SRR_sample_map && params.bam_input && !readInput)
        warnings << "--SRR_sample_map has no effect with --bam_input: sample names are taken from the read groups already in the BAM headers."

    if (params.NCBI_API_key && !params.SRA_index && !params.hifi_SRA_index)
        warnings << "--NCBI_API_key has no effect without --SRA_index; it is only used for SRA metadata lookups."

    if (params.plink_relationships && params.ploidy?.toString() == '1')
        warnings << ("--plink_relationships with --ploidy 1: the KING estimator is scaled by heterozygote " +
                     "counts, which are zero in haploid data, so the .king matrix will be -inf off-diagonal. " +
                     "Use the .rel (GRM) matrix instead.")

    if (params.keep_gvcf && params.bam_input && !params.reference_segments)
        warnings << "--keep_gvcf with --bam_input: per-sample GVCFs are published directly, without a merge step."

    return [problems: problems, warnings: warnings, summary: summary]
}

// Render the accumulated problems as one numbered block.
def formatProblems(List problems) {
    def out = new StringBuilder()
    out << "\n"
    out << "  =============================================================================\n"
    out << "   genomepanel_nf cannot start: ${problems.size()} problem${problems.size() == 1 ? '' : 's'} with this run\n"
    out << "  =============================================================================\n"
    problems.eachWithIndex { p, i ->
        out << "\n  ${i + 1}) ${p.title}\n"
        p.detail.each { line -> out << (line ? "     ${line}\n" : "\n") }
    }
    out << "\n"
    out << "  No tasks were submitted. Correct the above and re-launch.\n"
    out << "  Run 'nextflow run main.nf --help' for the full list of parameters.\n"
    return out.toString()
}

def helpMessage() {
    return """
   =============================================
   || GENOMEPANEL_NF VARIANT CALLING WORKFLOW ||
   =============================================
   Version ${workflow.manifest.version}

   Usage:
     nextflow run main.nf --reference <fasta> --ploidy <n> [input] [options]

   The reference genome and the ploidy are always required, plus at least one
   source of input data.

   Input data (at least one required; --bam_input excludes the other two)
     --reads <glob>            Paired-end FASTQ files.
                               --reads 'data/*_{1,2}.fastq.gz'
     --SRA_index <file>        Plain-text file of SRA/ENA accessions, one per line.
     --bam_input <glob>        Pre-processed, coordinate-sorted, indexed BAM files
                               carrying @RG headers. Skips trimming and mapping.
                               Sample identity comes from each BAM's @RG SM tag,
                               not its filename: several files sharing one SM are
                               merged and re-deduplicated into a single sample.
                               --bam_input 'bams/*.bam'

   PacBio HiFi input (combines with --reads and --SRA_index)
     --hifi_reads <glob>       HiFi FASTQ files, one per run. Not trimmed;
                               mapped with pbmm2 (--preset CCS). The run ID is
                               the file name without its FASTQ extension.
                               --hifi_reads 'hifi/*.fastq.gz'
     --hifi_SRA_index <file>   Plain-text file of PacBio HiFi SRA/ENA accessions.
     A HiFi run mapped to the same Sample_Name as Illumina runs in
     --SRR_sample_map is merged with them and called as one sample; it keeps
     its own read group and library, so duplicates are marked per platform.
     Treat indel calls in samples with HiFi data with caution: HaplotypeCaller's
     indel error model was built for short reads, and HiFi's main error is a
     wrong homopolymer length. SNP calls are less affected.

   Quoting and multiple locations
     Always put a glob pattern in SINGLE quotes. Unquoted, the shell expands it
     before Nextflow sees it, the parameter keeps only the first file and the rest
     are silently discarded. Double quotes work too, but leave \$ and ` live, so
     single quotes are the safe habit.

     To read from several locations, give one quoted value and separate the
     patterns with a SEMICOLON -- a comma cannot be used, because it already means
     alternation inside a glob (the {1,2} in '*_{1,2}.fastq.gz'):

       --reads 'runA/*_{1,2}.fastq.gz;runB/*_{1,2}.fastq.gz'
       --bam_input 'batch1/*.bam;batch2/*.bam'

     --reference, --SRA_index and --hifi_SRA_index each take exactly one file,
     not a pattern.

   Reference genome
     --reference <fasta>       Uncompressed reference FASTA.                [required]
     --reference_segments <bp> Segment size for parallel calling; 0 = whole
                               chromosomes.                                 [0]
     --min_contig_length <bp>  Drop contigs shorter than this; false = keep all. [false]
     --bwa_index <prefix>      Path prefix of a pre-built bwa-mem2 index.

   Genotyping
     --ploidy <n>              Sample ploidy: 1 haploid, 2 diploid.         [required]
     --call_invar_sites        Also emit invariant sites (much larger output). [false]
     --use_duplicate_reads     Keep duplicate-flagged reads when calling.     [false]

   SRA options
     --NCBI_API_key <key>      NCBI API key; raises the E-utilities rate limit
                               from 3 to 10 requests/second. Recommended with
                               --SRA_index.
     --SRR_sample_map <csv>    CSV of 'Run_ID,Sample_Name[,Library_ID]', no header.
                               Renames samples, and merges several runs mapped to
                               the same Sample_Name into one BAM (with duplicate
                               marking run on the combined reads) before variant
                               calling, so GenomicsDBImport never sees one sample
                               name claimed by more than one gVCF. Library_ID is
                               optional; without it, each run gets its own,
                               since assuming several runs share a library is
                               not safe with no other evidence.

   Population genetics (run on the thinned, MAF-filtered VCF)
     --plink_pca               Principal component analysis.                 [false]
     --plink_relationships     GRM (.rel) and KING (.king) matrices.         [false]
     --plink_ld_prune          LD pruning plus the pruned VCF.               [false]

   Copy-number variants (GATK gCNV, cohort mode; short-read samples only)
     --cnv                     Call CNVs, into 11_cnv/.                      [false]
     --cnv_bin_length <bp>     Bin length. Aim for >= ~100 reads per bin:
                               ~100 x read length / depth.                   [1000]
     --cnv_gene_annotation <f> GTF or GFF3 (optionally .gz): adds per-gene
                               copy numbers.
     --cnv_gene_feature <type> Feature type (column 3) that defines a gene. [gene]
     --cnv_contig_ploidy_priors <tsv>
                               Per-contig ploidy priors, e.g. for sex or
                               accessory chromosomes. Default: built from
                               --ploidy for every contig.
     --cnv_exclude_intervals <f>
                               Regions to leave out (.bed, .interval_list, or
                               .intervals with one contig per line), e.g. the
                               mitochondrial genome.
     --cnv_max_copy_number <n> Highest copy number that can be called.      [5]
     --cnv_min_qs <n>          Segments with QS below this are LowQual.     [50]
     --cnv_min_mapq <n>        Minimum mapping quality of counted reads.    [30]
     --cnv_shard_bins <n>      Bins per GermlineCNVCaller task.          [10000]
     --cnv_bin_matrix          Also write the bin x sample matrix.          [false]
     --cnv_gc_correction       Correct per-sample GC bias in the gCNV model;
                               for libraries with strong GC bias.         [false]

   Output
     --outdir <dir>            Directory for final results.          [./nf_output/]
     --keep_bam                Publish per-sample deduplicated BAMs.         [false]
     --keep_gvcf               Publish per-sample GVCFs.                     [false]

   Execution
     --slurm_queue <name>      SLURM partition. Required with -profile slurm.
     --slurm_max_time <time>   Cap every task's walltime (e.g. 12h) for a
                               partition with a time limit under 7 days.
     --genomicsdb_batch_size <n>  Samples per GenomicsDBImport batch.        [200]

   Nextflow options (note the single dash)
     -profile <local|local_highCPU|slurm>   Execution profile.
     -work-dir <dir>           Directory for intermediate files.
     -resume                   Resume from the last completed step.

   Example:
     nextflow run main.nf \\
       --reference genome.fasta \\
       --reads 'fastq/*_{1,2}.fastq.gz' \\
       --ploidy 2 \\
       --outdir results

   Documentation: https://crolllab.github.io/genomepanel_nf/
   """
}
