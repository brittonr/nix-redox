# Input: llvm-nm --format=posix --defined-only --extern-only ARCHIVE
# EH-frame registration functions may share a member; unwind functions may not.
/^.+:$/ {
    member = $0
    functions = 0
    unwind = 0
    next
}
$2 ~ /^[TtWw]$/ {
    functions++
    if ($1 ~ /^_Unwind_/) {
        unwind++
        found++
    }
    if (unwind && functions > 1) {
        print member " an unwind stub shares an archive member with another function" > "/dev/stderr"
        exit 1
    }
}
END {
    if (!found) {
        print "archive has no unwind stubs" > "/dev/stderr"
        exit 1
    }
}
