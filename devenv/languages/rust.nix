# Rust's default checks, on with languages.rust.enable (see ../defaults.nix for the shape), each skipped without
# Cargo.toml at the root and run from there. cargo, rustfmt and clippy are the repo's toolchain, which
# languages.rust brings; the standalone CLIs come from nixpkgs: cargo-shear, cargo-deny and cargo-llvm-cov, which needs
# the toolchain's llvm-tools component (the repo's rust-toolchain.toml lists it). Every cargo command takes the whole
# workspace, so that a root whose default-members leave a crate out still checks it. A Cargo.toml with no target is a
# broken project, not an empty one: cargo fails on it, and so do the checks.
{
  config,
  lib,
  pkgs,
}:
let
  helpers = pkgs.callPackage ../../nix/check-helpers.nix { };
  requireCargoProject = _: check: check // { requires = "Cargo.toml"; };
in
lib.optionalAttrs (config.languages.rust.enable or false) (
  lib.mapAttrs requireCargoProject {
    # The fix is the same command without --check.
    cargo-fmt = {
      exec = "cargo fmt --all --check";
      fast = true;
    };
    # Dependencies the code never uses.
    cargo-shear = {
      exec = "cargo shear";
      fast = true;
      packages = [ pkgs.cargo-shear ];
    };
    # Warnings fail. -F, not -D, for allow_attributes: a crate-level #![allow] lifts a -D, while under -F it is a
    # compile error, so every suppression is an #[expect] with its reason, which fails once it silences nothing.
    # too_many_arguments is off because complexity has one source, qlty's smells. These flags override the repo's
    # [lints] in Cargo.toml, where it sets every other lint's level.
    clippy.exec = "cargo clippy --workspace --all-targets -- -D warnings -F clippy::allow_attributes -F clippy::allow_attributes_without_reason -A clippy::too_many_arguments";
    # Licenses, bans and sources hold on the whole tree, through the preset's deny.toml. An allowed license no
    # dependency uses is no defect.
    cargo-deny = {
      exec = "cargo deny check --allow license-not-encountered licenses bans sources";
      packages = [ pkgs.cargo-deny ];
    };
    # The advisories on the dependency versions the change adds or changes, never on the ones it leaves alone.
    cargo-deny-advisories = {
      exec = "assay builtin cargo-deny-advisories";
      packages = [ pkgs.cargo-deny ];
    };
    # Tests under cargo-llvm-cov, with proptest's seed fixed (proptest 1.7.0 or later reads PROPTEST_RNG_SEED).
    cargo-test = {
      exec = ''PROPTEST_RNG_SEED=$ASSAY_SEED assay-cargo-test "$ASSAY_DIR/cargo-test"'';
      coverage = "$ASSAY_DIR/cargo-test/lcov.info";
      packages = [
        helpers
        pkgs.cargo-llvm-cov
      ];
    };
  }
)
