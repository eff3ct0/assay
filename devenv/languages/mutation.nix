# The mutation check, which Rust and TypeScript share (see ../defaults.nix for the shape), defined once either language
# is on: mutation testing on the change, Rust's (cargo-mutants --in-diff) and TypeScript's (StrykerJS over the change's
# lines), each language's command apart. Off by default: its cost scales with the change's size times the test suite,
# and each equivalent mutant needs an exception. Turning it on tightens, so a repo needs no reason; on, it fails when a
# mutant on new code survives. cargo-mutants comes from nixpkgs once the check is on; StrykerJS, which is not in
# nixpkgs, from the project's node_modules, where TypeScript's preset adds it while the check is on.
{
  config,
  lib,
  pkgs,
}:
let
  rust = config.languages.rust.enable or false;
  javascript = config.languages.javascript.enable or false;
  javascriptDir = import ./javascript-directory.nix { inherit config lib; };
  # The languages the check runs, each with the manifest it needs; with one alone, the check requires it.
  languages =
    lib.optional rust {
      name = "rust";
      manifest = "Cargo.toml";
    }
    ++ lib.optional javascript {
      name = "typescript";
      manifest = lib.optionalString (javascriptDir != "") "${javascriptDir}/" + "package.json";
    };
in
lib.optionalAttrs (languages != [ ]) {
  mutation = {
    exec = lib.concatStringsSep " " ([ "assay builtin mutation" ] ++ map (l: l.name) languages);
    fast = false;
    enable = false;
    requires = if builtins.length languages == 1 then (builtins.head languages).manifest else null;
    packages = lib.optional rust pkgs.cargo-mutants;
  };
}
