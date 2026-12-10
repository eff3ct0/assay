# languages.javascript.directory (absolute, or relative to the devenv root, which is the repo root), relative to the
# repo root: "" at the root. The oxfmt check's JavaScript pattern, TypeScript's checks and the typescript preset's
# directory use it.
{ config, lib }:
let
  root = config.devenv.root;
  dir = config.languages.javascript.directory;
  relative =
    if dir == root then
      ""
    else if lib.hasPrefix "${root}/" dir then
      lib.removePrefix "${root}/" dir
    else
      dir;
  trimmed = lib.removeSuffix "/" (lib.removePrefix "./" relative);
in
if trimmed == "." then "" else trimmed
