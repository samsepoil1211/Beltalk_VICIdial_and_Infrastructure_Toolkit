#!/bin/bash
# stereo_setup.sh - one-click VICIdial stereo recording setup for ONE server (standalone, or one node/web server of a cluster).
#
#   ./stereo_setup.sh preflight  [options]     read-only: can this server take the setup?
#   ./stereo_setup.sh install    [options]     apply it (takes a restore point first)
#   ./stereo_setup.sh status                   what is installed + recent results
#   ./stereo_setup.sh check                    verify the installed setup (exit 1 on any FAIL)
#   ./stereo_setup.sh pause | resume           stop / start the cron jobs' work at once (no file changes)
#   ./stereo_setup.sh rollback                 undo the newest install (files, cron, DB flags) from its restore point
#   ./stereo_setup.sh uninstall                rollback + remove the scripts
#
# Profiles (--profile):
#   native   VICIdial already records its own S_ stereo files (system_settings.stereo_recording + conference 8309).
#            Installs ONLY vcc_sfix.py, which re-aligns the drifting sides against the normal mono recording.  (default)
#   full     Gateway-style stereo for servers where the native stereo does not work (e.g. MEETME): patches the VICIdial
#            AGI/web sources, installs vcc_gateway_stereo.sh (merges the raw sides into S_<name>-all.mp3) and vcc_sfix.py.
#
# Options:
#   --since YYYYmmddHHMMSS   only calls that start at/after this are processed (default: now)
#   --enable-db              ALSO set the DB flags (system_settings.stereo_recording=1, all in-groups and campaigns = CUSTOMER).
#                            Old values are saved in the restore point and put back by rollback. In a cluster run it ONCE (the DB is shared).
#   --http                   gateway writes http:// recording links (default https://)
#   --yes                    do not ask for confirmation
# Pieces that do not exist on this server (no Asterisk, no web) are skipped automatically, so the same command works on a
# standalone box, a cluster Asterisk node and a cluster DB/web server.
#
# Test hook: VCC_TEST_ROOT=/some/dir runs everything against a fake file tree and a file instead of the real crontab.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; FILES="$HERE/files"
R="${VCC_TEST_ROOT:-}"
SBIN="$R/usr/local/sbin"; ETC="$R/etc"; RESTROOT="$R/root/vcc_stereo_setup_restore"
CONF="$R/etc/astguiclient.conf"; MON="$R/var/spool/asterisk"; WEB="$R/srv/www/htdocs/agc/vdc_db_query.php"
AGI_DIR="$R/var/lib/asterisk/agi-bin"; TRUNK="$R/usr/src/astguiclient/trunk"
DIS_GW="$ETC/vcc_gateway_stereo.disable"; DIS_SF="$ETC/vcc_sfix.disable"
TAGGW='# VCC stereo gateway'; TAGSF='# VCC stereo re-align'

say(){ echo "[stereo_setup] $*"; }
ok(){ echo "  OK   $*"; }; bad(){ echo "  FAIL $*"; FAILS=$((FAILS+1)); }; warn(){ echo "  WARN $*"; }
die(){ echo "[stereo_setup] ERROR: $*" >&2; exit 1; }

# ---- crontab (real or test file) ----
cron_get(){ if [ -n "$R" ]; then cat "$R/crontab.txt" 2>/dev/null; else crontab -l 2>/dev/null; fi; }
cron_set(){ if [ -n "$R" ]; then cat > "$R/crontab.txt"; else crontab -; fi; }

# ---- dialer DB ----
g(){ grep "^$1" "$CONF" 2>/dev/null | head -1 | sed 's/.*=> *//' | tr -d ' \r'; }
M(){ MYSQL_PWD="$(g VARDB_pass)" mysql --connect-timeout=5 -h "$(g VARDB_server)" -P "$(g VARDB_port | grep . || echo 3306)" -u"$(g VARDB_user)" "$(g VARDB_database)" -N "$@"; }

is_node(){ [ -d "$AGI_DIR" ] && [ -d "$MON" ]; }          # has Asterisk (+ recordings)
has_web(){ [ -f "$WEB" ]; }                                # serves the agent web (manual dial)

PROFILE=native; SINCE=""; ENABLE_DB=0; HTTPS=1; YES=0
ACTION="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do case "$1" in
  --profile) PROFILE="${2:-}"; shift;; --since) SINCE="${2:-}"; shift;; --enable-db) ENABLE_DB=1;;
  --http) HTTPS=0;; --yes|-y) YES=1;; *) die "unknown option $1";; esac; shift; done
case "$PROFILE" in native|full) ;; *) die "--profile must be native or full";; esac
[ -z "$SINCE" ] || echo "$SINCE" | grep -qE '^[0-9]{14}$' || die "--since must be 14 digits YYYYmmddHHMMSS"
if [ -z "$SINCE" ]; then   # not given: keep the start time of an earlier install (re-running must not drop the backlog)
  SINCE="$(sed -n 's/^SFIX_SINCE=//p' "$ETC/vcc_sfix.conf" 2>/dev/null | head -1)"
  [ -n "$SINCE" ] || SINCE="$(date +%Y%m%d%H%M%S)"
fi

# ------------------------------------------------------------------ preflight
preflight(){
  FAILS=0; say "preflight on $(hostname) (profile $PROFILE)"
  [ -f "$CONF" ] && ok "VICIdial config $CONF" || bad "no $CONF - this is not a VICIdial server"
  if [ -f "$CONF" ]; then
    M -e "select 1" >/dev/null 2>&1 && ok "dialer DB reachable" || bad "cannot reach the dialer DB with the credentials in $CONF"
  fi
  is_node && ok "Asterisk node (recordings dir $MON)" || warn "no Asterisk/recordings here - gateway + re-align will be skipped"
  has_web && ok "agent web present ($WEB)" || warn "no agent web here - manual-dial patch will be skipped"
  if is_node; then
    for b in python3 sox lame soxi mysql flock awk; do command -v $b >/dev/null 2>&1 && ok "binary $b" || bad "missing binary: $b"; done
    python3 -c 'import sys; sys.exit(0 if sys.version_info>=(3,6) else 1)' 2>/dev/null && ok "python >= 3.6" || bad "python3 >= 3.6 needed"
    [ -d "$MON/monitorDONE/ORIG" ] && ok "monitorDONE/ORIG present" || bad "no $MON/monitorDONE/ORIG (re-align needs the raw sides)"
    [ -d "$MON/monitorDONE/MP3" ] && ok "monitorDONE/MP3 present" || bad "no $MON/monitorDONE/MP3"
    free=$(df -Pk "$MON" 2>/dev/null | awk 'NR==2{print int($4/1048576)}'); [ "${free:-0}" -ge 3 ] && ok "free disk ${free} GB" || bad "free disk under 3 GB"
    [ "$PROFILE" = full ] && { command -v perl >/dev/null 2>&1 && ok "perl (AGI syntax check)" || bad "perl missing"; }
  fi
  [ "$PROFILE" = full ] && has_web && { command -v php >/dev/null 2>&1 && ok "php (syntax check of the web file)" || bad "php missing (needed to syntax-check the web patch)"; }
  if [ -f "$CONF" ] && M -e "select 1" >/dev/null 2>&1; then
    ce=$(M -e "select group_concat(distinct conf_engine) from servers" 2>/dev/null | tail -1); [ -n "$ce" ] && say "conf_engine(s) on record: $ce"
    ss=$(M -e "select stereo_recording from system_settings" 2>/dev/null | tail -1)
    cc=$(M -e "select sum(stereo_recording='CUSTOMER'),count(*) from vicidial_campaigns" 2>/dev/null | tail -1)
    ig=$(M -e "select sum(stereo_recording='CUSTOMER'),count(*) from vicidial_inbound_groups" 2>/dev/null | tail -1)
    say "DB flags now: system stereo_recording=${ss:-?}   campaigns CUSTOMER/total: ${cc:-?}   in-groups CUSTOMER/total: ${ig:-?}"
    [ "$PROFILE" = native ] && [ "${ss:-0}" != "1" ] && warn "profile native expects VICIdial's own stereo to be on (system_settings.stereo_recording=1); re-align has nothing to do until it is"
  fi
  [ -e "$DIS_GW" ] || [ -e "$DIS_SF" ] && warn "a disable flag is set ($DIS_GW / $DIS_SF)"
  [ "$FAILS" = 0 ] && say "preflight PASSED" || say "preflight FAILED ($FAILS problem(s)) - nothing was changed"
  return $FAILS
}

# ------------------------------------------------------------------ install
install_files(){ # backup a file into the restore point and record it
  local p="$1"; [ -e "$p" ] || return 0; local k; k="$(echo "$p" | md5sum | cut -c1-12)"
  cp -p "$p" "$RP/files/$k" && echo "$k|$p" >> "$RP/files.map"; }
do_install(){
  preflight || die "preflight failed"
  if [ "$YES" != 1 ] && [ -t 0 ]; then read -r -p "Install profile '$PROFILE' on $(hostname)? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || die "cancelled"; fi
  TS=$(date +%Y%m%d-%H%M%S); RP="$RESTROOT/$TS"; mkdir -p "$RP/files"; : > "$RP/files.map"
  cron_get > "$RP/crontab.before"; echo "PROFILE=$PROFILE SINCE=$SINCE ENABLE_DB=$ENABLE_DB" > "$RP/meta"
  for f in "$SBIN/vcc_sfix.py" "$SBIN/vcc_gateway_stereo.sh" "$ETC/vcc_sfix.conf" \
           "$AGI_DIR/agi-VDAD_ALL_outbound.agi" "$AGI_DIR/agi-VDAD_ALL_inbound.agi" "$WEB" \
           "$TRUNK/agi/agi-VDAD_ALL_outbound.agi" "$TRUNK/agi/agi-VDAD_ALL_inbound.agi" "$TRUNK/www/agc/vdc_db_query.php"; do install_files "$f"; done
  say "restore point: $RP"
  python3 -m py_compile "$FILES/vcc_sfix.py" 2>/dev/null || die "vcc_sfix.py does not compile"; rm -rf "$FILES/__pycache__"
  bash -n "$FILES/vcc_gateway_stereo.sh" || die "vcc_gateway_stereo.sh has a syntax error"

  if [ "$PROFILE" = full ]; then
    VCC_ROOT="$R" python3 "$FILES/patch_vicidial_sources.py" || die "source patch failed (restore point $RP; run: $0 rollback)"
    VCC_ROOT="$R" python3 "$FILES/patch_vicidial_sources.py" --check >/dev/null || die "some VICIdial files could not be patched (version differs?) - run rollback: $0 rollback"
  fi
  if is_node; then
    mkdir -p "$SBIN" "$MON/monitorS" "/var/lib/vcc_sfix" 2>/dev/null
    [ -d "$MON/monitorDONE" ] && chown --reference="$MON/monitorDONE" "$MON/monitorS" 2>/dev/null; chmod 775 "$MON/monitorS" 2>/dev/null
    install -m 755 "$FILES/vcc_sfix.py" "$SBIN/vcc_sfix.py"
    echo "SFIX_SINCE=$SINCE" > "$ETC/vcc_sfix.conf"
    GWL="*/3 * * * * GW_SINCE=$SINCE GW_HTTPS=$HTTPS nice -n 19 ionice -c3 /usr/local/sbin/vcc_gateway_stereo.sh >/dev/null 2>&1  $TAGGW (pause: touch /etc/vcc_gateway_stereo.disable)"
    SFL="*/3 * * * * nice -n 19 ionice -c3 /usr/bin/python3 /usr/local/sbin/vcc_sfix.py --scan >/dev/null 2>&1  $TAGSF (pause: touch /etc/vcc_sfix.disable)"
    SFB="@reboot sleep 150 && nice -n 19 ionice -c3 /usr/bin/python3 /usr/local/sbin/vcc_sfix.py --scan >/dev/null 2>&1  $TAGSF: catch up after a reboot"
    { cron_get | grep -v -e 'vcc_sfix' -e 'vcc_gateway_stereo'; echo "$SFB"; echo "$SFL"
      if [ "$PROFILE" = full ]; then install -m 755 "$FILES/vcc_gateway_stereo.sh" "$SBIN/vcc_gateway_stereo.sh"; echo "$GWL"; fi; } | cron_set
  fi
  if [ "$ENABLE_DB" = 1 ]; then
    { echo "-- values before stereo_setup $TS (restored by rollback)"
      M -e "select concat('UPDATE system_settings SET stereo_recording=''',stereo_recording,''';') from system_settings"
      M -e "select concat('UPDATE vicidial_inbound_groups SET stereo_recording=''',stereo_recording,''' WHERE group_id=''',group_id,''';') from vicidial_inbound_groups"
      M -e "select concat('UPDATE vicidial_campaigns SET stereo_recording=''',stereo_recording,''' WHERE campaign_id=''',campaign_id,''';') from vicidial_campaigns"; } > "$RP/db_before.sql"
    [ "$(grep -c '^UPDATE' "$RP/db_before.sql")" -gt 0 ] || die "could not read the DB flags - nothing changed in the DB (run rollback to undo the files)"
    M -e "UPDATE system_settings SET stereo_recording=1; UPDATE vicidial_inbound_groups SET stereo_recording='CUSTOMER'; UPDATE vicidial_campaigns SET stereo_recording='CUSTOMER';" || die "DB update failed"
    say "DB flags set (old values saved in $RP/db_before.sql)"
  fi
  say "installed. Check: $0 check   Status: $0 status   Undo: $0 rollback"
  do_check || say "check reported problems (see above)"
}

# ------------------------------------------------------------------ check / status
do_check(){
  FAILS=0; echo "== $(hostname)"
  if is_node; then
    [ -x "$SBIN/vcc_sfix.py" ] && ok "vcc_sfix.py installed" || bad "vcc_sfix.py missing"
    cron_get | grep -q 'vcc_sfix.py --scan' && ok "re-align cron present" || bad "re-align cron missing"
    if [ -x "$SBIN/vcc_gateway_stereo.sh" ]; then
      cron_get | grep -q 'vcc_gateway_stereo.sh' && ok "gateway cron present" || bad "gateway cron missing"
      [ -d "$MON/monitorS" ] && ok "monitorS dir present" || bad "monitorS missing (MixMonitor would fail)"
      grep -q '${GW_PAD:-0}" = "1"' "$SBIN/vcc_gateway_stereo.sh" && ok "blind start-pad is opt-in (GW_PAD)" || bad "blind start-pad is active in the gateway"
      pgrep -f AST_manager_send.pl >/dev/null 2>&1 && ok "AST_manager_send.pl running" || warn "AST_manager_send.pl not running (manual-dial stereo needs it)"
    fi
    [ -e "$DIS_GW" ] || [ -e "$DIS_SF" ] && bad "a disable flag is set" || ok "no disable flags"
  fi
  inst="$(ls -1 "$RESTROOT" 2>/dev/null | grep -v '^done$' | tail -1)"; ip="$(sed -n 's/.*PROFILE=\([a-z]*\).*/\1/p' "$RESTROOT/$inst/meta" 2>/dev/null | head -1)"
  [ -n "$ip" ] || ip="$PROFILE"
  if [ "$ip" = full ]; then   # profile full also patches VICIdial sources (the DB/web server of a cluster has no gateway but needs the web patch)
    VCC_ROOT="$R" python3 "$FILES/patch_vicidial_sources.py" --check >/dev/null 2>&1 && ok "VICIdial source gates removed (live + trunk copies)" || bad "some VICIdial files are still gated (run: python3 files/patch_vicidial_sources.py)"
  fi
  return $FAILS
}
do_status(){
  echo "== $(hostname)"; echo "restore points: $(ls "$RESTROOT" 2>/dev/null | grep -v '^done$' | tr '\n' ' ')"
  echo "cron lines: $(cron_get | grep -c -e vcc_sfix -e vcc_gateway_stereo)   paused: gateway=$([ -e "$DIS_GW" ] && echo YES || echo no) realign=$([ -e "$DIS_SF" ] && echo YES || echo no)"
  [ -f "$ETC/vcc_sfix.conf" ] && echo "re-align since: $(cat "$ETC/vcc_sfix.conf")"
  for f in "$R/var/lib/vcc_sfix/state2.txt"; do [ -f "$f" ] && { echo "re-align results:"; awk '{print $2}' "$f" | sort | uniq -c | sed 's/^/   /'; }; done
  [ -f "$R/var/log/vcc_gateway_stereo.log" ] && { echo "gateway log (last 3):"; tail -3 "$R/var/log/vcc_gateway_stereo.log" | cut -c1-160 | sed 's/^/   /'; }
  [ -f "$R/var/log/vcc_sfix.log" ] && { echo "re-align log (last 3):"; tail -3 "$R/var/log/vcc_sfix.log" | cut -c1-160 | sed 's/^/   /'; }
  do_check
}

# ------------------------------------------------------------------ rollback
do_rollback(){
  # Goes back to the state BEFORE the first install: the oldest restore point holds the original files, crontab and DB flags.
  first="$(ls -1 "$RESTROOT" 2>/dev/null | grep -v '^done$' | head -1)"; [ -n "$first" ] || die "no restore point in $RESTROOT"
  RP="$RESTROOT/$first"; say "rolling back to the state saved in $RP"
  touch "$DIS_GW" "$DIS_SF" 2>/dev/null
  while IFS='|' read -r k p; do [ -n "$k" ] || continue; [ -f "$RP/files/$k" ] || continue
    cp -p "$RP/files/$k" "$p.vccback" && mv -f "$p.vccback" "$p" && echo "  restored $p"; done < "$RP/files.map"
  # files that did not exist before the first install are removed
  for f in "$SBIN/vcc_sfix.py" "$SBIN/vcc_gateway_stereo.sh" "$ETC/vcc_sfix.conf"; do
    grep -q "|$f\$" "$RP/files.map" || { [ -e "$f" ] && rm -f "$f" && echo "  removed $f (was not there before)"; }; done
  cron_set < "$RP/crontab.before"; echo "  crontab restored"
  for d in $(ls -1 "$RESTROOT" | grep -v '^done$'); do   # oldest restore point that saved DB flags holds the original values
    if [ -f "$RESTROOT/$d/db_before.sql" ]; then
      M < "$RESTROOT/$d/db_before.sql" && echo "  DB flags restored from $d" || echo "  !! DB restore failed - run $RESTROOT/$d/db_before.sql by hand"; break; fi; done
  rm -f "$DIS_GW" "$DIS_SF"
  mkdir -p "$RESTROOT/done"; for d in $(ls -1 "$RESTROOT" | grep -v '^done$'); do mv "$RESTROOT/$d" "$RESTROOT/done/$d.$$"; done
  say "rolled back (restore points moved to $RESTROOT/done). Stereo files already produced stay as they are."
}
do_uninstall(){ do_rollback; rm -f "$SBIN/vcc_sfix.py" "$SBIN/vcc_gateway_stereo.sh"; say "uninstalled"; }

case "$ACTION" in
  preflight) preflight;;
  install)   do_install;;
  status)    do_status;;
  check)     do_check;;
  pause)     touch "$DIS_GW" "$DIS_SF"; say "paused (cron still fires but exits at once)";;
  resume)    rm -f "$DIS_GW" "$DIS_SF"; say "resumed";;
  rollback)  do_rollback;;
  uninstall) do_uninstall;;
  *) sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 2;;
esac
