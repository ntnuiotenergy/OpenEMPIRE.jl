# Contributing

## Branches and pull requests

`main` is the only long-lived branch. There is no `develop` branch.

1. Start each piece of work from an up-to-date `main`, on a branch named for the
   task, with a short prefix for its kind:

   ```bash
   git switch main
   git pull
   git switch -c fix/zero-rate-annuity
   ```

   Common prefixes are `fix/` for bug fixes, `feature/` for new model
   capability, `docs/` for documentation and `test/` for tests only.
   Personal experiment branches may use your initials, such as `sb/barrier-tuning`.
2. Keep one task per branch. Unrelated changes go on their own branches, so
   each pull request can be reviewed and merged on its own.
3. Push the branch and open a pull request into `main`. Run the full test suite
   first (see [Tests](#Tests)).
4. After the pull request is merged, delete the branch, both on GitHub and
   locally (`git branch -d <branch>`).

If a long-running branch falls behind, merge `main` into it rather than letting
it drift. Work that is finished but not merged should not stay on a branch
indefinitely: either open a pull request or tag it under `archive/` and delete
the branch.

## Development setup

Clone the repository and instantiate both the package and test environments:

```powershell
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=test -e 'using Pkg; Pkg.instantiate()'
```

Build the documentation locally after adding Documenter to the documentation environment:

```powershell
julia --project=docs docs/make.jl
```

The generated site is written to `docs/build/`.

## Tests

Run the full suite with:

```powershell
julia --project=test test/runtests.jl
```

The tests cover CSV and Excel readers, scenario generation and parity, model constraints, time structures, runners, out-of-sample preparation, full-year aggregation, and solver behavior. Use the smallest relevant test file while iterating, then run the full suite before submitting a change.

## Documentation and comparisons

Document user-facing commands in `README.md` and this site together when behavior changes. Keep Python/Julia comparison claims reproducible and record the configuration, seed, dataset, and solver. `COPULA_COMPARISON.md` and `FILTER_COMPARISON.md` contain existing comparison methodology.

Please keep pull requests focused, preserve input compatibility where possible, and add a regression test for changed model behavior.
