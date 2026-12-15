#!/bin/zsh
set -eu
folder=.build/perf
files=($1/*.swift)
swiftc -O -parse-as-library ${files:#*/App.swift} scripts/Benchmark.swift -o "$folder/$2"
for pass in 1 2 3; do
    for n in small large dev; do
        /usr/bin/time -l "$folder/$2" $n
        /usr/bin/time -l "$folder/$2" $n ui
    done
done
