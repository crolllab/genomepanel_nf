process gatkIndex {
    tag "Reference GATK index building"
    errorStrategy 'retry'
    maxRetries 6

    input:
    path reference

    output:
    file "${reference.baseName}.dict"

    script:
    """
    picard -Xmx${task.memory.toGiga()-2}g -XX:-UsePerfData CreateSequenceDictionary R=$reference O=${reference.baseName}.dict
    """
}
