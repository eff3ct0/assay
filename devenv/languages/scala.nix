{
  config,
  lib,
  pkgs,
}:
lib.optionalAttrs (config.languages.scala.enable or false) (
  lib.mapAttrs (_: check: { requires = "build.sbt"; } // check) {
    scalafmt = {
      # Use scalafmt's native-image version check on the JVM: even for complex HOCON, a mismatch prints the
      # bundled version to set instead of starting the dynamic (downloading) runner.
      # Every file git sees goes to scalafmt, so the project's own includePaths and excludePaths choose what to
      # check (custom extensions too) while ignored files stay out. They go in one argument file, which keeps a
      # single JVM; scalafmt trims its lines, so a name that ends in a blank or holds a newline goes as an argument
      # instead. With no file, scalafmt would walk the whole tree; with none matching, there is nothing to check.
      exec = ''
        set -o pipefail
        export JDK_JAVA_OPTIONS="''${JDK_JAVA_OPTIONS:-} -Dscalafmt.native-image=true"
        all=$ASSAY_DIR/scalafmt-all list=$ASSAY_DIR/scalafmt-files err=$ASSAY_DIR/scalafmt-stderr
        assay-files >"$all" || exit
        args=()
        while IFS= read -r -d "" f; do
          if [[ $f == *$'\n'* || $f == *[[:space:]] ]]; then args+=("./$f"); else printf './%s\n' "$f"; fi
        done <"$all" >"$list"
        if [ -s "$list" ]; then args+=("@$list"); fi
        if [ ''${#args[@]} -eq 0 ]; then exit 0; fi
        rc=0
        scalafmt --test --respect-project-filters "''${args[@]}" 2>"$err" || rc=$?
        cat "$err" >&2
        if [ "$rc" -ne 0 ] && grep -q 'Error$NoMatchingFiles' "$err"; then exit 0; fi
        exit "$rc"
      '';
      fast = true;
      packages = [
        pkgs.scalafmt
        (pkgs.callPackage ../../nix/check-helpers.nix { })
      ];
    };
    scala-compile = {
      exec = "env -u SBT_TPOLECAT_DEV sbt --server --batch ';compile;Test/compile'";
      packages = [ (config.languages.scala.sbt.package or pkgs.sbt) ];
    };
    scalafix.exec = "env -u SBT_TPOLECAT_DEV sbt --server --batch 'scalafixAll --check'";
    scala-test = {
      exec = ''
        set -o pipefail
        env -u SBT_TPOLECAT_DEV sbt --server --batch --no-colors \
          ';set Global / cacheStores := Seq(new sbt.util.InMemoryActionCacheStore);coverage;testFull;coverageReport' | tee "$ASSAY_DIR/sbt-coverage.log" &&
        ${pkgs.python3}/bin/python ${./scala-coverage.py} "$ASSAY_DIR"
      '';
      coverage = "$ASSAY_DIR/scala-cobertura.xml";
    };
  }
)
