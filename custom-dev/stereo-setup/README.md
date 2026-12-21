# Stereo setup

One-click, reversible setup of stereo call recordings (agent = left channel, customer = right channel) on VICIdial.

* [`standalone-setup/`](standalone-setup) - a single server (Asterisk + web + DB on one box)
* [`cluster-setup/`](cluster-setup) - a cluster (Asterisk nodes + DB/web server), driven from one control machine over SSH

Both use the same engine (`stereo_setup.sh`) and the same two profiles: `native` (re-align VICIdial's own drifting S_ stereo files) and
`full` (source patches + gateway merge + re-align for servers where native stereo does not work). Start with `preflight` (read-only).
