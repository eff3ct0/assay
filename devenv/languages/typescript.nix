# TypeScript's default checks, on with languages.javascript.enable (see ../defaults.nix for the shape), each requiring
# package.json in languages.javascript.directory and run from there. oxlint and osv-scanner come from nixpkgs, oxlint
# with the tsgolint nixpkgs builds it with, which its type-aware rules and type check run. What loads the project's code
# or is loaded by its configuration runs from its node_modules, where the project's lockfile puts it and TypeScript's
# preset adds it as a development dependency: knip, Vitest with its V8 coverage and fast-check, and dependency-cruiser
# while its check is on. Formatting is the built-in oxfmt check. Nothing to check is a pass.
{
  config,
  lib,
  pkgs,
}:
let
  helpers = pkgs.callPackage ../../nix/check-helpers.nix { };
  dir = import ./javascript-directory.nix { inherit config lib; };
  prefix = lib.optionalString (dir != "") "${dir}/";
  # Each check but the advisories runs from the project's directory.
  inProject = exec: if dir == "" then exec else "cd ${lib.escapeShellArg dir} && ${exec}";
  project =
    name: check:
    check
    // {
      requires = "${prefix}package.json";
      exec = if name == "osv-scanner-typescript" then check.exec else inProject check.exec;
    };
in
lib.optionalAttrs (config.languages.javascript.enable or false) (
  lib.mapAttrs project {
    # The rules that need no types; warnings fail too.
    oxlint = {
      exec = "oxlint --deny-warnings --no-error-on-unmatched-pattern";
      fast = true;
      packages = [ pkgs.oxlint ];
    };
    knip = {
      exec = "knip --no-progress";
      fast = true;
    };
    # Boundaries are the repo's to write, in dependency-cruiser's configuration: off until the repo turns it on, and
    # then `assay preset typescript` adds dependency-cruiser, which is not in nixpkgs.
    dependency-cruiser = {
      exec = ''if command -v depcruise >/dev/null; then depcruise --validate -- .; else echo "depcruise is not on the PATH: assay preset typescript adds dependency-cruiser to the project's development dependencies while this check is on"; exit 127; fi'';
      fast = true;
      enable = false;
    };
    # Types and the type-aware rules in one program: --type-check reports the TypeScript compiler's diagnostics, so
    # tsc does not run. An unused oxlint-disable directive fails, as an unused @ts-expect-error does (TS2578).
    oxlint-type-aware = {
      exec = "oxlint --type-aware --type-check --deny-warnings --report-unused-disable-directives-severity=error --no-error-on-unmatched-pattern";
      packages = [ pkgs.oxlint ];
    };
    vitest = {
      exec = ''assay-vitest "$ASSAY_DIR/vitest"'';
      coverage = "$ASSAY_DIR/vitest/lcov.info";
      packages = [ helpers ];
    };
    # The advisories on the dependency versions the change adds or changes, never on the ones it leaves alone. Named
    # apart from Python's, which a repo with both languages also runs.
    osv-scanner-typescript = {
      exec = "assay builtin osv-scanner ${lib.escapeShellArg "${prefix}pnpm-lock.yaml"}";
      packages = [ pkgs.osv-scanner ];
    };
  }
)
