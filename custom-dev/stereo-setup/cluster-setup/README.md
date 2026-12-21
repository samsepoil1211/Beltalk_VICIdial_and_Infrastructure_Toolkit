# Stereo setup - VICIdial cluster (Asterisk nodes + DB/web server)

One-click, reversible stereo recording setup for a VICIdial **cluster**. Run `cluster_deploy.sh` from any machine that has
key-based root SSH to every server. It pushes this folder to each server, runs `stereo_setup.sh` there and **stops at the first failure**.

```bash
cd cluster-setup
cp cluster.conf.example cluster.conf     # edit: NODES (Asterisk nodes), WEB (agent web / DB server), PROFILE, ...
./cluster_deploy.sh preflight            # read-only, all servers
./cluster_deploy.sh install              # preflight everywhere -> one question -> web server(s) -> DB flags (once) -> nodes one by one -> verify
./cluster_deploy.sh status               # read-only
./cluster_deploy.sh pause | resume       # stop / start all stereo cron work at once
./cluster_deploy.sh rollback             # every server back to its state before install
```
Options: `-c FILE`, `--only HOST` (one server), `--yes`, `--dry-run` (prints what it would do).

## Why a cluster is different
* In a cluster the **agent web (manual dialing) usually lives on the DB/web server, not on an Asterisk node** - patching a node's own copy does nothing. List that server under `WEB`; `stereo_setup.sh` patches only what exists on each server (web file on the web server, AGI + gateway + re-align on the nodes).
* The **DB flags are shared**: `ENABLE_DB=1` applies them once (on `DB_RUNNER`) - old values are saved on that server and restored by `rollback`. Inbound stereo needs every in-group `stereo_recording=CUSTOMER`, outbound needs the campaign flag.
* Preflight runs on **every** server first; if one fails nothing is changed anywhere.
* The same engine (`stereo_setup.sh`) and the same profiles (`native` / `full`) as the standalone package - see the standalone-setup README for what each does, the safety design and the known limits.

## Per-server commands (without the controller)
Copy this folder to a server and run `./stereo_setup.sh preflight|install|check|status|rollback --profile native|full` there.

## Notes
* Tested end to end (install, re-install, status, pause/resume, rollback, failed preflight, failed patch) against a stand-in file tree with `--dry-run` and a fake SSH; preflight verified read-only against a real VICIdial dialer. Run `preflight` first on your own cluster and start with one node (`--only`) before the rest.
* After a VICIdial upgrade run `./cluster_deploy.sh check`; re-run `install` if a server reports "still gated".
* `cluster.conf` is yours: keep it out of version control.
