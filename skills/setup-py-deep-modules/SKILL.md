---
name: setup-py-deep-modules
description: Set up enforceable deep-module boundaries in Python repositories, with small public entry points, private implementation subpackages, public-interface tests and cycle checks. Use when explicitly asked to set up Python deep modules.
disable-model-invocation: true
---

# Setup Python Deep Modules

**Modified by Firstmate.** This distribution updates the Git ignore recipe and documents invocation limits.

Adapted from [Matt Pocock's setup-ts-deep-modules](https://github.com/mattpocock/skills/tree/main/skills/in-progress/setup-ts-deep-modules). See [LICENSE.md](./LICENSE.md) for licensing and attribution. Use the codebase-design skill's vocabulary if available.

## Invocation

Claude Code and Codex enforce explicit-only invocation for this skill.
Gemini CLI and Antigravity CLI (`agy`) have no equivalent switch.
On those clients, the restriction depends on the skill description asking for an explicit request and on Firstmate never naming the skill in a brief; the client can still select it on its own.

## Convention

    src/myapp/modules/
      retrieval/
        __init__.py
        search.py         # public entry point
        client.py         # another public entry point
        lib/
          __init__.py
          fusion.py       # private
        tests/
          __init__.py
          test_search.py
          fixtures.py

Each immediate child package is a deep module. Root Python files are public entry points; every nested directory is private, regardless of name. Keep __init__.py small; do not re-export entire implementation trees. Prefer a few focused entry points. Declare __all__ in root entry-point files so the public interface is explicit and strict type checkers do not treat imported private helpers as accidental re-exports (skip __all__ in private subfolders and tests).

Enforce these rules as errors:

1. Outsiders may import a module's root files or package itself, never its nested implementation or tests.
2. Production files within a module may import their own implementation freely, but not test code.
3. Co-located tests may import any module's public entry points and their own test helpers, never implementation subpackages (including their own). External tests are outsiders.
4. Reject dependency cycles between source modules, including cross-package and within-package cycles. Treat package initializer imports carefully; distinguish real dependencies from implicit package containment.

Layering is optional and independent.

## Setup workflow

1. Inspect pyproject.toml, lockfiles, package discovery, source roots, test configuration, CI and existing import-linter configuration. Identify the importable package and flat modules root (e.g. myapp.modules, app.services); support src and flat layouts. Do not invent a new structure or move existing modules without approval. For namespace packages verify analyzer support. Include application code outside the modules root and separate test roots in the analysis; scanning just the modules root misses violations.
2. Install import-linter as a development dependency using the existing package manager (uv add --dev import-linter, poetry add --group dev import-linter, or the repository's equivalent). Use Grimp, its underlying dependency graph library, as an explicitly declared dev dependency if writing custom contracts or a graph checker. Pin compatible versions through the existing lock workflow. Consult the installed version's API/docs before using it.
3. Merge existing config rather than replacing it. Use native protected and acyclic_siblings contracts where appropriate, but do not claim they alone implement the four rules. Implement a reusable custom Import Linter contract or companion Grimp/AST checker for depth-based boundaries, test policy, and full module cycle detection. Inspect baseline SCCs first; if legacy code outside the modules root already has cycles, scope cycle enforcement to cycles touching the modules root (catching within-module, cross-module, and module-to-app cycles) and report the pre-existing outside cycles explicitly. Add the checker to version control with automated tests. Do not generate hand-maintained rules per module; adding a new module or nested directory must be covered automatically.
4. Wire lint-imports and any companion checker into the existing umbrella check and CI with nonzero exit on failure. Preserve other checks. Do not add ignores to make failures disappear; report pre-existing violations and agree on an explicit incremental rollout if necessary.
5. Add a small copyable example package with a public function delegating to meaningful private implementation and a pytest test via the entry point.
   Use existing project conventions, avoid production imports of the example, and ensure the example is actually included in the analyzer.
   If Git ignores the implementation directory, use `git check-ignore -v --no-index -- <example-source-file>` to identify the controlling rule.
   If an unanchored `lib/` rule is responsible, add the patterns below after it in the same `.gitignore`.
   For a rule from a local or global exclude file, put the patterns in the repository root `.gitignore`.
   Make all three patterns relative to the directory containing the `.gitignore` you edit.
   For example, if `apps/api/.gitignore` contains the rule, use `src/myapp/modules` in place of `<modules-root>` for modules under `apps/api/src/myapp/modules`.
   If the rule is in the modules root itself, use `/*/lib/` as the shared path prefix, or `/lib/` if the rule is in an individual module's `.gitignore`.

   ```gitignore
   !/<modules-root>/*/lib/
   /<modules-root>/*/lib/**/__pycache__/
   /<modules-root>/*/lib/**/*.py[cod]
   ```

   Verify with `git check-ignore --no-index` that Git can track the example source files and still ignores Python cache directories, bytecode, and paths covered by existing exclusions within `lib/`.
   Ensure pytest testpaths discovers co-located tests under the modules root and coverage omits `*/tests/*`.
6. Run the verification matrix below. Fix the setup until every expected outcome is observed; remove temporary mutations and run the clean checks and test suite again.
7. Document the module layout, four rules, entry-point imports, no giant barrels, and exact check commands in a README at the modules root. Add a short pointer in the existing AGENTS.md or CLAUDE.md (create AGENTS.md if neither exists).

## Checker design

Use canonical fully qualified names, not string prefix matching without dot boundaries. Resolve relative imports and from-imports; a from-import can target a real child module rather than an exported attribute. Use actual discovered modules and import edges, not inferred dependencies from directory containment. If the graph omits tests, external test roots or namespace packages, explicitly scan them with AST or configure the analyzer to include them. Fail on unresolved project-local imports that prevent reliable classification, or report supported exceptions explicitly.

For each source/target edge, derive the owning module from the first component below the configured modules root. A target is public only if it is the module package itself or a root-level .py file, not a nested package initializer. A nested directory named tests is not a public entry point. Outside code cannot import private targets; within-module production code can import private non-test targets; co-located tests can access only public targets or their own test subtree. Detect strongly connected components of the full first-party module graph, not merely sibling packages. Report source, destination, rule and source line if available. Avoid wrapping rule names in [brackets] when printing through importlinter.output.print_error(), which parses [tag] as Rich markup and strips it (format as rule: source:line -> target instead). Handle TYPE_CHECKING imports consistently (default: include them); do not silently ignore them. Static analysis cannot guarantee enforcement for dynamic imports, runtime reflection, plugin loading or objects deliberately re-exported by public entry points: document those limitations and review dynamic import sites.

## Verification matrix

Exercise the actual CI command on clean and deliberately broken temporary fixtures. Test absolute and relative imports, including from package import child. Verify:

- PASS: outside -> root entry point; own production -> private implementation; tests -> public entry point; tests -> own test helper.
- FAIL: outside -> nested implementation; sibling -> nested implementation; tests -> own implementation; tests -> another module's tests; production -> tests.
- FAIL: a two-module cycle within a package and a cycle spanning packages.
- FAIL: violations from outside the modules root, including separate tests if present.
- FAIL: private directory with an arbitrary new name and a newly added module, without editing config.
- PASS: after reverting every injected violation.

Use isolated fixtures or temporary worktree to avoid overwriting unrelated edits. Record commands, exit codes and representative diagnostics. Never claim a check passed without running it.

## Completion

Report detected roots, changed files, checks wired into CI, evidence for the matrix, existing violations and remaining static-analysis limitations. Do not commit unrelated refactors. If tooling cannot run, report the blocker and leave the setup explicitly unverified.
