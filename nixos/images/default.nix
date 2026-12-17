# { <name> = "<repository>:<tag>@<digest>"; } from the FROM lines of ./Dockerfile
{ lib }:
lib.listToAttrs (map (m: lib.nameValuePair (builtins.elemAt m 1) (builtins.elemAt m 0))
  (lib.filter (m: m != null) (map (builtins.match "FROM ([^ ]+) AS ([^ ]+)") (lib.splitString "\n" (builtins.readFile ./Dockerfile)))))
