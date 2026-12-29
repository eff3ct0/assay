# assay's default checks, as a function of { config, lib, pkgs } returning
# { <name> = { exec; fast; enable ? true; requires ? null; coverage ? null; packages ? [ ]; }; }. The module sets each
# check field with lib.mkDefault, so a plain definition in the repo overrides it; turning one off, redefining its exec
# or changing its coverage is a loosening, which needs `assay.checks.<name>.reason`. `packages` are the tools the
# check runs, which join the repo's devenv whether the check is on or not; those of a check off by default, only once
# the repo turns it on. test/defaults/*.json hold the configuration these give, which nix/checks.nix compares with the
# module's and the bats suite runs. The built-in checks, which every repo runs, and the opt-in ones, off until a repo
# turns them on, are here; each language's, on when the repo enables the language, in languages/ (TypeScript's with
# languages.javascript.enable); and the mutation check, which Rust and TypeScript share.
args@{
  config,
  lib,
  pkgs,
}:
let
  javascript = config.languages.javascript or { enable = false; };
  rust = config.languages.rust or { enable = false; };
  lean4 = config.languages.lean4 or { enable = false; };

  # languages.javascript.directory, relative to the repo root: "" at the root.
  javascriptDir = import ./languages/javascript-directory.nix { inherit config lib; };

  # Markdown and YAML in every repo; a JavaScript project's own files under its directory. TOML never: cargo and uv
  # write it. The scope lives here, not in a configuration file, so that it is the same wherever .oxfmtrc.json sits.
  oxfmtPatterns = [
    "**/*.{md,mdx,yml,yaml}"
  ]
  ++ lib.optional javascript.enable (
    lib.optionalString (javascriptDir != "") "${javascriptDir}/"
    + "**/*.{js,jsx,mjs,cjs,ts,tsx,mts,cts,json,jsonc,json5,css,scss,less,html,vue}"
  );

  # The analyzer: qlty where its static binary runs; radarlint, a JVM, only for the languages it analyzes.
  qlty = pkgs.callPackage ../nix/qlty.nix { };
  radarlint = pkgs.callPackage ../nix/radarlint.nix { };
  # The languages the mutation check runs, each with the manifest it needs; with one alone, the check requires it.
  mutationLanguages =
    lib.optional rust.enable {
      name = "rust";
      manifest = "Cargo.toml";
    }
    ++ lib.optional javascript.enable {
      name = "typescript";
      manifest = lib.optionalString (javascriptDir != "") "${javascriptDir}/" + "package.json";
    };

  radarlintNeeded = builtins.any (l: config.languages.${l}.enable or false) [
    "python"
    "scala"
  ];
in
{
  # GitHub workflows: syntax, expressions, and shellcheck over `run:` blocks (nixpkgs wraps actionlint with it).
  actionlint = {
    exec = "actionlint";
    fast = true;
    requires = ".github/workflows/*";
    packages = [ pkgs.actionlint ];
  };
  agents-md = {
    exec = "assay builtin agents-md";
    fast = true;
  };
  # The repo's ast-grep rules, whose opt-in is sgconfig.yml, and the rule packs it turns on (assay.rulePacks), which
  # are an opt-in of their own.
  ast-grep = {
    exec = "assay builtin ast-grep";
    fast = true;
    requires = if config.assay.rulePacks == [ ] then "sgconfig.yml" else null;
    packages = [ pkgs.ast-grep ];
  };
  commit-trailers = {
    exec = "assay builtin commit-trailers";
    fast = true;
  };
  # The new findings among those `assay findings` shows; it builds nothing, but analyzes too slowly for every commit.
  findings = {
    exec = "assay builtin findings";
    fast = false;
    packages =
      lib.optional (lib.meta.availableOn pkgs.stdenv.hostPlatform qlty) qlty
      ++ lib.optional radarlintNeeded radarlint;
  };
  # The repo's Lean proofs, a Lake package in lean/: lake build --wfail, lake check's axiom audit, the conformance
  # vectors and the links between each proof and the files it abstracts. On with languages.lean4.enable, for a repo
  # whose code is Lean; a repo of another language turns it on in its devenv.nix (assay.checks.lean.enable = true),
  # without declaring Lean as one of its languages. It brings the language's package when that is on, nixpkgs' lean4
  # (Lake included) otherwise, and bubblewrap, the sandbox lake check runs the package in.
  lean = {
    exec = "assay builtin lean";
    fast = false;
    inherit (lean4) enable;
    requires = "lean/lakefile.*";
    packages = [
      (if lean4.enable then lean4.package else pkgs.lean4)
      pkgs.bubblewrap
    ];
  };
  gitleaks = {
    exec = "assay builtin gitleaks";
    fast = true;
    packages = [ pkgs.gitleaks ];
  };
  # The fix is the same command without --check.
  oxfmt = {
    exec = lib.concatStringsSep " " (
      [ "oxfmt --check --no-error-on-unmatched-pattern" ] ++ map lib.escapeShellArg oxfmtPatterns
    );
    fast = true;
    packages = [ pkgs.oxfmt ];
  };
  # Each enabled language whose preset applies is in .assay-preset.json; the fix is the command it prints.
  preset = {
    exec = "assay builtin preset";
    fast = true;
  };
  suppressions = {
    exec = "assay builtin suppressions";
    fast = true;
  };
  # TLC over the repo's TLA+ models: each tla/<Name>.cfg against tla/<Name>.tla. Off by default, since on it would
  # bring Java 21 into every repo's devenv for a tool few repos use: a repo turns it on in its devenv.nix
  # (assay.checks.tla.enable = true), which brings tlaplus18 (TLC 1.8.0) into its devenv.
  tla = {
    exec = "assay builtin tla";
    fast = false;
    enable = false;
    requires = "tla/*.cfg";
    packages = [ pkgs.tlaplus18 ];
  };
}
// lib.optionalAttrs (mutationLanguages != [ ]) {
  # Mutation testing on the change, Rust's (cargo-mutants --in-diff) and TypeScript's (StrykerJS over the change's
  # lines), each language's command apart. Off by default: its cost scales with the change's size times the test
  # suite, and each equivalent mutant needs an exception. Turning it on tightens, so a repo needs no reason. On, it
  # fails when a mutant on new code survives. StrykerJS, which is not in nixpkgs, comes from the project's
  # node_modules, where TypeScript's preset adds it while the check is on.
  mutation = {
    exec = lib.concatStringsSep " " ([ "assay builtin mutation" ] ++ map (l: l.name) mutationLanguages);
    fast = false;
    enable = false;
    requires =
      if builtins.length mutationLanguages == 1 then (builtins.head mutationLanguages).manifest else null;
    packages = lib.optional rust.enable pkgs.cargo-mutants;
  };
}
// import ./languages/nix.nix args
// import ./languages/bash.nix args
// import ./languages/python.nix args
// import ./languages/scala.nix args
// import ./languages/typescript.nix args
// import ./languages/rust.nix args
