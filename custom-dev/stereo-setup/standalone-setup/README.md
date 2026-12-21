# Stereo setup - standalone VICIdial server

One-click, reversible setup of **stereo call recordings** (agent = left channel, customer = right channel) on a single
VICIdial server (Asterisk + web + DB on the same box).

```bash
cd standalone-setup
./stereo_setup.sh preflight --profile native      # read-only: can this server take it?
./stereo_setup.sh install   --profile native      # install (takes a restore point first)
./stereo_setup.sh status                          # what is installed + recent results
./stereo_setup.sh rollback                        # back to the state before the first install
```

## Profiles

| profile | use when | what it does |
|---|---|---|
| `native` (default) | VICIdial already writes its own `S_<name>-all.mp3` stereo files (`system_settings.stereo_recording=1`, conference ext 8309) but the two sides drift apart | installs **only** `vcc_sfix.py`: aligns both sides to the normal mono recording of the same call, puts the dropped silence back, replaces the file only after an independent self-check, keeps the original in `/var/spool/vcc_sfix_backup/` |
| `full` | the server cannot do native stereo (e.g. `conf_engine=MEETME`) | additionally patches the VICIdial AGI/web sources (stereo gates removed, live **and** `/usr/src/astguiclient/trunk` copies so an upgrade does not undo it), installs `vcc_gateway_stereo.sh` (every 3 min: merges the raw per-leg WAVs into `S_<name>-all.mp3`, updates `recording_log`) and `vcc_sfix.py` |

## Options
* `--since YYYYmmddHHMMSS` - only calls starting at/after this are processed (default: now; re-running install keeps the earlier value)
* `--enable-db` - also set `system_settings.stereo_recording=1` and all in-groups / campaigns to `CUSTOMER`; the old values are saved in the restore point and put back by `rollback`
* `--http` - gateway writes `http://` recording links (default `https://`)
* `--yes` - no confirmation question

## Safety
* `preflight` is read-only and must pass (binaries, DB reachable, free disk, ORIG/MP3 dirs, php/perl for the syntax checks of patched files) before `install` changes anything.
* Every file that is touched is copied to `/root/vcc_stereo_setup_restore/<timestamp>/` first (with the crontab and, if `--enable-db`, the old DB values). Patched files are syntax-checked (`perl -c`, `php -l`) and swapped atomically. The web patch finds its gate by context, so it works on any VICIdial build; if the expected code is not found it refuses and changes nothing.
* `rollback` restores files, crontab and DB flags to the state before the **first** install; `uninstall` also removes the scripts. Recordings already produced stay as they are.
* `pause` / `resume` stop/start all cron work at once (`/etc/vcc_gateway_stereo.disable`, `/etc/vcc_sfix.disable`).
* Cron jobs run niced, one at a time, and stop if load is high or free disk < 3 GB.
* Passwords are read from `/etc/astguiclient.conf` at run time and passed through the environment, never stored.

## Known limits (learned in production)
* The two raw sides can drop silence; `vcc_sfix.py` repairs what it can verify. Calls < 3 s, calls where one side is silent, and calls without a matching mono recording are left untouched on purpose. Output is 32 kbps stereo.
* The gateway merge does **not** pad the shorter side by default (`GW_PAD=1` enables the old blind pad). A length difference does not prove a late start; it shifted agent vs customer by 1-3 s on calls whose sides started together.
* Judge results with ffmpeg, not the dialer's own `sox` (it mis-decodes 8 kHz stereo MP3).
* After any VICIdial upgrade run `./stereo_setup.sh check`; if it reports "still gated" run `python3 files/patch_vicidial_sources.py`.

## Files
`stereo_setup.sh` (installer / checker / rollback), `files/vcc_sfix.py`, `files/vcc_gateway_stereo.sh`, `files/patch_vicidial_sources.py`.
Requirements: root, `python3` >= 3.6, `sox`, `lame`, `soxi`, `mysql` client, `flock`; `perl` + `php` for profile `full`.
