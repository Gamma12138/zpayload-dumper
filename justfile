set shell := ["bash", "-euo", "pipefail", "-c"]

build:
    zig build

test:
    zig build test

test_stress:
    zig build test_stress

check_e2e:
    zig build check_e2e

sim_test name="just-sim":
    uv run --project scripts payload-gen sample --name {{quote(name)}} --force
    zig build check_e2e -- tests/data/generated/{{quote(name)}}/payload.bin tests/data/generated/{{quote(name)}}/extracted

check_python:
    uv run --locked --project scripts ruff check scripts/payload_gen scripts/tests
    uv run --locked --project scripts ruff format --check scripts/payload_gen scripts/tests
    uv run --locked --project scripts ty check scripts
    zig build -Dbsdiff
    ZPAYLOAD_DUMPER="$PWD/zig-out/bin/zpayload-dumper" uv run --locked --project scripts pytest -q scripts/tests

bench_smoke:
    zig build bench_smoke

bench_pressure:
    zig build bench_pressure

release:
    ./scripts/shell/build-release.sh

clean:
    rm -rf .zig-* zig-*out tests/data/generated release .build-release
