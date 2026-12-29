# Tasks for zprov. Run `just` to list them; website tasks are in the `site`
# module (site/justfile): `just site serve`, or `just site::serve`.

mod site

# List the tasks
default:
    @just --list --list-submodules

# Build the zprov binary (zig-out/bin/zprov)
build:
    zig build -Doptimize=ReleaseSafe

# Run the unit tests
test:
    zig build test --summary all

# Format the Zig sources
fmt:
    zig fmt build.zig build.zig.zon src

# Check formatting and run the tests, as CI does
check:
    zig fmt --check build.zig build.zig.zon src
    zig build test --summary all
