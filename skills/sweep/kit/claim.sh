#!/bin/bash
# claim.sh <repo> <plan> <key> <file>...: claim files for a row; exit 1 and claim nothing when another key of another plan holds one
D=@DIR@; repo=$1 plan=$2 key=$3; shift 3
until mkdir $D/.claim.lock 2>/dev/null; do sleep 0.3; done
trap 'rmdir $D/.claim.lock' EXIT
touch $D/files.tsv; bad=0
for f in "$@"; do
  h=$(awk -F'\t' -v r="$repo" -v f="$f" -v p="$plan" '$1==r && $2==f && $3!=p {print $3" "$4; exit}' $D/files.tsv)
  [ -n "$h" ] && { echo "taken: $repo $f by $h"; bad=1; }
done
[ $bad = 1 ] && exit 1
for f in "$@"; do printf '%s\t%s\t%s\t%s\n' "$repo" "$f" "$plan" "$key" >> $D/files.tsv; done
echo "claimed $# for $key"
