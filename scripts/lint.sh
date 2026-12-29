#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift format lint --strict -r Packages/RoostKit/Sources Roost RoostShareExtension RoostActionExtension
swift format lint --strict Packages/RoostKit/Package.swift
