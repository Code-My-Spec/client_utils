# The CodeMySpec loop's recipes. Installed by `mix client_utils.gen.loop_recipes`,
# which overwrites this file: do not edit it. To change one for this project,
# define a recipe of the same name in the justfile that imports this. With
# client_utils' ci.just imported too, import this first: of two imports
# defining one recipe, the first wins, and ci.just's certify is static-only.

# Run once in a work copy the loop has just cut, before any step: the deps, and
# the front end's npm packages when assets/package.json exists.
copy-setup:
    mix deps.get
    if [ -f assets/package-lock.json ]; then npm ci --prefix assets; elif [ -f assets/package.json ]; then npm install --prefix assets; fi

# Run in a work copy before the loop removes it. Take down what copy-setup or
# the checks made for this copy alone; never anything another copy shares.
copy-teardown:
    @true

# Every suite, the journey walks among them when the project has any (the
# suite itself leaves them out by their tag). The loop reads the SARIF files left in dir. The spex load the
# built front end, so a project with an assets.build alias builds it first.
run dir:
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/exunit.sarif" -- mix test
    if ls test/journeys/*_test.exs >/dev/null 2>&1; then env MIX_ENV=test mix client_utils.sarif "{{dir}}/journeys.sarif" -- mix test --seed 0 --include journey test/journeys/*_test.exs; fi
    if grep -qs '"assets.build"' mix.exs; then env MIX_ENV=test mix assets.build; fi
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/spex.sarif" -- mix spex

# The enforcer, the one check each language implements its own way: exit
# non-zero, and leave SARIF evidence in .code_my_spec/evidence with one error
# per latched scenario or journey stage that no test that runs is tagged with. Here it reads ExUnit's own tags.
enforce:
    MIX_ENV=test elixir "${MIX_DEPS_PATH:-deps}/client_utils/priv/evidence.exs" stamp enforcer .code_my_spec/evidence/enforcer.out -- mix client_utils.enforcer --format sarif

# Latches a story's enforced scenarios or a journey's stages (`latch: true`):
# from then on enforce fails unless each has its tagged test. The loop calls it
# when that build starts: `just latch story <file name>`, `just latch journey <file name>`.
latch kind id:
    mix client_utils.enforcer latch {{kind}} {{id}}

# Everything that must hold before work lands. Assets build after the
# warning-free compile, whose check their own compile would otherwise pre-empt.
certify dir:
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/format.sarif" -- mix format --check-formatted
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/compiler.sarif" -- mix compile --warnings-as-errors
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/enforcer.sarif" -- just enforce
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/exunit.sarif" -- mix test
    if ls test/journeys/*_test.exs >/dev/null 2>&1; then env MIX_ENV=test mix client_utils.sarif "{{dir}}/journeys.sarif" -- mix test --seed 0 --include journey test/journeys/*_test.exs; fi
    if grep -qs '"assets.build"' mix.exs; then env MIX_ENV=test mix assets.build; fi
    env MIX_ENV=test mix client_utils.sarif "{{dir}}/spex.sarif" -- mix spex
