#!/bin/bash
# cluster_deploy.sh - one-click stereo setup for a VICIdial CLUSTER (Asterisk nodes + DB/web server).
# Run it from any machine that can SSH (as root, key based) to every server. It pushes this folder to each server and runs
# stereo_setup.sh there, in a safe order: preflight on ALL servers first (read-only; nothing is changed unless every one passes),
# then the web server(s), then the DB flags (once), then the Asterisk nodes one by one. It stops at the first failure.
#
#   cp cluster.conf.example cluster.conf && edit it
#   ./cluster_deploy.sh preflight                 # read-only
#   ./cluster_deploy.sh install                   # asks once, then does everything
#   ./cluster_deploy.sh status | check            # read-only, all servers
#   ./cluster_deploy.sh pause | resume            # stop / start all the cron work at once (no file changes)
#   ./cluster_deploy.sh rollback                  # every server back to its state before install
#   ./cluster_deploy.sh uninstall                 # rollback + remove the scripts
# Options: -c FILE (default ./cluster.conf)   --only HOST (act on one server)   --yes (no question)   --dry-run (print, do nothing)
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"; CONF="$HERE/cluster.conf"; ONLY=""; YES=0; DRY=0
ACTION="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do case "$1" in -c) CONF="$2"; shift;; --only) ONLY="$2"; shift;; --yes|-y) YES=1;; --dry-run) DRY=1;; *) echo "unknown option $1"; exit 2;; esac; shift; done
case "$ACTION" in preflight|install|status|check|pause|resume|rollback|uninstall) ;; *) sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit 2;; esac
[ -f "$CONF" ] || { echo "no config $CONF (copy cluster.conf.example)"; exit 1; }
SSH_USER=root; SSH_PORT=22; SSH_KEY=""; NODES=""; WEB=""; PROFILE=native; SINCE=""; ENABLE_DB=0; DB_RUNNER=""; HTTPS=1
# shellcheck disable=SC1090
. "$CONF"
REMOTE_DIR="${REMOTE_DIR:-/root/vcc-stereo-setup}"; SSH_BIN="${SSH_BIN:-ssh}"
case "$PROFILE" in native|full) ;; *) echo "PROFILE must be native or full"; exit 1;; esac
[ -n "$NODES$WEB" ] || { echo "NODES and WEB are both empty"; exit 1; }
HOSTS=""; for h in $WEB $NODES; do case " $HOSTS " in *" $h "*) ;; *) HOSTS="$HOSTS $h";; esac; done
[ -n "$ONLY" ] && HOSTS="$ONLY"
[ -n "$DB_RUNNER" ] || DB_RUNNER="$(echo $WEB $NODES | awk '{print $1}')"
[ -n "$SINCE" ] || SINCE="$(date +%Y%m%d%H%M%S)"
SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -p "$SSH_PORT"); [ -n "$SSH_KEY" ] && SSHO+=(-i "$SSH_KEY")
say(){ echo "[cluster] $*"; }
rsh(){ local h="$1"; shift; if [ "$DRY" = 1 ]; then echo "   (dry) ssh $SSH_USER@$h $*"; return 0; fi; "$SSH_BIN" "${SSHO[@]}" "$SSH_USER@$h" "$@"; }
push(){ local h="$1"; if [ "$DRY" = 1 ]; then echo "   (dry) push stereo_setup.sh + files/ to $h:$REMOTE_DIR"; return 0; fi
  tar czf - -C "$HERE" stereo_setup.sh files | rsh "$h" "mkdir -p '$REMOTE_DIR' && tar xzf - -C '$REMOTE_DIR' && chmod +x '$REMOTE_DIR/stereo_setup.sh'"; }
runon(){ local h="$1" act="$2"; shift 2; rsh "$h" "cd '$REMOTE_DIR' && ./stereo_setup.sh $act --profile $PROFILE $* </dev/null"; }
is_web(){ case " $WEB " in *" $1 "*) return 0;; esac; return 1; }

say "action=$ACTION  profile=$PROFILE  servers:$HOSTS  since=$SINCE  enable-db=$ENABLE_DB (on $DB_RUNNER)"
case "$ACTION" in
  install)
    say "step 1/3: preflight on every server (read-only)"; bad=0
    for h in $HOSTS; do echo "=== $h"
      if ! push "$h"; then echo "   cannot reach $h (ssh/tar failed)"; bad=$((bad+1)); continue; fi
      out="$(runon "$h" preflight --since "$SINCE" 2>&1)"; rc=$?
      echo "$out" | grep -E "FAIL|WARN|PASSED|FAILED|DB flags|conf_engine|ERROR"; [ "$rc" = 0 ] || bad=$((bad+1))
    done
    [ "$bad" = 0 ] || { say "preflight failed on $bad server(s) - NOTHING was changed"; exit 1; }
    if [ "$YES" != 1 ] && [ "$DRY" != 1 ]; then read -r -p "[cluster] Install profile '$PROFILE' on:$HOSTS ? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || { say "cancelled"; exit 1; }; fi
    say "step 2/3: web server(s) first, then the Asterisk nodes (stops at the first failure)"
    order=""; for h in $HOSTS; do is_web "$h" && order="$order $h"; done; for h in $HOSTS; do is_web "$h" || order="$order $h"; done
    done_list=""
    for h in $order; do
      echo "=== $h"; extra="--since $SINCE --yes"; [ "$HTTPS" = 0 ] && extra="$extra --http"; [ "$ENABLE_DB" = 1 ] && [ "$h" = "$DB_RUNNER" ] && extra="$extra --enable-db"
      if runon "$h" install $extra; then done_list="$done_list $h"; else
        say "FAILED on $h. Already installed:${done_list:- none}. Undo this server: ./cluster_deploy.sh rollback --only $h   (the script rolls back its own partial changes only when you run it)"; exit 1; fi
    done
    say "step 3/3: verify"; for h in $order; do runon "$h" check || echo "   !! check reported problems on $h"; done
    say "DONE. Watch: ./cluster_deploy.sh status";;
  preflight) for h in $HOSTS; do echo "=== $h"; push "$h" && runon "$h" preflight --since "$SINCE"; done;;
  status|check) for h in $HOSTS; do echo "=== $h"; push "$h" && runon "$h" "$ACTION"; done;;
  pause|resume) for h in $HOSTS; do echo "=== $h"; push "$h" && runon "$h" "$ACTION"; done;;
  rollback|uninstall)
    if [ "$YES" != 1 ] && [ "$DRY" != 1 ]; then read -r -p "[cluster] $ACTION on:$HOSTS ? [y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || { say "cancelled"; exit 1; }; fi
    for h in $HOSTS; do echo "=== $h"; push "$h" && runon "$h" "$ACTION"; done;;
esac
