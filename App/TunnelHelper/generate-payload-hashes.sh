#!/bin/sh
set -eu
output=$1
shift
{
    printf 'enum TunnelPayloadHashes {\n    static let files: [(name: String, sha256: String)] = [\n'
    for file do
        hash=$(/usr/bin/shasum -a 256 < "$file")
        printf '        ("%s", "%s"),\n' "${file##*/}" "${hash%% *}"
    done
    printf '    ]\n}\n'
} > "$output"
