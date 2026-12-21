#!/bin/bash
# vcc_gateway_stereo.sh - merge the true per-leg CARRIER/DIALER style recording
# produced by the patched agi-VDAD_ALL_outbound.agi (writes <name>-in.wav /
# <name>-out.wav into /var/spool/asterisk/monitorS/ ONLY when a campaign has
# stereo_recording=CUSTOMER) into a single real stereo MP3, named S_<name>-all.mp3
# so admins can visually recognize it in the recordings UI (same convention as
# VICIdial's native S_ stereo recordings). Updates recording_log so the
# existing VICIdial admin web UI serves it exactly like any other recording link
# (Apache alias /RECORDINGS/ -> monitorDONE/ already in place, no web changes needed).
# Only processes calls whose name-timestamp is >= GW_SINCE: historical recordings
# are never touched. Disable: touch /etc/vcc_gateway_stereo.disable

set -u
SINCE="${GW_SINCE:?set GW_SINCE=YYYYmmddHHMMSS}"
SRC="${GW_SRC:-/var/spool/asterisk/monitorS}"
MP3="${GW_MP3:-/var/spool/asterisk/monitorDONE/MP3}"
RAWBAK="${GW_RAWBAK:-/var/spool/vcc_gateway_stereo_raw}"
MINAGE="${GW_MINAGE:-120}"
MAXFILES="${GW_MAXFILES:-60}"
RAWBAK_RETENTION_DAYS="${GW_RAWBAK_DAYS:-2}"
LOG=/var/log/vcc_gateway_stereo.log
CONF=/etc/astguiclient.conf

[ -e /etc/vcc_gateway_stereo.disable ] && exit 0
exec 9>/var/lock/vcc_gateway_stereo.lock
flock -n 9 || exit 0
mkdir -p "$RAWBAK" "$SRC"

# pre-flight: required binaries present (graceful no-op if not, no crash/spam)
for bin in sox lame soxi mysql stat mktemp awk; do
  command -v "$bin" >/dev/null 2>&1 || { echo "$(date '+%F %T') ABORT missing binary: $bin" >> "$LOG"; exit 0; }
done

g() { grep "^$1" "$CONF" | sed 's/.*=> *//'; }
DB_SERVER=$(g VARDB_server); DB_USER=$(g VARDB_user); DB_PASS=$(g VARDB_pass); DB_NAME=$(g VARDB_database)
SERVER_IP=$(g VARserver_ip)
export MYSQL_PWD="$DB_PASS"   # password via environment, not on the command line (visible in ps)
MYSQL="mysql --connect-timeout=5 -h $DB_SERVER -u$DB_USER $DB_NAME -N"

# pre-flight: DB reachable (graceful no-op if not, avoids per-file error spam)
$MYSQL -e "SELECT 1;" >/dev/null 2>>"$LOG" || { echo "$(date '+%F %T') ABORT db unreachable" >> "$LOG"; exit 0; }

tmp=""
cleanup() { [ -n "$tmp" ] && rm -f "$tmp"; }
trap cleanup EXIT

count=0
for f in "$SRC"/*-in.wav; do
  [ -f "$f" ] || continue
  [ "$count" -ge "$MAXFILES" ] && break

  base="${f%-in.wav}"; name=$(basename "$base")
  tsdigits=$(echo "${name%%_*}" | tr -d '-')
  case "$tsdigits" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
    *) continue ;;
  esac
  [ "$tsdigits" -ge "$SINCE" ] 2>/dev/null || continue

  out="${base}-out.wav"
  [ -f "$out" ] || continue

  mtime=$(stat -c %Y "$f" 2>/dev/null) || continue
  age=$(( $(date +%s) - mtime ))
  [ "$age" -ge "$MINAGE" ] || continue

  sz1=$(stat -c %s "$f" 2>/dev/null); sleep 2; sz2=$(stat -c %s "$f" 2>/dev/null)
  [ -n "$sz1" ] && [ "$sz1" = "$sz2" ] || continue

  # must be a genuine stereo-flagged call (recording_log_stereo row exists for this name)
  recording_id=$($MYSQL -e "select recording_id from recording_log_stereo where filename='$name' order by recording_id desc limit 1;" 2>>"$LOG" | head -1)
  [ -n "$recording_id" ] || { echo "$(date '+%F %T') SKIP-nolog $name" >> "$LOG"; continue; }

  target="$MP3/S_${name}-all.mp3"
  [ -e "$target" ] && { mv -f "$f" "$out" "$RAWBAK/" 2>/dev/null; continue; }

  tmp=$(mktemp /tmp/gwst.XXXXXX.wav)
  # VCC timing: the two raw sides END together but the customer file (r) starts a few seconds late (and the agent file can too),
  # so a plain merge puts the customer too early. Pad the START of the shorter side by the length difference (sanity cap 0.3-30 s).
  lA="$out"; lC="$f"; tA=""; tC=""; padnote=""
  ga=$(soxi -D "$out" 2>/dev/null); gc=$(soxi -D "$f" 2>/dev/null)
  padC=$(awk -v a="${ga:-0}" -v c="${gc:-0}" 'BEGIN{d=a-c; if(d>0.3 && d<30) printf "%.3f", d; else print 0}')
  padA=$(awk -v a="${ga:-0}" -v c="${gc:-0}" 'BEGIN{d=c-a; if(d>0.3 && d<30) printf "%.3f", d; else print 0}')
  # 2026-12-18: a length difference alone does not prove a late start (call 20261217-111047: sides started together, one just ended early,
  # the blind pad shifted the agent 3.1 s). Padding is now opt-in (GW_PAD=1); vcc_sfix.py aligns against the mono recording instead.
  [ "${GW_PAD:-0}" = "1" ] || { padC=0; padA=0; }
  if [ "$padC" != "0" ]; then tC=$(mktemp /tmp/gwstC.XXXXXX.wav); if sox "$f" "$tC" pad "$padC" 0 2>>"$LOG"; then lC="$tC"; padnote=" padR=${padC}s"; fi; fi
  if [ "$padA" != "0" ]; then tA=$(mktemp /tmp/gwstA.XXXXXX.wav); if sox "$out" "$tA" pad "$padA" 0 2>>"$LOG"; then lA="$tA"; padnote=" padL=${padA}s"; fi; fi
  if sox -M "$lA" "$lC" "$tmp" 2>>"$LOG" \
     && lame --quiet -m s -b 64 "$tmp" "$target" 2>>"$LOG" \
     && [ "$(soxi -c "$target" 2>/dev/null)" = "2" ]; then
    seconds=$(soxi -D "$tmp" 2>/dev/null | cut -d. -f1)
    [ -n "$seconds" ] || seconds=0
    minutes=$(awk "BEGIN{printf \"%.2f\", $seconds/60}")
    HTTP='http'; [ "${GW_HTTPS:-0}" = "1" ] && HTTP='https'
    $MYSQL -e "UPDATE recording_log SET filename='S_${name}',location='${HTTP}://${SERVER_IP}/RECORDINGS/MP3/S_${name}-all.mp3',length_in_sec='${seconds}',length_in_min='${minutes}' WHERE recording_id='${recording_id}';" 2>>"$LOG"
    $MYSQL -e "UPDATE recording_log_stereo SET length_in_sec='${seconds}',processing_log=CONCAT(IFNULL(processing_log,''),'|merged: $(date '+%F %T')') WHERE recording_id='${recording_id}';" 2>>"$LOG"
    # VCC: hand the raw sides to vcc_sfix.py (it expects ORIG/S_<name>-in.wav = agent, -out.wav = customer) so any drift is re-aligned
    [ -d /var/spool/asterisk/monitorDONE/ORIG ] && { cp -p "$out" "/var/spool/asterisk/monitorDONE/ORIG/S_${name}-in.wav"; cp -p "$f" "/var/spool/asterisk/monitorDONE/ORIG/S_${name}-out.wav"; } 2>/dev/null
    mv -f "$f" "$out" "$RAWBAK/" 2>/dev/null
    echo "$(date '+%F %T') OK $name -> S_${name}-all.mp3 (${seconds}s)${padnote}" >> "$LOG"
    count=$((count+1))
  else
    echo "$(date '+%F %T') FAIL $name" >> "$LOG"
    rm -f "$target"
  fi
  rm -f "$tmp" "$tA" "$tC"; tmp=""
done

# bounded retention: raw backups older than N days are safe to reclaim (already merged)
find "$RAWBAK" -type f -mtime "+${RAWBAK_RETENTION_DAYS}" -delete 2>/dev/null

exit 0
