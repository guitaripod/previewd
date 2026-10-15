#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=Sources/PreviewDaemon/InspectorSource.swift
{
    echo 'enum InspectorSource {'
    echo '    static let swift = ###"""'
    cat Agent/PreviewAgent.swift
    echo '"""###'
    echo
    echo '    static let boot = ###"""'
    cat Agent/boot.c
    echo '"""###'
    echo '}'
} > "$out"
echo "wrote $out"
