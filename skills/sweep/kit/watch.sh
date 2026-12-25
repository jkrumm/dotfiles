#!/bin/bash
# one line per new rows.md or report.md, per sweep terminal that is blocked, gone or idle for 3 checks, and per usage step
D=@DIR@; seen=$D/.seen; touch $seen; prev=$D/.prev; : > $prev
declare idlef=$D/.idle; : > $idlef
while true; do
  for f in $D/inbox/*.md; do
    [ -f "$f" ] || continue
    k="$f $(stat -f %m "$f")"; grep -qxF "$k" $seen || { echo "$k" >> $seen; echo "inbox: $f changed"; }
  done
  for f in $D/out/*/rows.md $D/out/*/report.md; do
    [ -f "$f" ] || continue
    grep -qxF "$f" $seen || { echo "$f" >> $seen; echo "new file: $f"; }
  done
  hc ls 2>/dev/null | jq -r '.terminals[]|select((.name//"")|startswith("@TAG@-") and (startswith("@TAG@-supervisor")|not))|"\(.name) \(.status)"' > $D/.now
  # every change of state since the last check, except to working
  if [ -s $prev ]; then grep -vxFf $prev $D/.now | grep -v ' working$' | while read -r n s; do echo "terminal $n is now $s"; done
    awk '{print $1}' $prev | while read -r n; do grep -q "^$n " $D/.now || echo "terminal $n is gone"; done; fi
  cp $D/.now $prev
  # usage steps: 5-hour window from 70 %, week from 80 %, for every account
  claude-account usage 2>/dev/null | grep -E '^[a-z0-9]+ .*7d ' | while read -r l; do acc=${l%% *}
    h=$(sed -nE 's/.* 5h ([0-9]+)%.*/\1/p' <<<"$l"); k=$(sed -nE 's/.* 7d ([0-9]+)%.*/\1/p' <<<"$l"); hr=$(date +%d%H)
    for t in 70 80 90 96; do [ "${h:-0}" -ge $t ] && ! grep -qxF "$acc 5h $t ${hr%?}" $seen && { echo "$acc 5h $t ${hr%?}" >> $seen; echo "$acc 5-hour window at $h % (step $t)"; }; done
    for t in 80 90 96; do [ "${k:-0}" -ge $t ] && ! grep -qxF "$acc 7d $t" $seen && { echo "$acc 7d $t" >> $seen; echo "$acc week at $k % (step $t)"; }; done
  done
  sw=$(sysctl -n vm.swapusage | awk '{gsub("M","",$6); print int($6)}'); fr=$(memory_pressure | awk '/free percentage/{gsub("%","");print $5}')
  if [ "${fr:-99}" -lt 20 ] || [ "${sw:-0}" -gt 14000 ]; then b=$(date +%H%M | cut -c1-3); grep -qxF "mem $b" $seen || { echo "mem $b" >> $seen; echo "memory low: free $fr %, swap $sw MB"; }; fi
  sp=$(pgrep -f '^bun apps/server/src/main.ts' | head -1); fm=$(footprint -p $sp 2>/dev/null | awk '/Footprint/{for(i=1;i<=NF;i++) if($i=="Footprint:"){v=$(i+1);u=$(i+2)}; print int(u=="GB"?v*1024:v); exit}')
  [ "${fm:-0}" -gt 2500 ] && { b=$(date +%H%M | cut -c1-3); grep -qxF "srv $b" $seen || { echo "srv $b" >> $seen; echo "factory server holds $fm MB"; }; }
  sleep 60
done
