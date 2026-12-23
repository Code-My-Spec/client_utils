# The CI recipes: static, new-line, certify, ci, retry, journey-coverage. A project's justfile
# takes them with
#
#     set allow-duplicate-recipes
#     import? 'deps/client_utils/priv/ci.just'
#
# and replaces any of them by defining a recipe of the same name; `ci-extra`
# is the hook for a project's own ci checks. Run `mix deps.get` before `just ci`:
# these recipes exist only once the dep is fetched.
#
# Each analyzer call leaves one SARIF 2.1.0 file in .code_my_spec/evidence/
# through evidence.exs, and everything one recipe call runs shares one
# EVIDENCE_CORRELATION; a recipe called from another (static from ci) keeps its
# caller's. The loop passes a folder to these recipes; it is accepted and unused.
#
# ci and retry run `static`, never `certify`: certify is the loop's name, and
# with loop.just imported first (the first import of a recipe wins) it is
# loop.just's, which takes a folder and runs the suites. To change ci's static
# checks, define `static`.

# The evidence writer: a plain script, so it still records a project that does
# not compile.
evidence := "elixir " + quote(env("MIX_DEPS_PATH", justfile_directory() / "deps") / "client_utils/priv/evidence.exs")

# `mix test` with the evidence formatter (a result per test), the CLI formatter,
# and the CTRF formatter (.code_my_spec/evidence/<id>.ctrf.json).
exunit := "mix test --formatter ClientUtils.Evidence.Formatter --formatter ExUnit.CLIFormatter --formatter ClientUtils.Evidence.CTRFFormatter"

time_limit := quote(source_directory() / "time_limit.sh")

migration_versions := quote(source_directory() / "migration_versions.sh")

# No two migrations at one version, format, a warning-free compile and credo. Credo writes its own SARIF to
# stdout, which `stamp` keeps (complete stdout in .code_my_spec/evidence/credo.out),
# and exits non-zero on any finding.
#
# Then, in a project with a structure file (.code_my_spec/architecture/structure.json),
# the structure check: a reference the file does not allow fails static, and so
# certify. It reads what the `:structure` compiler recorded in the compile above.
#
# Then the enforcer: a scenario marked `enforce: true` and `latch: true` with no
# test tagged `criterion: "<its id>"` fails static.
#
# Format, compile, credo, enforcer and structure, each as SARIF evidence.
static *_loop_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    export EVIDENCE_CORRELATION="${EVIDENCE_CORRELATION:-$(uuidgen | tr 'A-Z' 'a-z')}"
    credo=".code_my_spec/evidence/credo.out"
    {{evidence}} run migration-versions -- sh {{migration_versions}}
    MIX_ENV=test {{evidence}} run format -- mix format --check-formatted
    MIX_ENV=test {{evidence}} run compiler -- mix compile --warnings-as-errors
    MIX_ENV=test {{evidence}} stamp credo "$credo" -- mix credo --strict --format sarif
    just enforce
    if [ -f .code_my_spec/architecture/structure.json ]; then
        MIX_ENV=test {{evidence}} stamp structure .code_my_spec/evidence/structure.out -- mix client_utils.structure --format sarif
    fi

# The enforcer, the one check each language implements its own way: exit
# non-zero, and leave SARIF evidence in .code_my_spec/evidence with one error
# per latched scenario or journey stage that no test that runs is tagged with. Here it reads ExUnit's own tags.
enforce:
    MIX_ENV=test {{evidence}} stamp enforcer .code_my_spec/evidence/enforcer.out -- mix client_utils.enforcer --format sarif

# Latches a story's enforced scenarios or a journey's stages (`latch: true`):
# from then on enforce fails unless each has its tagged test. The loop calls it
# when that build starts: `just latch story <file name>`, `just latch journey <file name>`.
latch kind id:
    mix client_utils.enforcer latch {{kind}} {{id}}

# Opens a line: a work tree of main at `dir`, ready to work in, with its dependencies and its test database. The loop
# runs it once for each line it has, in the main copy; each work is then a branch in that tree.
# Its last command runs no test: it writes down what each one uses, main being green, so that the first `certify` there
# runs only those a work can have changed. Never in copy-setup, which also runs when main is merged into work half
# done: that would pass it untested.
#
# A line's work tree at `dir`, ready to work in.
new-line dir:
    #!/usr/bin/env bash
    set -euo pipefail
    here="$(git rev-parse --show-prefix)"
    git worktree add --detach {{quote(dir)}}
    cd {{quote(dir)}}/"$here"
    just copy-setup
    MIX_ENV=test mix test --stale --exclude test

# The loop's certify, for a project without loop.just: the static checks, then every test and journey walk that what
# changed since the last green run can reach, without a browser. `--stale` sees Elixir modules and test files alone: a
# work that changes anything else but its papers (a script, an asset, a migration, a fixture) runs them all.
# One command for tests and walks: each `--stale` run writes down that all is well, so a second would find nothing to do.
# `--seed 0` keeps a walk's stages in order. A red run is run once more, whole: a walk's stage starts from the one before.
#
# static, then the tests and journeys the change can reach.
certify *_loop_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    export EVIDENCE_CORRELATION="${EVIDENCE_CORRELATION:-$(uuidgen | tr 'A-Z' 'a-z')}"
    just static
    MIX_ENV=test mix ecto.create --quiet
    MIX_ENV=test mix ecto.migrate
    main="$(git -C "$(git worktree list --porcelain | sed -n '1s/^worktree //p')" rev-parse HEAD)"
    unseen="$(git diff --relative --name-only "$(git merge-base "$main" HEAD)" | grep -vE '^lib/.*\.(ex|heex)$|^test/.*_test\.exs$|^test/support/.*\.ex$|^\.code_my_spec/' || true)"
    [ -z "$unseen" ] || echo "--stale does not see these, so every test runs: ${unseen//$'\n'/, }"
    touched() { MIX_ENV=test {{evidence}} run exunit -- {{exunit}} --stale ${unseen:+--force} --seed 0 --include journey; }
    touched || touched

# A project's own ci checks, run after static.
ci-extra:
    @true

# static, ci-extra, the suite on a fresh test database (a red suite re-runs once
# with --failed, in the same correlation), then the journeys on the LiveView
# driver under a 600 s limit (SIGTERM, then SIGKILL 10 s later), then journey
# coverage.
#
# The full ci: static, ci-extra, the suite, the journeys, journey coverage.
ci *_loop_dir:
    #!/usr/bin/env bash
    set -euo pipefail
    export EVIDENCE_CORRELATION="${EVIDENCE_CORRELATION:-$(uuidgen | tr 'A-Z' 'a-z')}"
    just static
    just ci-extra
    MIX_ENV=test mix ecto.create --quiet
    MIX_ENV=test mix ecto.migrate
    MIX_ENV=test {{evidence}} run exunit -- {{exunit}} ||
        MIX_ENV=test {{evidence}} run exunit -- {{exunit}} --failed
    MIX_ENV=test {{time_limit}} 600 10 "journey step" -- {{evidence}} run exunit -- {{exunit}} --seed 0 --include journey test/journeys/*_test.exs
    just journey-coverage

# Every stage of every .code_my_spec/journeys/*.yml passed in the last journeys
# run's CTRF report (skipped is not passed); red when one did not.
#
# Every journey stage passed in the last journeys run.
journey-coverage:
    MIX_ENV=test {{evidence}} stamp journey-coverage .code_my_spec/evidence/journey_coverage.out -- mix client_utils.journey_coverage

# After a red ci, re-run only what failed. The ci run it retries is the
# correlation of the exunit invocation in .code_my_spec/evidence that ended last.
# Per step (the suite; the journeys, whose arguments name test/journeys/), from
# its last invocation there: none (never reached, or killed) re-runs whole; exit
# 0 is skipped; red with failing tests re-runs --failed; any other red re-runs
# whole. The journeys always re-run whole: a stage starts from the one before.
# static and ci-extra always run first (a red static leaves no exunit evidence
# to retry from) and journey coverage always last. Non-zero if any still fails.
#
# Re-run only what the last ci left red.
retry *_loop_dirs:
    #!/usr/bin/env bash
    set -uo pipefail
    export EVIDENCE_CORRELATION="${EVIDENCE_CORRELATION:-$(uuidgen | tr 'A-Z' 'a-z')}"
    sarifs=(.code_my_spec/evidence/*.sarif)
    first="$(jq -s -r '[.[].runs[0] | select(.tool.driver.name == "exunit")]
        | sort_by(.invocations[0].endTimeUtc) | last | .automationDetails.correlationGuid // empty' "${sarifs[@]}" 2>/dev/null)"
    plan() {
        last="$(jq -s -c --arg first "$first" --argjson journeys "$1" '[.[].runs[0] | select(.tool.driver.name == "exunit")
            | select(.automationDetails.correlationGuid == $first)
            | select((.invocations[0].arguments | any(.[]; startswith("test/journeys/"))) == $journeys)]
            | sort_by(.invocations[0].endTimeUtc) | last // empty' "${sarifs[@]}" 2>/dev/null)"
        if [ -z "$last" ]; then echo whole
        elif [ "$(jq '.invocations[0].exitCode' <<<"$last")" = 0 ]; then echo skip
        elif jq -e '.results | any(.[]; .kind == "fail")' <<<"$last" >/dev/null 2>&1; then echo failed
        else echo whole; fi
    }
    unit="$(plan false)" journeys="$(plan true)"
    echo "→ unit tests: $unit, journeys: $journeys"
    failed() { [ "$1" = failed ] && echo --failed; }

    status=0
    just static || status=1
    just ci-extra || status=1
    MIX_ENV=test mix ecto.create --quiet || exit 1
    MIX_ENV=test mix ecto.migrate || exit 1
    if [ "$unit" != skip ]; then
        MIX_ENV=test {{evidence}} run exunit -- {{exunit}} $(failed "$unit") || status=1
    fi
    if [ "$journeys" != skip ]; then
        MIX_ENV=test {{time_limit}} 600 10 "journey step" -- {{evidence}} run exunit -- {{exunit}} --seed 0 --include journey test/journeys/*_test.exs || status=1
    fi
    just journey-coverage || status=1
    exit "$status"
