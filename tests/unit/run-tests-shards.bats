#!/usr/bin/env bats

# The parts that unit-tests.yaml runs in parallel must cover every test file.

setup() {
    ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    WORKFLOW="$ROOT/.github/workflows/unit-tests.yaml"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    # Records the test files it is given instead of running them.
    cat > "$BATS_TEST_TMPDIR/bin/bats" <<'EOF'
#!/usr/bin/env bash
case "$1" in --version) echo "Bats 1.0.0"; exit 0 ;; --help) exit 0 ;; esac
for arg in "$@"; do
    if [[ "$arg" == *.bats ]]; then basename "$arg" >> "$RECORD"; fi
done
exit 0
EOF
    chmod +x "$BATS_TEST_TMPDIR/bin/bats"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH" RECORD="$BATS_TEST_TMPDIR/record"
    touch "$RECORD"
    find "$ROOT/tests/unit" -maxdepth 1 -name '*.bats' -printf '%f\n' | sort > "$BATS_TEST_TMPDIR/expected"
}

@test "the parts of the unit-tests workflow run every test file exactly once" {
    step="$(yq -r '.jobs.unit-tests-bats.steps[] | select(.name == "Run unit tests") | .run' "$WORKFLOW")"
    step="${step//\/tmp\/unit-tests.log/$BATS_TEST_TMPDIR/log}"
    mapfile -t parts < <(yq -r '.jobs.unit-tests-bats.strategy.matrix.part[]' "$WORKFLOW")
    [ "${#parts[@]}" -gt 1 ]

    cd "$ROOT"
    for part in "${parts[@]}"; do
        PART="$part" PARTS="${#parts[@]}" run bash -c "$step"
        [ "$status" -eq 0 ]
    done

    sort "$RECORD" | diff "$BATS_TEST_TMPDIR/expected" -
}

@test "run-tests.sh without a part runs every test file" {
    run "$ROOT/tests/run-tests.sh"
    [ "$status" -eq 0 ]
    sort "$RECORD" | diff "$BATS_TEST_TMPDIR/expected" -
}

@test "run-tests.sh refuses a part that does not exist or has no file" {
    for shard in 0/3 4/3 3 a/3 1/0 ""; do
        run "$ROOT/tests/run-tests.sh" --shard "$shard"
        [ "$status" -eq 2 ]
    done
    run "$ROOT/tests/run-tests.sh" --shard 2/2 run-tests-shards
    [ "$status" -ne 0 ]
    [ ! -s "$RECORD" ]
}
