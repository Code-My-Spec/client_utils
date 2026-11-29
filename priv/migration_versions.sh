#!/bin/sh
# Fails when two migrations in one folder share a version: Ecto then refuses to
# run any of them. Seen live: two works each added one at the same version, and
# each passed alone. Run at a project's root; folders are priv/*/migrations.
status=0
for dir in ${1:-priv}/*/migrations; do
  [ -d "$dir" ] || continue
  dups=$(ls "$dir" | sed -n 's/^\([0-9]\{1,\}\)_.*/\1/p' | sort | uniq -d)
  if [ -n "$dups" ]; then
    echo "$dir has more than one migration at version: $(echo $dups)" >&2
    status=1
  fi
done
exit $status
