#!/bin/bash
# =============================================================================
#  VICIdial Recording Portal v3 — Low-Load Universal Installer
#  Supports: OpenSUSE/ViciBox, CentOS/RHEL/Alma, Ubuntu/Debian
#  Installs at: https://<domain>/recording
#
#  What changed vs v2 (root causes of the server crashes):
#   - Indexer is a single-instance PHP CLI script (flock) -> no pile-ups
#   - Uses `find -mmin` for incremental scans (no full tree walk each run)
#   - Batched lookups (500 files per query) against VICIdial recording_log
#     + vicidial_list by PRIMARY KEY, instead of 1-2 queries per file
#   - Metadata shadow sync (500k row copy) removed; names stored in the index
#   - Load guard: indexer pauses while the 1-min load average is high
#   - nice + ionice + short sleeps between batches
#   - Web UI polls a tiny endpoint every 60s (not a full search every 10s)
#   - Searches use index-friendly prefix matching + capped COUNT
#   - Apache is RELOADED (graceful), not restarted
#
#  Optional env overrides:
#    PORTAL_ADMIN_PASS=...   (otherwise a random password is generated)
#    RECORDING_DIR=...       (default /var/spool/asterisk/monitorDONE/MP3)
# =============================================================================
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "[ERROR] Run as root."; exit 1; }
for b in php mysql find flock timeout nice crontab; do
    command -v "$b" >/dev/null 2>&1 || { echo "[ERROR] '$b' not found in PATH."; exit 1; }
done
PHPMODS=$(php -m 2>/dev/null || true)     # capture first: `php -m | grep -q` can die of SIGPIPE under pipefail
grep -qi 'pdo_mysql' <<<"$PHPMODS" || { echo "[ERROR] PHP CLI is missing the pdo_mysql extension."; exit 1; }

###############################################################################
# STEP 0 — AUTO-DETECT CONFIG FROM VICIDIAL
###############################################################################
VICI_CONF="/etc/astguiclient.conf"
[ -f "$VICI_CONF" ] || { echo "[ERROR] $VICI_CONF not found. Is VICIdial installed?"; exit 1; }

getconf() { grep "^$1" "$VICI_CONF" | head -1 | sed 's/.*=> *//' | tr -d ' \r\n' || true; }
MYSQL_USER=$(getconf VARDB_user)
MYSQL_PASS=$(getconf VARDB_pass)
MYSQL_HOST=$(getconf VARDB_server)
MYSQL_HOST=${MYSQL_HOST:-localhost}

# Credentials go in a private defaults file (not on the command line / ps)
MYCNF=$(mktemp); chmod 600 "$MYCNF"
trap 'rm -f "$MYCNF"' EXIT
_p=${MYSQL_PASS//\\/\\\\}; _p=${_p//\"/\\\"}
printf '[client]\nuser="%s"\nhost="%s"\npassword="%s"\n' "$MYSQL_USER" "$MYSQL_HOST" "$_p" > "$MYCNF"
mq() { mysql --defaults-extra-file="$MYCNF" "$@"; }

echo "[AUTO] MySQL user: $MYSQL_USER  host: $MYSQL_HOST"
mq -e "SELECT 1;" >/dev/null 2>&1 || { echo "[ERROR] Cannot connect to MySQL with detected credentials."; exit 1; }
echo "[OK] MySQL connection verified"

###############################################################################
# CONFIG
###############################################################################
PORTAL_DB="recording_portal"
VICIDIAL_DB="asterisk"
RECORDING_DIR="${RECORDING_DIR:-/var/spool/asterisk/monitorDONE/MP3}"
PORTAL_ADMIN_USER="admin"
if [ -z "${PORTAL_ADMIN_PASS:-}" ]; then
    PORTAL_ADMIN_PASS=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 14 || true)
fi
LOG="/var/log/recording_portal.log"
PORTAL_BASE="/opt/recording_portal"

if   [ -d /srv/www/htdocs ]; then WEB_ROOT="/srv/www/htdocs"
elif [ -d /var/www/html ];   then WEB_ROOT="/var/www/html"
else WEB_ROOT="/var/www/html"; mkdir -p "$WEB_ROOT"; fi
PORTAL_DIR="$WEB_ROOT/recording"

if command -v a2enmod &>/dev/null || [ -d /etc/apache2 ]; then APACHE_SVC="apache2"; else APACHE_SVC="httpd"; fi
# Which account does Apache REALLY run PHP as? (ViciBox/openSUSE, Alma, Ubuntu all differ.)
# 1) a running worker process  2) the User directive in the config  3) well-known names
APACHE_USER=$(ps -eo user:32=,comm= 2>/dev/null | awk '$2 ~ /^(httpd|apache2)/ && $1 != "root" && $1 != "USER" {print $1; exit}' || true)
if [ -z "$APACHE_USER" ]; then
    APACHE_USER=$(grep -rhE '^[[:space:]]*User[[:space:]]+[A-Za-z0-9_.-]+' /etc/apache2/uid.conf /etc/apache2/httpd.conf /etc/httpd/conf/httpd.conf /etc/httpd/conf.d 2>/dev/null | awk '{print $2}' | head -1 || true)
fi
if [ -z "$APACHE_USER" ] || ! id "$APACHE_USER" &>/dev/null; then
    APACHE_USER=""
    for u in wwwrun apache www-data www nobody; do id "$u" &>/dev/null && { APACHE_USER="$u"; break; }; done
fi
[ -n "$APACHE_USER" ] || { echo "[ERROR] Cannot determine which user Apache runs as."; exit 1; }
APACHE_GROUP=$(id -gn "$APACHE_USER")
echo "[AUTO] Apache runs as: $APACHE_USER:$APACHE_GROUP"

if   [ -d /etc/apache2/vhosts.d ];    then VHOST_DIR="/etc/apache2/vhosts.d"
elif [ -d /etc/httpd/conf.d ];         then VHOST_DIR="/etc/httpd/conf.d"
elif [ -d /etc/apache2/conf-enabled ]; then VHOST_DIR="/etc/apache2/conf-enabled"
else VHOST_DIR="/etc/apache2/vhosts.d"; mkdir -p "$VHOST_DIR"; fi
APACHECTL=$(command -v apachectl || command -v apache2ctl || command -v httpd || true)

log()  { echo "[$(date '+%H:%M:%S')] $*" >> "$LOG"; }
ok()   { echo -e "\033[0;32m ✓\033[0m $*"; }
info() { echo -e "\033[0;36m →\033[0m $*"; }
warn() { echo -e "\033[0;33m !\033[0m $*"; WARNINGS=$((WARNINGS+1)); }
err()  { echo -e "\033[0;31m ✗\033[0m $*"; exit 1; }
WARNINGS=0

echo ""
echo "╔══════════════════════════════════════════════════╗"
echo "║   VICIdial Recording Portal v3 — Installer      ║"
echo "╚══════════════════════════════════════════════════╝"
echo ""
log "Install started"

###############################################################################
# STEP 1 — CLEAN PREVIOUS INSTALL
###############################################################################
# The VICIdial 'cron' user normally has rights ONLY on the asterisk DB, so creating the portal DB
# needs a privileged connection: root via local socket / ~/.my.cnf (standard on VICIdial servers).
GRANT_DB=$(printf '%s' "$PORTAL_DB" | sed 's/_/\\_/g')     # recording_portal -> recording\_portal (literal underscore in GRANT)
if mysql -uroot -e "SELECT 1" >/dev/null 2>&1; then
    ADMIN_ROOT=1; mqa() { mysql -uroot "$@"; }
elif mq -e "CREATE DATABASE IF NOT EXISTS \`$PORTAL_DB\`" >/dev/null 2>&1; then
    ADMIN_ROOT=0; mqa() { mq "$@"; }
else
    echo "[ERROR] MySQL user '$MYSQL_USER' may not create databases and root access is not available here."
    echo "        Run these two lines once as a MySQL admin, then re-run this installer:"
    echo "          CREATE DATABASE \`$PORTAL_DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;"
    echo "          GRANT ALL PRIVILEGES ON \`$GRANT_DB\`.* TO '$MYSQL_USER'@'localhost';"
    exit 1
fi

info "Cleaning previous install (stopping any running indexers)..."
pkill -f "$PORTAL_BASE/indexer" 2>/dev/null || true
pkill -f "$PORTAL_BASE/indexer.py" 2>/dev/null || true
rm -rf "$PORTAL_DIR" "$PORTAL_BASE"
rm -f "$VHOST_DIR/recording_portal.conf"
(crontab -l 2>/dev/null | grep -v "recording_portal" || true) | crontab - 2>/dev/null || true
mqa -e "DROP DATABASE IF EXISTS \`$PORTAL_DB\`;" 2>/dev/null || true
ok "Previous install cleaned"

###############################################################################
# STEP 2 — MYSQL DATABASE
###############################################################################
info "Creating portal database..."
mqa -e "CREATE DATABASE \`$PORTAL_DB\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;" || err "Could not create database $PORTAL_DB"
if [ "$ADMIN_ROOT" = "1" ]; then
    # give the VICIdial DB user rights on THIS database only (every host entry that user has)
    for H in $(mqa -N -e "SELECT Host FROM mysql.user WHERE User='$MYSQL_USER'"); do
        mqa -e "GRANT ALL PRIVILEGES ON \`$GRANT_DB\`.* TO '$MYSQL_USER'@'$H';" || err "Could not grant $MYSQL_USER@$H access to $PORTAL_DB"
    done
fi
mq << SQL
USE \`$PORTAL_DB\`;

CREATE TABLE rec_file_index (
    id            BIGINT AUTO_INCREMENT PRIMARY KEY,
    filename      VARCHAR(255) NOT NULL,
    filepath      VARCHAR(512) NOT NULL,
    phone_number  VARCHAR(20)  DEFAULT NULL,
    phone_rev     VARCHAR(20)  DEFAULT NULL,
    call_date     DATE         DEFAULT NULL,
    call_datetime DATETIME     DEFAULT NULL,
    agent_user    VARCHAR(50)  DEFAULT NULL,
    campaign_id   VARCHAR(50)  DEFAULT NULL,
    lead_id       BIGINT       DEFAULT NULL,
    list_id       BIGINT       DEFAULT NULL,
    duration_sec  INT          DEFAULT NULL,
    file_size_kb  INT          DEFAULT NULL,
    first_name    VARCHAR(50)  DEFAULT NULL,
    last_name     VARCHAR(50)  DEFAULT NULL,
    indexed_at    DATETIME     DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_file (filename),
    INDEX idx_phone   (phone_number, call_datetime),
    INDEX idx_phrev   (phone_rev),
    INDEX idx_dt      (call_datetime),
    INDEX idx_agent   (agent_user, call_datetime),
    INDEX idx_camp_dt (campaign_id, call_datetime),
    INDEX idx_camp_agent (campaign_id, agent_user, call_datetime),
    INDEX idx_list_dt (list_id, call_datetime)
) ENGINE=InnoDB;

CREATE TABLE rec_users (
    id         INT AUTO_INCREMENT PRIMARY KEY,
    username   VARCHAR(50)  NOT NULL UNIQUE,
    pass_hash  VARCHAR(255) NOT NULL,
    full_name  VARCHAR(100) DEFAULT NULL,
    role       ENUM('admin','viewer') DEFAULT 'viewer',
    active     TINYINT(1) DEFAULT 1,
    last_login DATETIME DEFAULT NULL
) ENGINE=InnoDB;

CREATE TABLE rec_sessions (
    token      VARCHAR(64) PRIMARY KEY,
    user_id    INT NOT NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    expires_at DATETIME NOT NULL,
    INDEX idx_exp (expires_at)
) ENGINE=InnoDB;

CREATE TABLE rec_audit (
    id        BIGINT AUTO_INCREMENT PRIMARY KEY,
    user_id   INT NOT NULL,
    action    VARCHAR(20) NOT NULL,
    phone     VARCHAR(20) DEFAULT NULL,
    fname     VARCHAR(255) DEFAULT NULL,
    logged_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_time (logged_at)
) ENGINE=InnoDB;

CREATE TABLE rec_login_fail (
    id           BIGINT AUTO_INCREMENT PRIMARY KEY,
    ip           VARCHAR(45) NOT NULL,
    username     VARCHAR(50) DEFAULT NULL,
    attempted_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_ip (ip, attempted_at),
    INDEX idx_at (attempted_at)
) ENGINE=InnoDB;
SQL
ok "Database created"

HASH=$(P="$PORTAL_ADMIN_PASS" php -r 'echo password_hash(getenv("P"), PASSWORD_BCRYPT);')
mq "$PORTAL_DB" -e "INSERT INTO rec_users (username,pass_hash,full_name,role,active) VALUES ('$PORTAL_ADMIN_USER','$HASH','Portal Administrator','admin',1);"
ok "Admin user created"

###############################################################################
# STEP 3 — DB CREDENTIALS FILE (outside web root, JSON-escaped safely)
###############################################################################
mkdir -p "$PORTAL_BASE" "$PORTAL_DIR/includes"
DBH="$MYSQL_HOST" DBU="$MYSQL_USER" DBP="$MYSQL_PASS" DBN="$PORTAL_DB" VDB="$VICIDIAL_DB" RDIR="$RECORDING_DIR" \
php -r 'echo json_encode(["host"=>getenv("DBH"),"user"=>getenv("DBU"),"pass"=>getenv("DBP"),"db"=>getenv("DBN"),"vici_db"=>getenv("VDB"),"rec_dir"=>getenv("RDIR")]);' > "$PORTAL_DIR/includes/db.json"
chown "$APACHE_USER":"$APACHE_GROUP" "$PORTAL_DIR/includes/db.json"; chmod 640 "$PORTAL_DIR/includes/db.json"
chown root:root "$PORTAL_BASE"; chmod 700 "$PORTAL_BASE"       # indexer + CLI only; Apache does not need /opt

###############################################################################
# STEP 4 — PHP BACKEND
###############################################################################
info "Deploying PHP backend..."
mkdir -p "$PORTAL_DIR"/{api,includes}

cat > "$PORTAL_DIR/includes/config.php" << 'PHPEOF'
<?php
// db.json and .last_run live next to this file (includes/ is denied to web clients by the Apache vhost).
$__c = json_decode(file_get_contents(__DIR__.'/db.json'), true);
define('DB_HOST',  $__c['host']);
define('DB_USER',  $__c['user']);
define('DB_PASS',  $__c['pass']);
define('DB_NAME',  $__c['db']);
define('VICI_DB',  $__c['vici_db']);
define('REC_DIR',  $__c['rec_dir']);
define('SESSION_TTL',      28800);   // 8 hours
define('STATE_FILE',       __DIR__.'/.last_run');
define('LOGIN_MAX_FAILS',  8);       // per IP ...
define('LOGIN_WINDOW_MIN', 15);      // ... within this many minutes
define('EXPORT_MAX_ROWS',  20000);

function db() {
    static $p;
    if (!$p) {
        $p = new PDO('mysql:host='.DB_HOST.';dbname='.DB_NAME.';charset=utf8mb4', DB_USER, DB_PASS,
            [PDO::ATTR_ERRMODE=>PDO::ERRMODE_EXCEPTION, PDO::ATTR_DEFAULT_FETCH_MODE=>PDO::FETCH_ASSOC]);
    }
    return $p;
}
function out($d,$c=200){ http_response_code($c); header('Content-Type: application/json'); header('Cache-Control: no-store'); echo json_encode($d); exit; }
function is_https(){ return !empty($_SERVER['HTTPS']) || (($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https'); }
// REMOTE_ADDR only: forwarded headers are client-controlled and would let an attacker dodge the lockout
function client_ip(){ return $_SERVER['REMOTE_ADDR'] ?? '0.0.0.0'; }
function json_body(){ $b = json_decode(file_get_contents('php://input'), true); return is_array($b) ? $b : []; }
PHPEOF

cat > "$PORTAL_DIR/includes/auth.php" << 'PHPEOF'
<?php
require_once __DIR__.'/config.php';
function auth() {
    $tok = $_COOKIE['rp_tok'] ?? ($_SERVER['HTTP_X_AUTH_TOKEN'] ?? '');
    if (!$tok) out(['error'=>'Unauthorized','redirect'=>true],401);
    $s = db()->prepare('SELECT s.user_id,u.username,u.role,u.full_name FROM rec_sessions s JOIN rec_users u ON u.id=s.user_id WHERE s.token=? AND s.expires_at>NOW() AND u.active=1');
    $s->execute([$tok]);
    $r = $s->fetch();
    if (!$r) out(['error'=>'Session expired','redirect'=>true],401);
    return $r;
}
// Resolve a DB filepath and make sure it really is inside REC_DIR
function safe_path($p) {
    $real = realpath($p); $root = realpath(REC_DIR);
    if (!$real || !$root || strpos($real, $root.DIRECTORY_SEPARATOR) !== 0 || !is_file($real)) return false;
    return $real;
}
PHPEOF

cat > "$PORTAL_DIR/includes/filters.php" << 'PHPEOF'
<?php
// Shared by search.php and export.php. Every filter maps onto an index.
function like_escape($s){ return addcslashes((string)$s, '%_\\'); }
function valid_date($s){
    return is_string($s) && preg_match('/^(\d{4})-(\d{2})-(\d{2})$/', $s, $m) && checkdate((int)$m[2], (int)$m[3], (int)$m[1]);
}
function build_filters(array $q): array {
    $w = []; $p = [];
    $ph = preg_replace('/\D/', '', (string)($q['phone'] ?? ''));
    $ag = trim((string)($q['agent'] ?? ''));
    $cp = trim((string)($q['campaign'] ?? ''));
    $fr = $q['date_from'] ?? '';
    $to = $q['date_to']   ?? '';
    $li = trim((string)($q['list_id'] ?? ''));

    if ($ph !== '') {                       // starts-with OR ends-with; both use an index
        $w[] = '(f.phone_number LIKE ? OR f.phone_rev LIKE ?)';
        $p[] = $ph.'%'; $p[] = strrev($ph).'%';
    }
    if ($ag !== '') { $w[] = 'f.agent_user LIKE ?'; $p[] = like_escape($ag).'%'; }
    if ($cp !== '') { $w[] = 'f.campaign_id=?';     $p[] = $cp; }
    if (valid_date($fr)) { $w[] = 'f.call_datetime>=?'; $p[] = $fr.' 00:00:00'; }
    if (valid_date($to)) { $w[] = 'f.call_datetime<?';  $p[] = date('Y-m-d', strtotime($to.' +1 day')).' 00:00:00'; }
    if ($li !== '' && ctype_digit($li)) { $w[] = 'f.list_id=?'; $p[] = (int)$li; }
    return [$w ? implode(' AND ', $w) : '1=1', $p];
}
PHPEOF

cat > "$PORTAL_DIR/api/login.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
header('Content-Type: application/json');
if ($_SERVER['REQUEST_METHOD'] !== 'POST') { http_response_code(405); exit; }
$b  = json_body();
$u  = trim((string)($b['username'] ?? '')); $pw = (string)($b['password'] ?? '');
if ($u === '' || $pw === '') out(['error' => 'Enter your username and password.'], 400);
$ip = client_ip();

// brute-force lockout (per source IP)
$c = db()->prepare('SELECT COUNT(*) FROM rec_login_fail WHERE ip=? AND attempted_at>DATE_SUB(NOW(),INTERVAL ? MINUTE)');
$c->execute([$ip, LOGIN_WINDOW_MIN]);
if ((int)$c->fetchColumn() >= LOGIN_MAX_FAILS) out(['error' => 'Too many failed attempts. Please wait '.LOGIN_WINDOW_MIN.' minutes and try again.'], 429);

$s = db()->prepare('SELECT id,pass_hash,role,full_name FROM rec_users WHERE username=? AND active=1');
$s->execute([$u]); $row = $s->fetch();
if (!$row || !password_verify($pw, $row['pass_hash'])) {
    db()->prepare('INSERT INTO rec_login_fail(ip,username)VALUES(?,?)')->execute([$ip, substr($u, 0, 50)]);
    usleep(700000);
    out(['error' => 'Incorrect username or password.'], 401);
}
db()->prepare('DELETE FROM rec_login_fail WHERE ip=?')->execute([$ip]);
$tok = bin2hex(random_bytes(32));
db()->prepare('DELETE FROM rec_sessions WHERE expires_at<NOW()')->execute();
// expiry computed by MySQL itself -> no PHP/MySQL timezone mismatch
db()->prepare('INSERT INTO rec_sessions(token,user_id,expires_at)VALUES(?,?,DATE_ADD(NOW(),INTERVAL '.(int)SESSION_TTL.' SECOND))')->execute([$tok, $row['id']]);
db()->prepare('UPDATE rec_users SET last_login=NOW() WHERE id=?')->execute([$row['id']]);
setcookie('rp_tok', $tok, ['expires'=>time()+SESSION_TTL,'path'=>'/','httponly'=>true,'samesite'=>'Strict','secure'=>is_https()]);
out(['ok'=>true,'username'=>$u,'role'=>$row['role'],'full_name'=>$row['full_name']]);
PHPEOF

cat > "$PORTAL_DIR/api/change_password.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
if ($_SERVER['REQUEST_METHOD'] !== 'POST') { http_response_code(405); exit; }
$u  = auth();
$b  = json_body();
$cur = (string)($b['current'] ?? ''); $new = (string)($b['new'] ?? '');
if (strlen($new) < 8)   out(['error' => 'New password must be at least 8 characters.'], 400);
if (strlen($new) > 72)  out(['error' => 'New password must be 72 characters or fewer.'], 400);
if ($new === $cur)      out(['error' => 'New password must be different from the current one.'], 400);
$s = db()->prepare('SELECT pass_hash FROM rec_users WHERE id=?'); $s->execute([$u['user_id']]);
$h = $s->fetchColumn();
if (!$h || !password_verify($cur, $h)) { usleep(700000); out(['error' => 'Current password is incorrect.'], 403); }
db()->prepare('UPDATE rec_users SET pass_hash=? WHERE id=?')->execute([password_hash($new, PASSWORD_BCRYPT), $u['user_id']]);
// sign out every OTHER session of this user
$tok = $_COOKIE['rp_tok'] ?? '';
db()->prepare('DELETE FROM rec_sessions WHERE user_id=? AND token<>?')->execute([$u['user_id'], $tok]);
out(['ok' => true]);
PHPEOF

cat > "$PORTAL_DIR/api/logout.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
$t=$_COOKIE['rp_tok']??'';
if($t) db()->prepare('DELETE FROM rec_sessions WHERE token=?')->execute([$t]);
setcookie('rp_tok','',time()-3600,'/');
out(['ok'=>true]);
PHPEOF

cat > "$PORTAL_DIR/api/check_auth.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
$u=auth(); out(['ok'=>true,'username'=>$u['username'],'role'=>$u['role'],'full_name'=>$u['full_name']]);
PHPEOF

cat > "$PORTAL_DIR/api/health.php" << 'PHPEOF'
<?php
// Unauthenticated liveness probe: proves PHP + config + DB credentials work. Leaks nothing.
header('Content-Type: application/json'); header('Cache-Control: no-store');
try {
    require_once __DIR__.'/../includes/config.php';
    db()->query('SELECT 1');
    echo '{"ok":true}';
} catch (Throwable $e) {
    http_response_code(500);
    echo '{"ok":false}';
}
PHPEOF

# search: index-friendly filters, capped COUNT, no audit spam
cat > "$PORTAL_DIR/api/search.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
require_once __DIR__.'/../includes/filters.php';
$u = auth();
$t0 = microtime(true);
const COUNT_CAP = 10000;
const MAX_OFFSET = 50000;

[$ws, $p] = build_filters($_GET);
$ord = (($_GET['order'] ?? 'desc') === 'asc') ? 'ASC' : 'DESC';
$lm  = min(200, max(10, (int)($_GET['limit'] ?? 100)));
$pg  = max(1, (int)($_GET['page'] ?? 1));
$of  = ($pg - 1) * $lm;
if ($of > MAX_OFFSET) out(['error' => 'That page is too deep to load efficiently. Narrow your filters instead.'], 400);

$total = null; $capped = false;
if (empty($_GET['nocount'])) {          // client skips the count on page 2+ (it already has it)
    $cs = db()->prepare("SELECT COUNT(*) FROM (SELECT 1 FROM rec_file_index f WHERE $ws LIMIT ".(COUNT_CAP+1).") t");
    $cs->execute($p); $total = (int)$cs->fetchColumn();
    $capped = $total > COUNT_CAP; if ($capped) $total = COUNT_CAP;
}

// fetch one extra row to know whether a next page exists
$ds = db()->prepare("
    SELECT f.id,f.filename,f.phone_number,f.call_datetime,f.agent_user,f.campaign_id,f.lead_id,f.list_id,
           f.duration_sec,f.file_size_kb, COALESCE(f.first_name,'') first_name, COALESCE(f.last_name,'') last_name
    FROM rec_file_index f
    WHERE $ws ORDER BY f.call_datetime $ord, f.id $ord LIMIT ".($lm+1)." OFFSET $of");
$ds->execute($p);
$rows = $ds->fetchAll();
$more = count($rows) > $lm;
if ($more) array_pop($rows);
foreach ($rows as &$r) {
    $s = (int)$r['duration_sec'];
    $r['dur'] = ($s > 0) ? sprintf('%d:%02d', intdiv($s, 60), $s % 60) : null;
}
out(['ok'=>true,'total'=>$total,'capped'=>$capped,'page'=>$pg,'limit'=>$lm,'has_more'=>$more,
     'ms'=>round((microtime(true)-$t0)*1000),'rows'=>$rows]);
PHPEOF

cat > "$PORTAL_DIR/api/export.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
require_once __DIR__.'/../includes/filters.php';
$u = auth();
[$ws, $p] = build_filters($_GET);
$st = db()->prepare("SELECT f.call_datetime,f.phone_number,f.first_name,f.last_name,f.agent_user,f.campaign_id,f.list_id,f.lead_id,f.duration_sec,f.file_size_kb,f.filename
    FROM rec_file_index f WHERE $ws ORDER BY f.call_datetime DESC, f.id DESC LIMIT ".(int)EXPORT_MAX_ROWS);
$st->execute($p);
db()->prepare('INSERT INTO rec_audit(user_id,action,phone)VALUES(?,?,?)')->execute([$u['user_id'],'export',null]);

set_time_limit(0);
while (ob_get_level()) ob_end_clean();
header('Content-Type: text/csv; charset=utf-8');
header('Content-Disposition: attachment; filename="recordings_'.date('Ymd_His').'.csv"');
header('Cache-Control: no-store');
$o = fopen('php://output', 'w');
fwrite($o, "\xEF\xBB\xBF");   // BOM so Excel reads UTF-8 names correctly
fputcsv($o, ['Date/Time','Phone','First name','Last name','Agent','Campaign','List ID','Lead ID','Duration (sec)','Size (KB)','Filename']);
// neutralise spreadsheet formula injection from lead names etc.
$safe = fn($v) => (is_string($v) && $v !== '' && strpos("=+-@\t\r", $v[0]) !== false) ? "'".$v : $v;
while ($r = $st->fetch(PDO::FETCH_NUM)) fputcsv($o, array_map($safe, $r));
fclose($o);
PHPEOF

# poll: tiny, constant-time endpoint used by the UI instead of a full search
cat > "$PORTAL_DIR/api/poll.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
auth();
$max = (int)db()->query('SELECT COALESCE(MAX(id),0) FROM rec_file_index')->fetchColumn();
$ts  = @filemtime(STATE_FILE);
$sd  = (string)db()->query('SELECT CURDATE()')->fetchColumn();   // server "today" for the date presets
out(['ok'=>true,'max_id'=>$max,'last_sync_ts'=>$ts ?: null,'server_date'=>$sd]);
PHPEOF

# stats: cached 5 minutes so repeated page loads don't recount the table
cat > "$PORTAL_DIR/api/stats.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
auth();
$cf = sys_get_temp_dir().'/rp_stats_cache.json';
if (is_file($cf) && time()-filemtime($cf) < 300) {
    $c = json_decode(@file_get_contents($cf), true);
    if ($c) out($c);
}
$d = db();
$tot   = (int)$d->query('SELECT COUNT(*) FROM rec_file_index')->fetchColumn();
$camps = $d->query('SELECT campaign_id FROM rec_file_index WHERE campaign_id IS NOT NULL GROUP BY campaign_id ORDER BY campaign_id')->fetchAll(PDO::FETCH_COLUMN);
$tz    = (string)$d->query('SELECT @@system_time_zone')->fetchColumn();
$res = ['ok'=>true,'total'=>$tot,'campaigns'=>$camps,'tz'=>$tz];
@file_put_contents($cf, json_encode($res));
out($res);
PHPEOF

# play: chunked streaming (never loads a whole file into RAM)
cat > "$PORTAL_DIR/api/play.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
$u=auth();
$id=(int)($_GET['id']??0);
if(!$id){http_response_code(400);exit;}
$r=db()->prepare('SELECT filepath,filename,phone_number FROM rec_file_index WHERE id=?');
$r->execute([$id]); $rec=$r->fetch();
$file = $rec ? safe_path($rec['filepath']) : false;
if(!$file){http_response_code(404);echo 'Not found';exit;}

$size=filesize($file); $start=0; $end=$size-1; $code=200;
if(isset($_SERVER['HTTP_RANGE']) && preg_match('/bytes=(\d*)-(\d*)/',$_SERVER['HTTP_RANGE'],$m)){
    if($m[1]!==''){ $start=(int)$m[1]; if($m[2]!=='') $end=min((int)$m[2],$size-1); }
    elseif($m[2]!==''){ $start=max(0,$size-(int)$m[2]); }
    if($start>$end || $start>=$size){ http_response_code(416); header("Content-Range: bytes */$size"); exit; }
    $code=206;
}
// audit only the first request of a play, not every seek
if($start===0) db()->prepare('INSERT INTO rec_audit(user_id,action,phone,fname)VALUES(?,?,?,?)')->execute([$u['user_id'],'play',$rec['phone_number'],$rec['filename']]);

set_time_limit(0);
while(ob_get_level()) ob_end_clean();
http_response_code($code);
header('Content-Type: audio/mpeg');
header('Accept-Ranges: bytes');
header('Content-Length: '.($end-$start+1));
header('Content-Disposition: inline; filename="'.str_replace('"','',$rec['filename']).'"');
if($code===206) header("Content-Range: bytes $start-$end/$size");

$fp=fopen($file,'rb'); fseek($fp,$start); $left=$end-$start+1;
while($left>0 && !feof($fp) && !connection_aborted()){
    $chunk=fread($fp,min(65536,$left));
    if($chunk===false||$chunk==='') break;
    echo $chunk; $left-=strlen($chunk); flush();
}
fclose($fp);
PHPEOF

cat > "$PORTAL_DIR/api/download.php" << 'PHPEOF'
<?php
require_once __DIR__.'/../includes/config.php';
require_once __DIR__.'/../includes/auth.php';
$u=auth();
$id=(int)($_GET['id']??0);
$r=db()->prepare('SELECT filepath,filename,phone_number FROM rec_file_index WHERE id=?');
$r->execute([$id]); $rec=$r->fetch();
$file = $rec ? safe_path($rec['filepath']) : false;
if(!$file){http_response_code(404);exit;}
db()->prepare('INSERT INTO rec_audit(user_id,action,phone,fname)VALUES(?,?,?,?)')->execute([$u['user_id'],'dl',$rec['phone_number'],$rec['filename']]);
set_time_limit(0);
while(ob_get_level()) ob_end_clean();
header('Content-Type: audio/mpeg');
header('Content-Length: '.filesize($file));
header('Content-Disposition: attachment; filename="'.str_replace('"','',$rec['filename']).'"');
readfile($file);
PHPEOF

sed -i "s#__BASE__#$PORTAL_BASE#g" "$PORTAL_DIR/includes/config.php"
ok "PHP backend deployed"

###############################################################################
# STEP 5 — FRONTEND HTML
###############################################################################
info "Deploying frontend..."
cat > "$PORTAL_DIR/index.html" << 'HTMLEOF'
<!DOCTYPE html>
<html lang="en" data-theme="light">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="robots" content="noindex,nofollow">
<title>Recording Portal</title>
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%232b5cff'/%3E%3Cpath d='M7 19v-3a9 9 0 0 1 18 0v3' fill='none' stroke='white' stroke-width='2.4' stroke-linecap='round'/%3E%3Crect x='6' y='18' width='5' height='7' rx='2' fill='white'/%3E%3Crect x='21' y='18' width='5' height='7' rx='2' fill='white'/%3E%3C/svg%3E">
<script>
(function(){try{var t=localStorage.getItem('rp_theme');if(!t)t=matchMedia('(prefers-color-scheme: dark)').matches?'dark':'light';document.documentElement.setAttribute('data-theme',t);}catch(e){}})();
</script>
<style>
:root{
  --font:ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;
  --mono:ui-monospace,SFMono-Regular,Menlo,Consolas,"Liberation Mono",monospace;
  --bg:#f3f5f9; --surface:#ffffff; --surface-2:#f7f9fc; --border:#e4e9f1; --border-strong:#cdd5e2;
  --text:#0f172a; --text-2:#475569; --text-3:#74839a;
  --accent:#2b5cff; --accent-hover:#1e47d6; --accent-soft:#e9efff; --accent-fg:#ffffff;
  --ok:#0e9f6e; --ok-soft:#e5f6ef; --danger:#d92d20; --danger-soft:#fdeceb; --warn:#b45309; --warn-soft:#fef3e2;
  --topbar:#0e1a33; --topbar-fg:#e8edf8; --topbar-muted:#93a2c1;
  --shadow-sm:0 1px 2px rgba(15,23,42,.06); --shadow:0 6px 20px rgba(15,23,42,.08); --shadow-lg:0 18px 50px rgba(15,23,42,.22);
  --radius:12px; --radius-sm:8px; --topbar-h:58px;
}
html[data-theme="dark"]{
  --bg:#0a101d; --surface:#111a2d; --surface-2:#0d1526; --border:#1d2943; --border-strong:#2a3a5c;
  --text:#e7ecf6; --text-2:#a6b3cb; --text-3:#7586a3;
  --accent:#6d8dff; --accent-hover:#8ba4ff; --accent-soft:#18264a; --accent-fg:#0a101d;
  --ok:#34d399; --ok-soft:#0f2a24; --danger:#f87171; --danger-soft:#2d1717; --warn:#fbbf24; --warn-soft:#2c2412;
  --topbar:#0b1426; --shadow-sm:0 1px 2px rgba(0,0,0,.4); --shadow:0 6px 20px rgba(0,0,0,.4); --shadow-lg:0 18px 50px rgba(0,0,0,.6);
}
*,*::before,*::after{box-sizing:border-box}
html{-webkit-text-size-adjust:100%}
body{margin:0;background:var(--bg);color:var(--text);font:14px/1.45 var(--font);-webkit-font-smoothing:antialiased;font-variant-numeric:tabular-nums}
button,input,select{font:inherit;color:inherit}
button{cursor:pointer}
[hidden]{display:none!important}
.sr-only{position:absolute;width:1px;height:1px;margin:-1px;padding:0;overflow:hidden;clip:rect(0,0,0,0);white-space:nowrap;border:0}
:focus-visible{outline:2px solid var(--accent);outline-offset:2px;border-radius:6px}
.icon{width:18px;height:18px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round;flex:none}
.icon.solid{fill:currentColor;stroke:none}
.muted{color:var(--text-3)}
.mono{font-family:var(--mono)}

/* ── buttons & fields ─────────────────────────────────────────────── */
.btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;height:36px;padding:0 14px;border-radius:var(--radius-sm);border:1px solid var(--border-strong);background:var(--surface);font-weight:500;white-space:nowrap;transition:background .12s,border-color .12s,box-shadow .12s,transform .05s}
.btn:hover{background:var(--surface-2);border-color:var(--text-3)}
.btn:active{transform:translateY(1px)}
.btn[disabled]{opacity:.5;cursor:not-allowed;transform:none}
.btn-primary{background:var(--accent);border-color:var(--accent);color:var(--accent-fg)}
.btn-primary:hover{background:var(--accent-hover);border-color:var(--accent-hover)}
.btn-ghost{border-color:transparent;background:transparent}
.btn-ghost:hover{background:var(--accent-soft);border-color:transparent}
.btn-icon{width:36px;padding:0}
.btn-sm{height:30px;padding:0 10px;font-size:13px}
.btn-sm.btn-icon{width:30px;padding:0}
.btn .spin{display:none}
.btn.loading .spin{display:inline-block}
.btn.loading .lbl-ico{display:none}
.spin{width:16px;height:16px;border:2px solid currentColor;border-right-color:transparent;border-radius:50%;animation:spin .7s linear infinite}
@keyframes spin{to{transform:rotate(360deg)}}

.field{display:flex;flex-direction:column;gap:5px;min-width:0}
.field>label{font-size:11px;font-weight:600;letter-spacing:.04em;text-transform:uppercase;color:var(--text-3)}
.input,.select{width:100%;height:38px;padding:0 11px;background:var(--surface);border:1px solid var(--border-strong);border-radius:var(--radius-sm);outline:none;transition:border-color .12s,box-shadow .12s}
.input::placeholder{color:var(--text-3)}
.input:hover,.select:hover{border-color:var(--text-3)}
.input:focus,.select:focus{border-color:var(--accent);box-shadow:0 0 0 3px color-mix(in srgb,var(--accent) 22%,transparent)}
.input-wrap{position:relative}
.input-wrap>.icon{position:absolute;left:11px;top:50%;transform:translateY(-50%);color:var(--text-3);pointer-events:none;width:16px;height:16px}
.input-wrap .input{padding-left:34px}
.input-wrap .reveal{position:absolute;right:4px;top:50%;transform:translateY(-50%)}
.select{appearance:none;padding-right:30px;background-image:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='12' height='12' viewBox='0 0 24 24' fill='none' stroke='%2374839a' stroke-width='3' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpolyline points='6 9 12 15 18 9'/%3E%3C/svg%3E");background-repeat:no-repeat;background-position:right 11px center}
.select.sm{height:30px;font-size:13px;width:auto;padding-left:9px}
input[type=date].input{padding-right:8px}
html[data-theme="dark"] input[type=date]{color-scheme:dark}

/* ── splash + login ───────────────────────────────────────────────── */
#splash{position:fixed;inset:0;z-index:100;display:grid;place-items:center;background:var(--bg)}
#splash .spin{width:30px;height:30px;border-width:3px;color:var(--accent)}
.login{min-height:100vh;display:grid;place-items:center;padding:24px;background:
  radial-gradient(900px 500px at 15% -10%,color-mix(in srgb,var(--accent) 16%,transparent),transparent 60%),
  radial-gradient(800px 500px at 100% 110%,color-mix(in srgb,#7c4dff 14%,transparent),transparent 60%),var(--bg)}
.login-card{width:100%;max-width:410px;background:var(--surface);border:1px solid var(--border);border-radius:18px;box-shadow:var(--shadow-lg);padding:34px 32px 28px}
.brand-mark{width:46px;height:46px;border-radius:13px;display:grid;place-items:center;color:#fff;background:linear-gradient(135deg,#3a6bff,#6a4cff);box-shadow:0 6px 16px rgba(58,107,255,.35)}
.brand-mark .icon{width:24px;height:24px}
.login-card h1{margin:18px 0 4px;font-size:22px;letter-spacing:-.01em}
.login-card .sub{margin:0 0 22px;color:var(--text-2)}
.login-card form{display:flex;flex-direction:column;gap:14px}
.login-card .btn-primary{height:42px;margin-top:4px;font-size:15px}
.alert{display:flex;gap:10px;align-items:flex-start;padding:10px 12px;border-radius:var(--radius-sm);font-size:13px;line-height:1.4}
.alert .icon{margin-top:1px}
.alert-danger{background:var(--danger-soft);color:var(--danger);border:1px solid color-mix(in srgb,var(--danger) 30%,transparent)}
.alert-ok{background:var(--ok-soft);color:var(--ok);border:1px solid color-mix(in srgb,var(--ok) 30%,transparent)}
.login-foot{margin-top:20px;text-align:center;font-size:12px;color:var(--text-3)}

/* ── top bar ──────────────────────────────────────────────────────── */
.topbar{position:sticky;top:0;z-index:30;height:var(--topbar-h);display:flex;align-items:center;gap:14px;padding:0 20px;background:var(--topbar);color:var(--topbar-fg);box-shadow:0 1px 0 rgba(255,255,255,.06),0 4px 14px rgba(0,0,0,.12)}
.topbar .brand{display:flex;align-items:center;gap:11px;font-weight:700;font-size:15px;letter-spacing:-.01em}
.topbar .brand-mark{width:32px;height:32px;border-radius:9px;box-shadow:none}
.topbar .brand-mark .icon{width:18px;height:18px}
.chip-host{display:inline-flex;align-items:center;gap:7px;padding:3px 10px;border-radius:999px;background:rgba(255,255,255,.08);color:var(--topbar-muted);font-size:12px;font-family:var(--mono);max-width:240px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.chip-host::before{content:"";width:7px;height:7px;border-radius:50%;background:#34d399;box-shadow:0 0 0 3px rgba(52,211,153,.2);flex:none}
.topbar .spacer{flex:1}
.topbar .btn-top{height:36px;min-width:36px;padding:0 10px;border:0;border-radius:var(--radius-sm);background:transparent;color:var(--topbar-fg);display:inline-flex;align-items:center;gap:9px}
.topbar .btn-top:hover{background:rgba(255,255,255,.1)}
.avatar{width:28px;height:28px;border-radius:50%;display:grid;place-items:center;color:#fff;font-size:11px;font-weight:700;letter-spacing:.02em;flex:none;background:hsl(var(--h,220) 55% 46%)}
.userbtn .uname{max-width:160px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:13px}
.menu-wrap{position:relative}
.menu{position:absolute;right:0;top:calc(100% + 8px);min-width:220px;background:var(--surface);color:var(--text);border:1px solid var(--border);border-radius:var(--radius);box-shadow:var(--shadow-lg);padding:6px;z-index:50}
.menu .who{padding:10px 12px 8px;border-bottom:1px solid var(--border);margin-bottom:6px}
.menu .who b{display:block;font-size:14px}
.menu .who span{font-size:12px;color:var(--text-3)}
.menu button{width:100%;display:flex;align-items:center;gap:10px;padding:9px 12px;border:0;background:transparent;border-radius:var(--radius-sm);text-align:left}
.menu button:hover{background:var(--accent-soft)}
.menu button.danger{color:var(--danger)}

/* ── page layout ──────────────────────────────────────────────────── */
.page{max-width:1440px;margin:0 auto;padding:22px 22px 40px}
body.has-player .page{padding-bottom:150px}
.card{background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);box-shadow:var(--shadow-sm)}

.stats{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px;margin-bottom:16px}
.stat{padding:14px 16px;display:flex;gap:13px;align-items:center}
.stat .ico{width:38px;height:38px;border-radius:10px;display:grid;place-items:center;background:var(--accent-soft);color:var(--accent);flex:none}
.stat .lbl{font-size:12px;color:var(--text-3);font-weight:500}
.stat .val{font-size:21px;font-weight:700;letter-spacing:-.01em;line-height:1.2}
.stat .val small{font-size:12px;font-weight:500;color:var(--text-3);margin-left:4px}
.stat.live .ico{background:var(--ok-soft);color:var(--ok)}

.filters{padding:16px 18px 14px;margin-bottom:16px}
.filters-grid{display:grid;grid-template-columns:repeat(7,minmax(0,1fr));gap:12px}
.filters-foot{display:flex;flex-wrap:wrap;gap:10px;align-items:center;justify-content:space-between;margin-top:14px;padding-top:12px;border-top:1px dashed var(--border)}
.presets{display:flex;flex-wrap:wrap;gap:6px;align-items:center}
.presets .lbl{font-size:12px;color:var(--text-3);margin-right:2px}
.pill{height:28px;padding:0 12px;border-radius:999px;border:1px solid var(--border-strong);background:var(--surface);font-size:12.5px;font-weight:500;color:var(--text-2);transition:all .12s}
.pill:hover{border-color:var(--accent);color:var(--accent)}
.pill.on{background:var(--accent);border-color:var(--accent);color:var(--accent-fg)}
.filters-actions{display:flex;gap:8px}

.results-head{display:flex;flex-wrap:wrap;gap:10px 16px;align-items:center;justify-content:space-between;padding:14px 18px;border-bottom:1px solid var(--border)}
.results-head h2{margin:0;font-size:15px;letter-spacing:-.005em}
.results-head .summary{font-size:13px;color:var(--text-2);margin-top:1px}
.results-tools{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.chips{display:flex;flex-wrap:wrap;gap:6px;padding:10px 18px;border-bottom:1px solid var(--border);background:var(--surface-2)}
.chip{display:inline-flex;align-items:center;gap:6px;height:26px;padding:0 4px 0 10px;border-radius:999px;background:var(--accent-soft);color:var(--accent);font-size:12.5px;font-weight:500}
.chip b{font-weight:600;color:var(--text)}
.chip button{display:grid;place-items:center;width:20px;height:20px;border-radius:50%;border:0;background:transparent;color:inherit}
.chip button:hover{background:color-mix(in srgb,var(--accent) 22%,transparent)}
.chip .icon{width:12px;height:12px;stroke-width:2.6}
.newbar{display:flex;align-items:center;justify-content:center;gap:10px;padding:9px 14px;background:var(--warn-soft);color:var(--warn);font-size:13px;font-weight:500;border-bottom:1px solid var(--border)}

/* ── table ────────────────────────────────────────────────────────── */
table{width:100%;border-collapse:collapse}
thead th{position:sticky;top:var(--topbar-h);z-index:5;background:var(--surface-2);text-align:left;padding:10px 14px;font-size:11px;font-weight:700;letter-spacing:.05em;text-transform:uppercase;color:var(--text-3);border-bottom:1px solid var(--border);white-space:nowrap}
thead th .sortbtn{display:inline-flex;align-items:center;gap:5px;border:0;background:transparent;padding:0;font:inherit;letter-spacing:inherit;text-transform:inherit;color:inherit}
thead th .sortbtn:hover{color:var(--accent)}
thead th .sortbtn .icon{width:13px;height:13px;transition:transform .15s}
thead th .sortbtn.asc .icon{transform:rotate(180deg)}
tbody td{padding:11px 14px;border-bottom:1px solid var(--border);vertical-align:middle}
tbody tr{transition:background .1s;position:relative}
tbody tr:hover{background:var(--surface-2)}
tbody tr.current{background:var(--accent-soft)}
tbody tr.current td:first-child{box-shadow:inset 3px 0 0 var(--accent)}
tbody tr:last-child td{border-bottom:0}
.c-date .d{font-weight:600}
.c-date .t{font-size:12px;color:var(--text-3);font-family:var(--mono)}
.phone{display:inline-flex;align-items:center;gap:6px}
.phone .num{font-family:var(--mono);font-weight:600;font-size:13.5px;letter-spacing:.01em}
.copybtn{opacity:0;display:grid;place-items:center;width:24px;height:24px;border:0;border-radius:6px;background:transparent;color:var(--text-3);transition:opacity .12s}
tr:hover .copybtn,.copybtn:focus-visible{opacity:1}
.copybtn:hover{background:var(--accent-soft);color:var(--accent)}
.copybtn .icon{width:14px;height:14px}
.cust{max-width:190px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.agent{display:inline-flex;align-items:center;gap:8px}
.agent .avatar{width:24px;height:24px;font-size:10px}
.badge{display:inline-block;padding:2px 9px;border-radius:6px;background:var(--surface-2);border:1px solid var(--border);font-size:12px;font-weight:600;color:var(--text-2)}
.badge.list{font-family:var(--mono);color:var(--accent);background:var(--accent-soft);border-color:transparent}
.dur{font-family:var(--mono);font-weight:600}
.size{display:block;font-size:11.5px;color:var(--text-3)}
.c-actions{white-space:nowrap;text-align:right}
.playbtn{display:inline-grid;place-items:center;width:34px;height:34px;border-radius:50%;border:0;background:var(--accent);color:var(--accent-fg);margin-right:6px;transition:transform .08s,background .12s,box-shadow .12s;box-shadow:0 2px 6px color-mix(in srgb,var(--accent) 40%,transparent)}
.playbtn:hover{background:var(--accent-hover);transform:scale(1.07)}
.playbtn .icon{width:14px;height:14px}
.playbtn .ic-pause{display:none}
tr.is-playing .playbtn .ic-play{display:none}
tr.is-playing .playbtn .ic-pause{display:block}
.nodur{color:var(--text-3)}

/* loading skeleton / states */
.skel{display:block;height:12px;border-radius:6px;background:linear-gradient(90deg,var(--border) 25%,var(--surface-2) 50%,var(--border) 75%);background-size:200% 100%;animation:shimmer 1.3s infinite linear}
@keyframes shimmer{to{background-position:-200% 0}}
.results-body{position:relative;transition:opacity .15s}
.results-body.busy{opacity:.55;pointer-events:none}
.state{display:flex;flex-direction:column;align-items:center;gap:10px;padding:64px 20px;text-align:center}
.state .big{width:56px;height:56px;border-radius:16px;display:grid;place-items:center;background:var(--accent-soft);color:var(--accent)}
.state .big .icon{width:26px;height:26px}
.state.err .big{background:var(--danger-soft);color:var(--danger)}
.state h3{margin:6px 0 0;font-size:16px}
.state p{margin:0;color:var(--text-2);max-width:420px}

.pager{display:flex;flex-wrap:wrap;gap:10px;align-items:center;justify-content:space-between;padding:12px 18px;border-top:1px solid var(--border);background:var(--surface-2);border-radius:0 0 var(--radius) var(--radius)}
.pager .pg{display:flex;align-items:center;gap:8px}
.pager .pn{min-width:70px;text-align:center;font-weight:600;font-size:13px}
.foot-note{margin-top:14px;text-align:center;font-size:12px;color:var(--text-3)}
kbd{font-family:var(--mono);font-size:11px;padding:1px 6px;border-radius:5px;border:1px solid var(--border-strong);border-bottom-width:2px;background:var(--surface);color:var(--text-2)}

/* ── player ───────────────────────────────────────────────────────── */
.player{position:fixed;left:0;right:0;bottom:0;z-index:40;background:var(--surface);border-top:1px solid var(--border);box-shadow:0 -10px 34px rgba(15,23,42,.14);transform:translateY(115%);transition:transform .28s cubic-bezier(.2,.8,.2,1)}
html[data-theme="dark"] .player{box-shadow:0 -10px 34px rgba(0,0,0,.5)}
.player.open{transform:none}
.player-inner{max-width:1440px;margin:0 auto;padding:11px 22px;display:grid;grid-template-columns:minmax(210px,300px) minmax(0,1fr) auto;gap:20px;align-items:center}
.np{display:flex;align-items:center;gap:12px;min-width:0}
.np .art{width:44px;height:44px;border-radius:11px;background:linear-gradient(135deg,#3a6bff,#6a4cff);display:grid;place-items:center;color:#fff;flex:none}
.np .eqbars{display:flex;gap:3px;align-items:flex-end;height:18px}
.np .eqbars i{display:block;width:3px;height:6px;background:#fff;border-radius:2px}
.player.playing .np .eqbars i{animation:eq 0.9s infinite ease-in-out}
.player.playing .np .eqbars i:nth-child(2){animation-delay:-.3s}
.player.playing .np .eqbars i:nth-child(3){animation-delay:-.6s}
@keyframes eq{0%,100%{height:5px}50%{height:18px}}
.np .meta{min-width:0}
.np .meta b{display:block;font-family:var(--mono);font-size:14px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.np .meta span{display:block;font-size:12px;color:var(--text-3);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.transport{display:flex;flex-direction:column;gap:6px;min-width:0}
.ctrls{display:flex;align-items:center;justify-content:center;gap:8px}
.ctrls .btn-icon{border-radius:50%;border-color:transparent;background:transparent;color:var(--text-2)}
.ctrls .btn-icon:hover{background:var(--accent-soft);color:var(--accent)}
.ctrls .main{width:44px;height:44px;background:var(--accent);color:var(--accent-fg);box-shadow:0 3px 10px color-mix(in srgb,var(--accent) 45%,transparent)}
.ctrls .main:hover{background:var(--accent-hover);color:var(--accent-fg)}
.ctrls .main .icon{width:18px;height:18px}
.skip{position:relative}
.skip small{position:absolute;font-size:8.5px;font-weight:800;top:50%;left:50%;transform:translate(-50%,-38%);line-height:1;pointer-events:none}
.scrub{display:flex;align-items:center;gap:10px}
.scrub .time{font-family:var(--mono);font-size:12px;color:var(--text-2);min-width:42px}
.scrub .time.r{text-align:right}
input[type=range]{-webkit-appearance:none;appearance:none;width:100%;height:20px;background:transparent;margin:0;cursor:pointer;--pct:0%}
input[type=range]::-webkit-slider-runnable-track{height:5px;border-radius:3px;background:linear-gradient(to right,var(--accent) var(--pct),var(--border-strong) var(--pct))}
input[type=range]::-moz-range-track{height:5px;border-radius:3px;background:var(--border-strong)}
input[type=range]::-moz-range-progress{height:5px;border-radius:3px;background:var(--accent)}
input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:14px;height:14px;margin-top:-4.5px;border-radius:50%;background:var(--accent);border:2px solid var(--surface);box-shadow:0 1px 4px rgba(0,0,0,.35);transition:transform .1s}
input[type=range]::-moz-range-thumb{width:12px;height:12px;border-radius:50%;background:var(--accent);border:2px solid var(--surface)}
input[type=range]:hover::-webkit-slider-thumb{transform:scale(1.25)}
.player-right{display:flex;align-items:center;gap:6px}
.vol{display:flex;align-items:center;gap:4px;width:116px}
.speed{min-width:48px;font-family:var(--mono);font-size:12px;font-weight:700}

/* ── toasts + dialog ──────────────────────────────────────────────── */
#toasts{position:fixed;right:18px;top:calc(var(--topbar-h) + 12px);z-index:90;display:flex;flex-direction:column;gap:8px;pointer-events:none}
.toast{display:flex;gap:10px;align-items:center;min-width:220px;max-width:360px;padding:11px 14px;border-radius:var(--radius-sm);background:var(--text);color:var(--bg);font-size:13px;font-weight:500;box-shadow:var(--shadow-lg);animation:tin .22s ease-out;pointer-events:auto}
.toast.err{background:var(--danger);color:#fff}
.toast.ok .icon{color:#34d399}
.toast.out{opacity:0;transform:translateY(-6px);transition:all .25s}
@keyframes tin{from{opacity:0;transform:translateY(-8px)}}
dialog{border:1px solid var(--border);border-radius:16px;padding:0;background:var(--surface);color:var(--text);box-shadow:var(--shadow-lg);width:min(420px,calc(100vw - 32px))}
dialog::backdrop{background:rgba(8,13,26,.55);backdrop-filter:blur(2px)}
.dlg-head{display:flex;align-items:center;justify-content:space-between;padding:18px 22px 6px}
.dlg-head h3{margin:0;font-size:17px}
.dlg-body{padding:6px 22px 20px;display:flex;flex-direction:column;gap:13px}
.dlg-body p{margin:0 0 4px;color:var(--text-2);font-size:13px}
.dlg-foot{display:flex;justify-content:flex-end;gap:8px;padding:0 22px 20px}
.hint{font-size:12px;color:var(--text-3)}

/* ── responsive ───────────────────────────────────────────────────── */
@media (max-width:1180px){
  .filters-grid{grid-template-columns:repeat(4,minmax(0,1fr))}
  .stats{grid-template-columns:repeat(2,minmax(0,1fr))}
}
@media (max-width:1000px){
  .table-wrap{overflow-x:auto}
  thead th{position:static}
  .player-inner{grid-template-columns:minmax(0,1fr) auto;grid-template-areas:"np right" "tr tr";gap:10px 14px}
  .np{grid-area:np}.player-right{grid-area:right}.transport{grid-area:tr}
  .vol{display:none}
}
@media (max-width:760px){
  .page{padding:14px 12px 30px}
  .topbar{padding:0 12px;gap:10px}
  .chip-host,.userbtn .uname{display:none}
  .filters-grid{grid-template-columns:repeat(2,minmax(0,1fr))}
  .stats{gap:10px}.stat{padding:11px 12px;gap:10px}.stat .ico{width:32px;height:32px}.stat .val{font-size:17px}
  .login-card{padding:26px 22px}
  thead{display:none}
  table,tbody{display:block}
  tbody tr{display:flex;flex-wrap:wrap;align-items:center;gap:4px 12px;padding:12px 14px;border-bottom:1px solid var(--border)}
  tbody td{display:block;padding:0;border:0}
  tbody tr.current td:first-child{box-shadow:none}
  tbody tr.current{box-shadow:inset 3px 0 0 var(--accent)}
  .c-phone{order:0;flex:1 1 55%}
  .c-actions{order:1;margin-left:auto}
  .c-date{order:2;flex:1 0 100%;display:flex!important;gap:8px;align-items:baseline}
  .c-dur{order:3}.c-cust{order:4}.c-agent{order:5}.c-camp{order:6}.c-list{order:7}
  .copybtn{opacity:1}
  .cust{max-width:none}
  .results-head,.chips,.pager{padding-left:14px;padding-right:14px}
  .ctrls{gap:2px}
  .dsk{display:none}
}
@media (prefers-reduced-motion:reduce){*,*::before,*::after{animation-duration:.001ms!important;animation-iteration-count:1!important;transition-duration:.001ms!important}}
</style>
</head>
<body>

<!-- icon sprite -->
<svg width="0" height="0" style="position:absolute" aria-hidden="true">
  <defs>
    <symbol id="i-headphones" viewBox="0 0 24 24"><path d="M3 18v-6a9 9 0 0 1 18 0v6"/><path d="M21 19a2 2 0 0 1-2 2h-1a2 2 0 0 1-2-2v-3a2 2 0 0 1 2-2h3zM3 19a2 2 0 0 0 2 2h1a2 2 0 0 0 2-2v-3a2 2 0 0 0-2-2H3z"/></symbol>
    <symbol id="i-play" viewBox="0 0 24 24"><polygon points="6 3 20 12 6 21 6 3"/></symbol>
    <symbol id="i-pause" viewBox="0 0 24 24"><rect x="6" y="4" width="4" height="16" rx="1"/><rect x="14" y="4" width="4" height="16" rx="1"/></symbol>
    <symbol id="i-download" viewBox="0 0 24 24"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></symbol>
    <symbol id="i-x" viewBox="0 0 24 24"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></symbol>
    <symbol id="i-search" viewBox="0 0 24 24"><circle cx="11" cy="11" r="8"/><line x1="21" y1="21" x2="16.65" y2="16.65"/></symbol>
    <symbol id="i-refresh" viewBox="0 0 24 24"><polyline points="23 4 23 10 17 10"/><polyline points="1 20 1 14 7 14"/><path d="M3.51 9a9 9 0 0 1 14.85-3.36L23 10M1 14l4.64 4.36A9 9 0 0 0 20.49 15"/></symbol>
    <symbol id="i-copy" viewBox="0 0 24 24"><rect x="9" y="9" width="13" height="13" rx="2" ry="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></symbol>
    <symbol id="i-sun" viewBox="0 0 24 24"><circle cx="12" cy="12" r="5"/><line x1="12" y1="1" x2="12" y2="3"/><line x1="12" y1="21" x2="12" y2="23"/><line x1="4.22" y1="4.22" x2="5.64" y2="5.64"/><line x1="18.36" y1="18.36" x2="19.78" y2="19.78"/><line x1="1" y1="12" x2="3" y2="12"/><line x1="21" y1="12" x2="23" y2="12"/><line x1="4.22" y1="19.78" x2="5.64" y2="18.36"/><line x1="18.36" y1="5.64" x2="19.78" y2="4.22"/></symbol>
    <symbol id="i-moon" viewBox="0 0 24 24"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></symbol>
    <symbol id="i-key" viewBox="0 0 24 24"><path d="M21 2l-2 2m-7.61 7.61a5.5 5.5 0 1 1-7.778 7.778 5.5 5.5 0 0 1 7.777-7.777zm0 0L15.5 7.5m0 0l3 3L22 7l-3-3m-3.5 3.5L19 4"/></symbol>
    <symbol id="i-logout" viewBox="0 0 24 24"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/></symbol>
    <symbol id="i-prev" viewBox="0 0 24 24"><polygon points="19 20 9 12 19 4 19 20"/><line x1="5" y1="19" x2="5" y2="5"/></symbol>
    <symbol id="i-next" viewBox="0 0 24 24"><polygon points="5 4 15 12 5 20 5 4"/><line x1="19" y1="5" x2="19" y2="19"/></symbol>
    <symbol id="i-ccw" viewBox="0 0 24 24"><polyline points="1 4 1 10 7 10"/><path d="M3.51 15a9 9 0 1 0 2.13-9.36L1 10"/></symbol>
    <symbol id="i-cw" viewBox="0 0 24 24"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></symbol>
    <symbol id="i-vol" viewBox="0 0 24 24"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><path d="M19.07 4.93a10 10 0 0 1 0 14.14M15.54 8.46a5 5 0 0 1 0 7.07"/></symbol>
    <symbol id="i-mute" viewBox="0 0 24 24"><polygon points="11 5 6 9 2 9 2 15 6 15 11 19 11 5"/><line x1="23" y1="9" x2="17" y2="15"/><line x1="17" y1="9" x2="23" y2="15"/></symbol>
    <symbol id="i-chev-l" viewBox="0 0 24 24"><polyline points="15 18 9 12 15 6"/></symbol>
    <symbol id="i-chev-r" viewBox="0 0 24 24"><polyline points="9 18 15 12 9 6"/></symbol>
    <symbol id="i-chev-d" viewBox="0 0 24 24"><polyline points="6 9 12 15 18 9"/></symbol>
    <symbol id="i-arrow-d" viewBox="0 0 24 24"><line x1="12" y1="5" x2="12" y2="19"/><polyline points="19 12 12 19 5 12"/></symbol>
    <symbol id="i-eye" viewBox="0 0 24 24"><path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/></symbol>
    <symbol id="i-eye-off" viewBox="0 0 24 24"><path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19m-6.72-1.07a3 3 0 1 1-4.24-4.24"/><line x1="1" y1="1" x2="23" y2="23"/></symbol>
    <symbol id="i-alert" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><line x1="12" y1="8" x2="12" y2="12"/><line x1="12" y1="16" x2="12.01" y2="16"/></symbol>
    <symbol id="i-check" viewBox="0 0 24 24"><path d="M22 11.08V12a10 10 0 1 1-5.93-9.14"/><polyline points="22 4 12 14.01 9 11.01"/></symbol>
    <symbol id="i-mic" viewBox="0 0 24 24"><path d="M12 1a3 3 0 0 0-3 3v8a3 3 0 0 0 6 0V4a3 3 0 0 0-3-3z"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><line x1="12" y1="19" x2="12" y2="23"/><line x1="8" y1="23" x2="16" y2="23"/></symbol>
    <symbol id="i-layers" viewBox="0 0 24 24"><polygon points="12 2 2 7 12 12 22 7 12 2"/><polyline points="2 17 12 22 22 17"/><polyline points="2 12 12 17 22 12"/></symbol>
    <symbol id="i-clock" viewBox="0 0 24 24"><circle cx="12" cy="12" r="10"/><polyline points="12 6 12 12 16 14"/></symbol>
    <symbol id="i-zap" viewBox="0 0 24 24"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></symbol>
    <symbol id="i-list" viewBox="0 0 24 24"><line x1="8" y1="6" x2="21" y2="6"/><line x1="8" y1="12" x2="21" y2="12"/><line x1="8" y1="18" x2="21" y2="18"/><line x1="3" y1="6" x2="3.01" y2="6"/><line x1="3" y1="12" x2="3.01" y2="12"/><line x1="3" y1="18" x2="3.01" y2="18"/></symbol>
  </defs>
</svg>

<div id="splash"><div class="spin" role="status" aria-label="Loading"></div></div>

<!-- ═══════════════ LOGIN ═══════════════ -->
<main class="login" id="login" hidden>
  <div class="login-card">
    <div class="brand-mark"><svg class="icon"><use href="#i-headphones"/></svg></div>
    <h1>Recording Portal</h1>
    <p class="sub">Sign in to search, play and download call recordings.</p>
    <form id="login-form" novalidate>
      <div class="alert alert-danger" id="login-err" role="alert" hidden><svg class="icon"><use href="#i-alert"/></svg><span></span></div>
      <div class="field">
        <label for="lg-user">Username</label>
        <input class="input" id="lg-user" name="username" type="text" autocomplete="username" autocapitalize="off" spellcheck="false" required>
      </div>
      <div class="field">
        <label for="lg-pass">Password</label>
        <div class="input-wrap">
          <input class="input" id="lg-pass" name="password" type="password" autocomplete="current-password" required style="padding-right:42px">
          <button type="button" class="btn btn-ghost btn-icon btn-sm reveal" id="lg-reveal" aria-label="Show password" title="Show password"><svg class="icon"><use href="#i-eye"/></svg></button>
        </div>
      </div>
      <button class="btn btn-primary" id="lg-btn" type="submit"><span class="spin"></span><span class="lbl">Sign in</span></button>
    </form>
    <div class="login-foot">Access is logged. Contact your administrator for an account.</div>
  </div>
</main>

<!-- ═══════════════ APP ═══════════════ -->
<div id="app" hidden>
  <header class="topbar">
    <div class="brand"><span class="brand-mark"><svg class="icon"><use href="#i-headphones"/></svg></span>Recording Portal</div>
    <span class="chip-host" id="host" title="Server"></span>
    <span class="spacer"></span>
    <button class="btn-top" id="theme-btn" type="button" aria-label="Toggle dark mode" title="Toggle dark mode"><svg class="icon" id="theme-ico"><use href="#i-moon"/></svg></button>
    <div class="menu-wrap">
      <button class="btn-top userbtn" id="user-btn" type="button" aria-haspopup="true" aria-expanded="false">
        <span class="avatar" id="u-av">?</span><span class="uname" id="u-name"></span><svg class="icon" style="width:14px;height:14px"><use href="#i-chev-d"/></svg>
      </button>
      <div class="menu" id="user-menu" role="menu" hidden>
        <div class="who"><b id="m-name"></b><span id="m-role"></span></div>
        <button type="button" role="menuitem" id="m-pass"><svg class="icon"><use href="#i-key"/></svg>Change password</button>
        <button type="button" role="menuitem" id="m-out" class="danger"><svg class="icon"><use href="#i-logout"/></svg>Sign out</button>
      </div>
    </div>
  </header>

  <main class="page">
    <section class="stats" aria-label="Overview">
      <div class="card stat"><span class="ico"><svg class="icon"><use href="#i-search"/></svg></span><div><div class="lbl">Matching recordings</div><div class="val" id="st-match"><span class="skel" style="width:70px;height:20px"></span></div></div></div>
      <div class="card stat"><span class="ico"><svg class="icon"><use href="#i-layers"/></svg></span><div><div class="lbl">Total indexed</div><div class="val" id="st-total"><span class="skel" style="width:80px;height:20px"></span></div></div></div>
      <div class="card stat live"><span class="ico"><svg class="icon"><use href="#i-clock"/></svg></span><div><div class="lbl">Last index run</div><div class="val" id="st-sync"><span class="skel" style="width:90px;height:20px"></span></div></div></div>
      <div class="card stat"><span class="ico"><svg class="icon"><use href="#i-zap"/></svg></span><div><div class="lbl">Query time</div><div class="val" id="st-ms"><span class="skel" style="width:50px;height:20px"></span></div></div></div>
    </section>

    <section class="card filters" aria-label="Search filters">
      <form id="filter-form" autocomplete="off">
        <div class="filters-grid">
          <div class="field" style="grid-column:span 2">
            <label for="f-phone">Phone number</label>
            <div class="input-wrap"><svg class="icon"><use href="#i-search"/></svg><input class="input" id="f-phone" type="search" inputmode="tel" placeholder="Starts or ends with…"></div>
          </div>
          <div class="field"><label for="f-agent">Agent</label><input class="input" id="f-agent" type="text" placeholder="e.g. agent01" spellcheck="false" autocapitalize="off"></div>
          <div class="field"><label for="f-campaign">Campaign</label><select class="select" id="f-campaign"><option value="">All campaigns</option></select></div>
          <div class="field"><label for="f-list">List ID</label><input class="input" id="f-list" type="text" inputmode="numeric" placeholder="e.g. 9001"></div>
          <div class="field" style="grid-column:span 1"><label for="f-from">From</label><input class="input" id="f-from" type="date"></div>
          <div class="field" style="grid-column:span 1"><label for="f-to">To</label><input class="input" id="f-to" type="date"></div>
        </div>
        <div class="filters-foot">
          <div class="presets" role="group" aria-label="Quick date ranges">
            <span class="lbl">Quick range</span>
            <button type="button" class="pill" data-preset="today">Today</button>
            <button type="button" class="pill" data-preset="yesterday">Yesterday</button>
            <button type="button" class="pill" data-preset="7">Last 7 days</button>
            <button type="button" class="pill" data-preset="30">Last 30 days</button>
          </div>
          <div class="filters-actions">
            <button type="button" class="btn" id="btn-reset"><svg class="icon"><use href="#i-x"/></svg>Reset</button>
            <button type="submit" class="btn btn-primary" id="btn-search"><svg class="icon lbl-ico"><use href="#i-search"/></svg><span class="spin"></span>Search</button>
          </div>
        </div>
      </form>
    </section>

    <section class="card" aria-label="Results">
      <div class="results-head">
        <div>
          <h2>Recordings</h2>
          <div class="summary" id="summary" aria-live="polite">Loading…</div>
        </div>
        <div class="results-tools">
          <label class="sr-only" for="page-size">Rows per page</label>
          <select class="select sm" id="page-size" title="Rows per page">
            <option value="25">25 / page</option><option value="50">50 / page</option><option value="100">100 / page</option><option value="200">200 / page</option>
          </select>
          <button class="btn btn-sm" id="btn-export" type="button" title="Download the current search as CSV (up to 20,000 rows)"><svg class="icon"><use href="#i-download"/></svg>Export CSV</button>
          <button class="btn btn-sm btn-icon" id="btn-refresh" type="button" aria-label="Refresh results" title="Refresh"><svg class="icon"><use href="#i-refresh"/></svg></button>
        </div>
      </div>
      <div class="chips" id="chips" hidden></div>
      <div class="newbar" id="newbar" hidden><svg class="icon"><use href="#i-zap"/></svg><span id="newbar-txt"></span><button class="btn btn-sm btn-primary" id="newbar-btn" type="button">Refresh now</button></div>

      <div class="results-body" id="results-body">
        <div class="table-wrap">
          <table id="tbl">
            <caption class="sr-only">Call recordings</caption>
            <thead><tr>
              <th scope="col"><button class="sortbtn" id="sort-date" type="button" title="Sort by date">Date &amp; time <svg class="icon"><use href="#i-arrow-d"/></svg></button></th>
              <th scope="col">Phone</th><th scope="col">Customer</th><th scope="col">Agent</th>
              <th scope="col">Campaign</th><th scope="col">List</th><th scope="col">Duration</th>
              <th scope="col" style="text-align:right">Actions</th>
            </tr></thead>
            <tbody id="tbody"></tbody>
          </table>
        </div>
        <div id="state" hidden></div>
      </div>

      <div class="pager" id="pager" hidden>
        <div class="muted" id="pager-info"></div>
        <div class="pg">
          <button class="btn btn-sm" id="pg-prev" type="button"><svg class="icon"><use href="#i-chev-l"/></svg>Previous</button>
          <span class="pn" id="pg-num">Page 1</span>
          <button class="btn btn-sm" id="pg-next" type="button">Next<svg class="icon"><use href="#i-chev-r"/></svg></button>
        </div>
      </div>
    </section>

    <p class="foot-note dsk">Times are shown in server time<span id="tz"></span>. Shortcuts: <kbd>/</kbd> search · <kbd>Space</kbd> play/pause · <kbd>←</kbd><kbd>→</kbd> seek · <kbd>N</kbd><kbd>P</kbd> next/previous</p>
  </main>

  <!-- player dock -->
  <div class="player" id="player" role="region" aria-label="Audio player">
    <div class="player-inner">
      <div class="np">
        <div class="art"><div class="eqbars" aria-hidden="true"><i></i><i></i><i></i></div></div>
        <div class="meta"><b id="np-phone">—</b><span id="np-sub">—</span></div>
      </div>
      <div class="transport">
        <div class="ctrls">
          <button class="btn btn-icon" id="p-prev" type="button" aria-label="Previous recording" title="Previous (P)"><svg class="icon"><use href="#i-prev"/></svg></button>
          <button class="btn btn-icon skip" id="p-back" type="button" aria-label="Back 10 seconds" title="Back 10s"><svg class="icon"><use href="#i-ccw"/></svg><small>10</small></button>
          <button class="btn btn-icon main" id="p-toggle" type="button" aria-label="Play"><svg class="icon solid ic-p"><use href="#i-play"/></svg><svg class="icon solid ic-pa" hidden><use href="#i-pause"/></svg></button>
          <button class="btn btn-icon skip" id="p-fwd" type="button" aria-label="Forward 10 seconds" title="Forward 10s"><svg class="icon"><use href="#i-cw"/></svg><small>10</small></button>
          <button class="btn btn-icon" id="p-next" type="button" aria-label="Next recording" title="Next (N)"><svg class="icon"><use href="#i-next"/></svg></button>
        </div>
        <div class="scrub">
          <span class="time" id="t-cur">0:00</span>
          <input type="range" id="seek" min="0" max="1000" step="1" value="0" aria-label="Seek">
          <span class="time r" id="t-dur">0:00</span>
        </div>
      </div>
      <div class="player-right">
        <button class="btn btn-sm speed" id="p-speed" type="button" title="Playback speed">1×</button>
        <div class="vol">
          <button class="btn btn-ghost btn-icon btn-sm" id="p-mute" type="button" aria-label="Mute"><svg class="icon"><use href="#i-vol"/></svg></button>
          <input type="range" id="vol" min="0" max="100" step="1" value="100" aria-label="Volume">
        </div>
        <button class="btn btn-sm btn-icon" id="p-dl" type="button" aria-label="Download recording" title="Download"><svg class="icon"><use href="#i-download"/></svg></button>
        <button class="btn btn-sm btn-icon btn-ghost" id="p-close" type="button" aria-label="Close player" title="Close"><svg class="icon"><use href="#i-x"/></svg></button>
      </div>
    </div>
  </div>
</div>

<!-- change password -->
<dialog id="dlg-pw" aria-labelledby="dlg-pw-title">
  <form id="pw-form" novalidate>
    <div class="dlg-head"><h3 id="dlg-pw-title">Change password</h3><button class="btn btn-ghost btn-icon btn-sm" type="button" id="pw-x" aria-label="Close"><svg class="icon"><use href="#i-x"/></svg></button></div>
    <div class="dlg-body">
      <p>Choose a strong password (8+ characters). Your other sessions will be signed out.</p>
      <div class="alert alert-danger" id="pw-err" role="alert" hidden><svg class="icon"><use href="#i-alert"/></svg><span></span></div>
      <div class="field"><label for="pw-cur">Current password</label><input class="input" id="pw-cur" type="password" autocomplete="current-password" required></div>
      <div class="field"><label for="pw-new">New password</label><input class="input" id="pw-new" type="password" autocomplete="new-password" required minlength="8"></div>
      <div class="field"><label for="pw-new2">Confirm new password</label><input class="input" id="pw-new2" type="password" autocomplete="new-password" required></div>
    </div>
    <div class="dlg-foot"><button class="btn" type="button" id="pw-cancel">Cancel</button><button class="btn btn-primary" type="submit" id="pw-save"><span class="spin"></span><span class="lbl">Update password</span></button></div>
  </form>
</dialog>

<div id="toasts" role="status" aria-live="polite"></div>
<audio id="aud" preload="none"></audio>

<script>
(function(){
'use strict';
/* ═══ helpers ═══════════════════════════════════════════════════════ */
const $ = (s, r) => (r || document).querySelector(s);
const $$ = (s, r) => Array.from((r || document).querySelectorAll(s));
const B = new URL('.', location.href).pathname.replace(/\/$/, '');
const esc = s => String(s == null ? '' : s).replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
const store = {
  get(k, d){ try { const v = localStorage.getItem(k); return v === null ? d : v; } catch(e){ return d; } },
  set(k, v){ try { localStorage.setItem(k, v); } catch(e){} }
};
const MON = ['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'];
const nf = new Intl.NumberFormat();
function splitDT(s){
  const m = /^(\d{4})-(\d{2})-(\d{2})[ T](\d{2}:\d{2}:\d{2})/.exec(s || '');
  return m ? [MON[+m[2]-1] + ' ' + (+m[3]) + ', ' + m[1], m[4]] : [s || '—', ''];
}
function fmtTime(sec){
  if (!isFinite(sec) || sec < 0) sec = 0; sec = Math.floor(sec);
  const h = Math.floor(sec/3600), m = Math.floor(sec%3600/60), s = sec%60;
  return h ? h + ':' + String(m).padStart(2,'0') + ':' + String(s).padStart(2,'0') : m + ':' + String(s).padStart(2,'0');
}
function shiftDate(ds, n){ const [y,m,d] = ds.split('-').map(Number); return new Date(Date.UTC(y, m-1, d+n)).toISOString().slice(0,10); }
function localToday(){ const d = new Date(); return d.getFullYear() + '-' + String(d.getMonth()+1).padStart(2,'0') + '-' + String(d.getDate()).padStart(2,'0'); }
function hue(str){ let h = 0; for (let i = 0; i < str.length; i++) h = (h * 31 + str.charCodeAt(i)) % 360; return h; }
function initials(name){ const p = String(name || '?').trim().split(/[\s._-]+/).filter(Boolean); return ((p[0] || '?')[0] + (p[1] ? p[1][0] : (p[0] || '')[1] || '')).toUpperCase(); }
function ago(ts){
  if (!ts) return 'never';
  const m = Math.round((Date.now()/1000 - ts) / 60);
  if (m < 2) return 'just now'; if (m < 60) return m + ' min ago';
  const h = Math.round(m/60); if (h < 24) return h + ' h ago';
  return Math.round(h/24) + ' d ago';
}
function debounce(fn, ms){ let t; return (...a) => { clearTimeout(t); t = setTimeout(() => fn(...a), ms); }; }
function setLoading(btn, on){ btn.classList.toggle('loading', on); btn.disabled = on; }

function toast(msg, kind){
  const el = document.createElement('div');
  el.className = 'toast ' + (kind || '');
  el.innerHTML = '<svg class="icon"><use href="#' + (kind === 'err' ? 'i-alert' : 'i-check') + '"/></svg><span></span>';
  el.lastChild.textContent = msg;
  $('#toasts').appendChild(el);
  setTimeout(() => { el.classList.add('out'); setTimeout(() => el.remove(), 300); }, kind === 'err' ? 5000 : 2600);
}
function copyText(text){
  const legacy = () => new Promise((res, rej) => {         // works on plain-HTTP pages / when clipboard permission is denied
    const ta = document.createElement('textarea'); ta.value = text; ta.style.cssText = 'position:fixed;opacity:0';
    document.body.appendChild(ta); ta.select();
    try { document.execCommand('copy') ? res() : rej(); } catch(e){ rej(e); } ta.remove();
  });
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text).catch(legacy);
  return legacy();
}

/* ═══ state ═════════════════════════════════════════════════════════ */
const FILTER_KEYS = ['phone','agent','campaign','list_id','date_from','date_to'];
const FIELD_ID = {phone:'f-phone', agent:'f-agent', campaign:'f-campaign', list_id:'f-list', date_from:'f-from', date_to:'f-to'};
const LABEL = {phone:'Phone', agent:'Agent', campaign:'Campaign', list_id:'List', date_from:'From', date_to:'To'};
const S = {
  user:null, filters:{}, page:1, limit:parseInt(store.get('rp_limit','50'),10)||50, order:'desc',
  total:null, capped:false, rows:[], hasMore:false, loading:false, loaded:false, error:null,
  indexed:null, lastMax:null, newCount:0, serverDate:null, syncTs:null, ms:null,
  cur:null, seeking:false
};
let reqId = 0, ctrl = null, pollTimer = null, booted = false;

/* ═══ api ═══════════════════════════════════════════════════════════ */
async function api(path, opts){
  const r = await fetch(B + path, Object.assign({credentials:'same-origin'}, opts || {}));
  let d = null; try { d = await r.json(); } catch(e){}
  if (r.status === 401 && path.indexOf('login.php') < 0) { signedOut(booted ? 'Your session expired — please sign in again.' : ''); throw Object.assign(new Error('unauthorized'), {silent:true}); }
  if (!r.ok || !d || d.ok === false) throw new Error((d && d.error) || 'Request failed (HTTP ' + r.status + ')');
  return d;
}
const post = (path, body) => api(path, {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)});

/* ═══ views: splash / login / app ═══════════════════════════════════ */
function showLogin(msg){
  $('#splash').hidden = true; $('#app').hidden = true; $('#login').hidden = false;
  const e = $('#login-err'); e.hidden = !msg; if (msg) e.lastChild.textContent = msg;
  setTimeout(() => (S.user ? $('#lg-pass') : $('#lg-user')).focus(), 30);
}
function signedOut(msg){
  clearInterval(pollTimer); closePlayer(); if (ctrl) ctrl.abort(); booted = false;
  showLogin(msg);
}
async function showApp(u){
  S.user = u; booted = true;
  $('#splash').hidden = true; $('#login').hidden = true; $('#app').hidden = false;
  const name = u.full_name || u.username;
  $('#u-name').textContent = name; $('#m-name').textContent = name; $('#m-role').textContent = (u.role === 'admin' ? 'Administrator' : 'Viewer') + ' · ' + u.username;
  const av = $('#u-av'); av.textContent = initials(name); av.style.setProperty('--h', hue(u.username));
  $('#host').textContent = location.hostname; $('#host').title = 'Connected to ' + location.host;
  readHash();
  await Promise.all([loadStats(), poll(true)]);
  applyFiltersToInputs();
  load();
  clearInterval(pollTimer); pollTimer = setInterval(() => { if (!document.hidden) poll(); }, 60000);
}

/* login form */
$('#login-form').addEventListener('submit', async ev => {
  ev.preventDefault();
  const un = $('#lg-user').value.trim(), pw = $('#lg-pass').value, btn = $('#lg-btn');
  const err = $('#login-err'); err.hidden = true;
  if (!un || !pw) { err.hidden = false; err.lastChild.textContent = 'Enter your username and password.'; return; }
  setLoading(btn, true);
  try { const d = await post('/api/login.php', {username:un, password:pw}); $('#lg-pass').value = ''; await showApp(d); }
  catch(e){ if (!e.silent) { err.hidden = false; err.lastChild.textContent = e.message; $('#lg-pass').select(); } }
  finally { setLoading(btn, false); }
});
$('#lg-reveal').addEventListener('click', () => {
  const i = $('#lg-pass'), show = i.type === 'password'; i.type = show ? 'text' : 'password';
  $('#lg-reveal use').setAttribute('href', show ? '#i-eye-off' : '#i-eye'); $('#lg-reveal').setAttribute('aria-label', show ? 'Hide password' : 'Show password');
});

/* theme */
function applyTheme(t){ document.documentElement.setAttribute('data-theme', t); $('#theme-ico use').setAttribute('href', t === 'dark' ? '#i-sun' : '#i-moon'); }
applyTheme(document.documentElement.getAttribute('data-theme') || 'light');
$('#theme-btn').addEventListener('click', () => { const t = document.documentElement.getAttribute('data-theme') === 'dark' ? 'light' : 'dark'; store.set('rp_theme', t); applyTheme(t); });

/* user menu */
function menu(open){ $('#user-menu').hidden = !open; $('#user-btn').setAttribute('aria-expanded', String(open)); }
$('#user-btn').addEventListener('click', e => { e.stopPropagation(); menu($('#user-menu').hidden); });
document.addEventListener('click', e => { if (!e.target.closest('.menu-wrap')) menu(false); });
$('#m-out').addEventListener('click', async () => { menu(false); try { await fetch(B + '/api/logout.php', {credentials:'same-origin'}); } catch(e){} S.user = null; signedOut(''); $('#lg-user').value = ''; });
$('#m-pass').addEventListener('click', () => { menu(false); $('#pw-form').reset(); $('#pw-err').hidden = true; $('#dlg-pw').showModal(); $('#pw-cur').focus(); });
$('#pw-x').addEventListener('click', () => $('#dlg-pw').close());
$('#pw-cancel').addEventListener('click', () => $('#dlg-pw').close());
$('#pw-form').addEventListener('submit', async ev => {
  ev.preventDefault();
  const cur = $('#pw-cur').value, n1 = $('#pw-new').value, n2 = $('#pw-new2').value, err = $('#pw-err'), btn = $('#pw-save');
  const fail = m => { err.hidden = false; err.lastChild.textContent = m; };
  err.hidden = true;
  if (!cur) return fail('Enter your current password.');
  if (n1.length < 8) return fail('New password must be at least 8 characters.');
  if (n1 !== n2) return fail('The new passwords do not match.');
  setLoading(btn, true);
  try { await post('/api/change_password.php', {current:cur, new:n1}); $('#dlg-pw').close(); toast('Password updated', 'ok'); }
  catch(e){ if (!e.silent) fail(e.message); }
  finally { setLoading(btn, false); }
});

/* ═══ filters ═══════════════════════════════════════════════════════ */
function readInputs(){ FILTER_KEYS.forEach(k => { S.filters[k] = ($('#' + FIELD_ID[k]).value || '').trim(); }); }
function applyFiltersToInputs(){
  FILTER_KEYS.forEach(k => {
    const el = $('#' + FIELD_ID[k]), v = S.filters[k] || '';
    if (k === 'campaign' && v && !Array.from(el.options).some(o => o.value === v)) el.add(new Option(v, v));
    el.value = v;
  });
  $('#page-size').value = String(S.limit);
  syncPresets(); renderSort();
}
function activeFilters(){ return FILTER_KEYS.filter(k => S.filters[k]); }
function filterParams(extra){
  const p = new URLSearchParams();
  activeFilters().forEach(k => p.set(k, S.filters[k]));
  if (extra) Object.keys(extra).forEach(k => p.set(k, extra[k]));
  return p;
}
function writeHash(){
  const p = filterParams(); if (S.order === 'asc') p.set('order', 'asc');
  const h = p.toString();
  try { history.replaceState(null, '', location.pathname + location.search + (h ? '#' + h : '')); } catch(e){}
}
function readHash(){
  const p = new URLSearchParams(location.hash.replace(/^#/, ''));
  S.filters = {}; FILTER_KEYS.forEach(k => { if (p.get(k)) S.filters[k] = p.get(k); });
  S.order = p.get('order') === 'asc' ? 'asc' : 'desc';
}
function syncPresets(){
  const from = S.filters.date_from || '', to = S.filters.date_to || '', t = S.serverDate || localToday();
  const map = {today:[t,t], yesterday:[shiftDate(t,-1), shiftDate(t,-1)], 7:[shiftDate(t,-6), t], 30:[shiftDate(t,-29), t]};
  $$('.pill[data-preset]').forEach(b => { const r = map[b.dataset.preset]; b.classList.toggle('on', !!from && from === r[0] && to === r[1]); });
}
function renderChips(){
  const box = $('#chips'), ks = activeFilters();
  box.hidden = !ks.length;
  box.innerHTML = ks.map(k => '<span class="chip">' + LABEL[k] + ': <b>' + esc(S.filters[k]) + '</b><button type="button" data-clear="' + k + '" aria-label="Remove ' + LABEL[k] + ' filter"><svg class="icon"><use href="#i-x"/></svg></button></span>').join('')
    + (ks.length > 1 ? '<button type="button" class="pill" data-clear="*" style="height:26px">Clear all</button>' : '');
}
$('#chips').addEventListener('click', e => {
  const b = e.target.closest('[data-clear]'); if (!b) return;
  if (b.dataset.clear === '*') S.filters = {}; else delete S.filters[b.dataset.clear];
  applyFiltersToInputs(); search();
});
$$('.pill[data-preset]').forEach(b => b.addEventListener('click', () => {
  const t = S.serverDate || localToday(), v = b.dataset.preset;
  const from = v === 'today' ? t : v === 'yesterday' ? shiftDate(t,-1) : shiftDate(t, -(parseInt(v,10) - 1));
  const to = v === 'yesterday' ? shiftDate(t,-1) : t;
  $('#f-from').value = from; $('#f-to').value = to; readInputs(); syncPresets(); search();
}));
const searchSoon = debounce(() => { readInputs(); search(); }, 450);
['f-phone','f-agent','f-list'].forEach(id => $('#' + id).addEventListener('input', searchSoon));
['f-campaign','f-from','f-to'].forEach(id => $('#' + id).addEventListener('change', () => { readInputs(); syncPresets(); search(); }));
$('#filter-form').addEventListener('submit', e => { e.preventDefault(); readInputs(); search(); });
$('#btn-reset').addEventListener('click', () => { S.filters = {}; applyFiltersToInputs(); search(); $('#f-phone').focus(); });
$('#page-size').addEventListener('change', e => { S.limit = parseInt(e.target.value, 10) || 50; store.set('rp_limit', S.limit); search(); });
$('#btn-refresh').addEventListener('click', () => load({page:S.page}));
$('#newbar-btn').addEventListener('click', () => { S.newCount = 0; renderNewBar(); loadStats(); load({page:1}); });
$('#btn-export').addEventListener('click', () => { toast('Preparing CSV (up to 20,000 rows)…'); location.href = B + '/api/export.php?' + filterParams().toString(); });
$('#sort-date').addEventListener('click', () => { S.order = S.order === 'desc' ? 'asc' : 'desc'; renderSort(); search(); });
function renderSort(){ const b = $('#sort-date'); b.classList.toggle('asc', S.order === 'asc'); b.closest('th').setAttribute('aria-sort', S.order === 'asc' ? 'ascending' : 'descending'); }
function search(){ writeHash(); renderChips(); syncPresets(); S.total = null; load({page:1}); }

/* ═══ data loading ══════════════════════════════════════════════════ */
async function loadStats(){
  try {
    const d = await api('/api/stats.php');
    S.indexed = d.total; $('#st-total').textContent = nf.format(d.total);
    const sel = $('#f-campaign'), cur = S.filters.campaign || sel.value;
    sel.innerHTML = '<option value="">All campaigns</option>' + (d.campaigns || []).map(c => '<option value="' + esc(c) + '">' + esc(c) + '</option>').join('');
    if (cur && !(d.campaigns || []).includes(cur)) sel.add(new Option(cur, cur));
    sel.value = cur || '';
    if (d.tz) $('#tz').textContent = ' (' + d.tz + ')';
  } catch(e){ if (!e.silent) $('#st-total').textContent = '—'; }
}
async function poll(first){
  try {
    const d = await api('/api/poll.php');
    S.serverDate = d.server_date || S.serverDate; S.syncTs = d.last_sync_ts;
    $('#st-sync').innerHTML = esc(ago(d.last_sync_ts)) + '<small>' + (d.last_sync_ts ? '' : '(pending)') + '</small>';
    if (S.lastMax !== null && d.max_id > S.lastMax) {
      S.newCount += d.max_id - S.lastMax;
      const auto = S.page === 1 && S.order === 'desc' && !S.loading;
      if (auto) { toast(S.newCount + ' new recording' + (S.newCount > 1 ? 's' : '') + ' added'); S.newCount = 0; loadStats(); load({page:1, silent:true}); }
    }
    S.lastMax = d.max_id; renderNewBar(); syncPresets();
  } catch(e){}
}
function renderNewBar(){
  const bar = $('#newbar'); bar.hidden = S.newCount < 1;
  if (S.newCount) $('#newbar-txt').textContent = S.newCount + ' new recording' + (S.newCount > 1 ? 's' : '') + ' available';
}
async function load(opts){
  opts = opts || {}; const page = opts.page || 1, mine = ++reqId;
  if (ctrl) ctrl.abort(); ctrl = new AbortController();
  S.loading = true; S.page = page; S.error = null;
  if (!opts.silent) setLoading($('#btn-search'), true);
  $('#results-body').classList.toggle('busy', S.loaded && !opts.silent);
  if (!S.loaded) renderSkeleton();
  const extra = {page:page, limit:S.limit, order:S.order};
  if (page > 1 && S.total !== null) extra.nocount = 1;
  try {
    const d = await api('/api/search.php?' + filterParams(extra).toString(), {signal:ctrl.signal});
    if (mine !== reqId) return;
    if (d.total !== null && d.total !== undefined) { S.total = d.total; S.capped = d.capped; }
    S.rows = d.rows; S.hasMore = d.has_more; S.ms = d.ms; S.loaded = true;
    render();
  } catch(e){
    if (e.name === 'AbortError' || e.silent) return;
    if (mine !== reqId) return;
    S.error = e.message; S.loaded = true; renderError();
  } finally {
    if (mine === reqId) { S.loading = false; setLoading($('#btn-search'), false); $('#results-body').classList.remove('busy'); }
  }
}

/* ═══ rendering ═════════════════════════════════════════════════════ */
function renderSkeleton(){
  $('#state').hidden = true; $('#tbl').hidden = false; $('#pager').hidden = true;
  const bar = w => '<span class="skel" style="width:' + w + 'px"></span>';
  $('#tbody').innerHTML = Array.from({length:8}, () => '<tr><td>' + bar(96) + '</td><td>' + bar(110) + '</td><td>' + bar(90) + '</td><td>' + bar(80) + '</td><td>' + bar(60) + '</td><td>' + bar(48) + '</td><td>' + bar(44) + '</td><td style="text-align:right">' + bar(70) + '</td></tr>').join('');
}
function stateBox(icon, title, text, extra, cls){
  $('#tbl').hidden = true; $('#pager').hidden = true;
  const s = $('#state'); s.hidden = false; s.className = 'state ' + (cls || '');
  s.innerHTML = '<div class="big"><svg class="icon"><use href="#' + icon + '"/></svg></div><h3>' + esc(title) + '</h3><p>' + esc(text) + '</p>' + (extra || '');
}
function renderError(){
  stateBox('i-alert', "Couldn't load recordings", S.error, '<button class="btn btn-primary" id="retry" type="button"><svg class="icon"><use href="#i-refresh"/></svg>Try again</button>', 'err');
  $('#retry').addEventListener('click', () => load({page:S.page}));
  $('#summary').textContent = 'Something went wrong'; $('#st-match').textContent = '—'; $('#st-ms').textContent = '—';
}
function render(){
  renderChips();
  const total = S.total, n = S.rows.length, from = n ? (S.page - 1) * S.limit + 1 : 0, to = from + n - 1;
  const totTxt = total === null ? '' : nf.format(total) + (S.capped ? '+' : '');
  $('#st-match').innerHTML = totTxt ? esc(totTxt) + '<small>' + (activeFilters().length ? 'for filters' : 'all') + '</small>' : '—';
  $('#st-ms').innerHTML = (S.ms == null ? '—' : S.ms + '<small>ms</small>');
  if (!n) {
    $('#summary').textContent = 'No results';
    if (S.page > 1) { stateBox('i-search', 'No more results', 'You have reached the end of the list.', '<button class="btn" id="back1" type="button">Back to first page</button>'); $('#back1').addEventListener('click', () => load({page:1})); return; }
    if (activeFilters().length) { stateBox('i-search', 'No recordings match your filters', 'Try a shorter phone number, a wider date range, or remove a filter.', '<button class="btn btn-primary" id="clr" type="button">Clear all filters</button>'); $('#clr').addEventListener('click', () => { S.filters = {}; applyFiltersToInputs(); search(); }); }
    else if (!S.indexed) stateBox('i-mic', 'No recordings indexed yet', 'The first index run may still be in progress. New recordings appear here automatically.');
    else stateBox('i-mic', 'No recordings found', 'There are no recordings to show.');
    return;
  }
  $('#state').hidden = true; $('#tbl').hidden = false;
  $('#summary').textContent = 'Showing ' + nf.format(from) + '–' + nf.format(to) + (totTxt ? ' of ' + totTxt : '') + ' recordings';
  $('#tbody').innerHTML = S.rows.map(rowHTML).join('');
  markCurrent();
  const pg = $('#pager'); pg.hidden = false;
  $('#pager-info').textContent = nf.format(from) + '–' + nf.format(to) + (totTxt ? ' of ' + totTxt : '');
  $('#pg-num').textContent = 'Page ' + S.page;
  $('#pg-prev').disabled = S.page <= 1; $('#pg-next').disabled = !S.hasMore;
}
function rowHTML(r){
  const [d, t] = splitDT(r.call_datetime), name = [r.first_name, r.last_name].filter(Boolean).join(' ');
  const ag = r.agent_user || '';
  const dur = r.dur ? '<span class="dur">' + esc(r.dur) + '</span>' : '<span class="nodur">—</span>';
  const size = r.file_size_kb ? '<span class="size">' + (r.file_size_kb >= 1024 ? (r.file_size_kb/1024).toFixed(1) + ' MB' : r.file_size_kb + ' KB') + '</span>' : '';
  return '<tr data-id="' + esc(r.id) + '">'
    + '<td class="c-date" data-label="Date"><div class="d">' + esc(d) + '</div><div class="t">' + esc(t) + '</div></td>'
    + '<td class="c-phone"><span class="phone"><span class="num">' + esc(r.phone_number || '—') + '</span>' + (r.phone_number ? '<button class="copybtn" type="button" data-act="copy" data-v="' + esc(r.phone_number) + '" aria-label="Copy phone number" title="Copy"><svg class="icon"><use href="#i-copy"/></svg></button>' : '') + '</span></td>'
    + '<td class="c-cust"><div class="cust" title="' + esc(name) + '">' + (name ? esc(name) : '<span class="nodur">—</span>') + '</div></td>'
    + '<td class="c-agent">' + (ag ? '<span class="agent"><span class="avatar" style="--h:' + hue(ag) + '">' + esc(initials(ag)) + '</span>' + esc(ag) + '</span>' : '<span class="nodur">—</span>') + '</td>'
    + '<td class="c-camp">' + (r.campaign_id ? '<span class="badge">' + esc(r.campaign_id) + '</span>' : '<span class="nodur">—</span>') + '</td>'
    + '<td class="c-list">' + (r.list_id ? '<span class="badge list">' + esc(r.list_id) + '</span>' : '<span class="nodur">—</span>') + '</td>'
    + '<td class="c-dur">' + dur + size + '</td>'
    + '<td class="c-actions"><button class="playbtn" type="button" data-act="play" aria-label="Play recording" title="Play"><svg class="icon solid ic-play"><use href="#i-play"/></svg><svg class="icon solid ic-pause"><use href="#i-pause"/></svg></button>'
    + '<button class="btn btn-sm btn-icon" type="button" data-act="dl" aria-label="Download recording" title="Download"><svg class="icon"><use href="#i-download"/></svg></button></td></tr>';
}
$('#tbody').addEventListener('click', e => {
  const b = e.target.closest('[data-act]'); if (!b) return;
  const tr = b.closest('tr'), id = tr && tr.dataset.id;
  if (b.dataset.act === 'play') { if (S.cur && String(S.cur.id) === id) togglePlay(); else playRow(id); }
  else if (b.dataset.act === 'dl') download(id);
  else if (b.dataset.act === 'copy') copyText(b.dataset.v).then(() => toast('Copied ' + b.dataset.v, 'ok'), () => toast('Could not copy', 'err'));
});
$('#pg-prev').addEventListener('click', () => { load({page:S.page - 1}); scrollTo({top:0, behavior:'smooth'}); });
$('#pg-next').addEventListener('click', () => { load({page:S.page + 1}); scrollTo({top:0, behavior:'smooth'}); });
function markCurrent(){
  const aud = $('#aud');
  $$('#tbody tr').forEach(tr => {
    const on = S.cur && tr.dataset.id === String(S.cur.id);
    tr.classList.toggle('current', !!on); tr.classList.toggle('is-playing', !!on && !aud.paused);
    const b = $('.playbtn', tr); if (b) { b.setAttribute('aria-label', on && !aud.paused ? 'Pause recording' : 'Play recording'); }
  });
}

/* ═══ player ════════════════════════════════════════════════════════ */
const aud = $('#aud'), SPEEDS = [1, 1.25, 1.5, 2, 0.75];
function idxOfCur(){ return S.cur ? S.rows.findIndex(r => String(r.id) === String(S.cur.id)) : -1; }
function playRow(id){
  const row = S.rows.find(r => String(r.id) === String(id)); if (!row) return;
  S.cur = row;
  aud.src = B + '/api/play.php?id=' + encodeURIComponent(row.id);
  aud.playbackRate = SPEEDS[spIdx];
  const [d, t] = splitDT(row.call_datetime), name = [row.first_name, row.last_name].filter(Boolean).join(' ');
  $('#np-phone').textContent = row.phone_number || row.filename;
  $('#np-sub').textContent = [name, row.agent_user, d + (t ? ' ' + t : '')].filter(Boolean).join(' · ');
  $('#t-cur').textContent = '0:00'; $('#t-dur').textContent = row.duration_sec ? fmtTime(row.duration_sec) : '0:00';
  setSeek(0);
  $('#player').classList.add('open'); document.body.classList.add('has-player');
  aud.play().catch(() => {});
  updateNav(); markCurrent();
}
function togglePlay(){ if (!S.cur) return; if (aud.paused) aud.play().catch(() => {}); else aud.pause(); }
function closePlayer(){
  aud.pause(); aud.removeAttribute('src'); aud.load(); S.cur = null;
  $('#player').classList.remove('open', 'playing'); document.body.classList.remove('has-player'); markCurrent();
}
function download(id){ location.href = B + '/api/download.php?id=' + encodeURIComponent(id); }
function stepTrack(dir){ const i = idxOfCur(); if (i < 0) return; const n = S.rows[i + dir]; if (n) playRow(n.id); }
function updateNav(){ const i = idxOfCur(); $('#p-prev').disabled = i <= 0; $('#p-next').disabled = i < 0 || i >= S.rows.length - 1; }
function setSeek(pct){ const s = $('#seek'); s.value = Math.round(pct * 10); s.style.setProperty('--pct', pct + '%'); }
function durOf(){ return isFinite(aud.duration) && aud.duration > 0 ? aud.duration : (S.cur && S.cur.duration_sec) || 0; }

aud.addEventListener('play', () => { $('#player').classList.add('playing'); $('#p-toggle .ic-p').setAttribute('hidden',''); $('#p-toggle .ic-pa').removeAttribute('hidden'); $('#p-toggle').setAttribute('aria-label', 'Pause'); markCurrent(); });
aud.addEventListener('pause', () => { $('#player').classList.remove('playing'); $('#p-toggle .ic-p').removeAttribute('hidden'); $('#p-toggle .ic-pa').setAttribute('hidden',''); $('#p-toggle').setAttribute('aria-label', 'Play'); markCurrent(); });
aud.addEventListener('loadedmetadata', () => { $('#t-dur').textContent = fmtTime(durOf()); });
aud.addEventListener('timeupdate', () => {
  if (S.seeking) return;
  const d = durOf(), c = aud.currentTime;
  $('#t-cur').textContent = fmtTime(c); $('#t-dur').textContent = fmtTime(d); setSeek(d ? Math.min(100, c / d * 100) : 0);
});
aud.addEventListener('ended', () => { setSeek(100); stepTrack(1); });
aud.addEventListener('error', async () => {
  if (!S.cur || !aud.getAttribute('src')) return;
  toast("This recording couldn't be loaded. It may have been moved or your session expired.", 'err');
  try { await api('/api/poll.php'); } catch(e){}
});
$('#p-toggle').addEventListener('click', togglePlay);
$('#p-back').addEventListener('click', () => { aud.currentTime = Math.max(0, aud.currentTime - 10); });
$('#p-fwd').addEventListener('click', () => { aud.currentTime = Math.min(durOf() || 1e9, aud.currentTime + 10); });
$('#p-prev').addEventListener('click', () => stepTrack(-1));
$('#p-next').addEventListener('click', () => stepTrack(1));
$('#p-close').addEventListener('click', closePlayer);
$('#p-dl').addEventListener('click', () => { if (S.cur) download(S.cur.id); });
const seekEl = $('#seek');
seekEl.addEventListener('input', () => { S.seeking = true; const pct = seekEl.value / 10; seekEl.style.setProperty('--pct', pct + '%'); $('#t-cur').textContent = fmtTime(durOf() * pct / 100); });
seekEl.addEventListener('change', () => { aud.currentTime = durOf() * seekEl.value / 1000; S.seeking = false; });
let spIdx = Math.max(0, SPEEDS.indexOf(parseFloat(store.get('rp_speed', '1'))));
function showSpeed(){ $('#p-speed').textContent = SPEEDS[spIdx] + '×'; }
$('#p-speed').addEventListener('click', () => { spIdx = (spIdx + 1) % SPEEDS.length; aud.playbackRate = SPEEDS[spIdx]; store.set('rp_speed', SPEEDS[spIdx]); showSpeed(); });
showSpeed();
const volEl = $('#vol');
function applyVol(v){ aud.volume = v / 100; aud.muted = v === 0; volEl.value = v; volEl.style.setProperty('--pct', v + '%'); $('#p-mute use').setAttribute('href', v === 0 ? '#i-mute' : '#i-vol'); }
volEl.addEventListener('input', () => { applyVol(+volEl.value); store.set('rp_vol', volEl.value); });
let lastVol = 100;
$('#p-mute').addEventListener('click', () => { const v = +volEl.value; if (v > 0) { lastVol = v; applyVol(0); } else applyVol(lastVol || 100); });
applyVol(parseInt(store.get('rp_vol', '100'), 10));

/* keyboard shortcuts */
document.addEventListener('keydown', e => {
  if ($('#app').hidden || e.ctrlKey || e.metaKey || e.altKey || $('#dlg-pw').open) return;
  const tag = (e.target.tagName || '').toLowerCase(), typing = tag === 'input' || tag === 'select' || tag === 'textarea';
  if (e.key === '/' && !typing) { e.preventDefault(); $('#f-phone').focus(); $('#f-phone').select(); return; }
  if (e.key === 'Escape') { menu(false); if (typing) e.target.blur(); return; }
  if (typing || tag === 'button' && e.key === ' ') return;
  if (!S.cur) return;
  if (e.key === ' ') { e.preventDefault(); togglePlay(); }
  else if (e.key === 'ArrowLeft') { e.preventDefault(); aud.currentTime = Math.max(0, aud.currentTime - 5); }
  else if (e.key === 'ArrowRight') { e.preventDefault(); aud.currentTime = Math.min(durOf() || 1e9, aud.currentTime + 5); }
  else if (e.key === 'n' || e.key === 'N') stepTrack(1);
  else if (e.key === 'p' || e.key === 'P') stepTrack(-1);
});
document.addEventListener('visibilitychange', () => { if (!document.hidden && booted) poll(); });
window.addEventListener('hashchange', () => { if (!booted) return; readHash(); applyFiltersToInputs(); renderChips(); load({page:1}); });

/* ═══ boot ══════════════════════════════════════════════════════════ */
(async function(){
  try { const d = await api('/api/check_auth.php'); await showApp(d); }
  catch(e){ showLogin(''); }
})();
})();
</script>
</body>
</html>
HTMLEOF
ok "Frontend deployed"

###############################################################################
# STEP 6 — APACHE CONFIG (graceful reload, never restart)
###############################################################################
info "Configuring Apache..."
cat > "$VHOST_DIR/recording_portal.conf" << CONFEOF
Alias /recording $PORTAL_DIR

<Directory "$PORTAL_DIR">
    Options -Indexes -FollowSymLinks -MultiViews
    AllowOverride None
    Require all granted
    DirectoryIndex index.html
    <IfModule mod_headers.c>
        Header always set X-Content-Type-Options "nosniff"
        Header always set X-Frame-Options "DENY"
        Header always set Referrer-Policy "no-referrer"
        Header always set Cache-Control "no-cache"
    </IfModule>
</Directory>

<Directory "$PORTAL_DIR/includes">
    Require all denied
</Directory>
CONFEOF

chown -R "$APACHE_USER":"$APACHE_GROUP" "$PORTAL_DIR" 2>/dev/null || true
chmod -R 750 "$PORTAL_DIR"
chmod 640 "$PORTAL_DIR/includes/config.php" "$PORTAL_DIR/includes/db.json"

if [ -n "$APACHECTL" ]; then
    CFGTEST=$("$APACHECTL" configtest 2>&1 || true)
    if ! grep -q "Syntax OK" <<<"$CFGTEST"; then
        rm -f "$VHOST_DIR/recording_portal.conf"      # never leave a config that would break the next reload
        err "Apache config test failed — portal vhost removed, Apache left untouched. Run: $APACHECTL configtest"
    fi
fi
# reload = graceful: keeps agent/admin web sessions alive
systemctl reload "$APACHE_SVC" 2>/dev/null || service "$APACHE_SVC" reload 2>/dev/null || { [ -n "$APACHECTL" ] && "$APACHECTL" graceful; } || true
ok "Apache configured (graceful reload)"

# ── sanity checks (warnings only — nothing here aborts the install) ─────────
[ -d "$RECORDING_DIR" ] || warn "Recording dir $RECORDING_DIR does not exist yet — the indexer will idle until VICIdial creates it."
if [ -d "$RECORDING_DIR" ] && ! su -s /bin/sh "$APACHE_USER" -c "test -r '$RECORDING_DIR' && test -x '$RECORDING_DIR'" 2>/dev/null; then
    warn "Apache user '$APACHE_USER' cannot read $RECORDING_DIR — playback would fail. Grant read/traverse (chmod o+rx on the directory chain, or use the owning group)."
fi
if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
    warn "SELinux is Enforcing — Apache may be denied access to $PORTAL_BASE and $RECORDING_DIR. If login/playback fail, check: ausearch -m avc -ts recent"
fi
if ! su -s /bin/sh "$APACHE_USER" -c "test -r '$PORTAL_DIR/includes/db.json'" 2>/dev/null; then
    warn "Apache user '$APACHE_USER' CANNOT read $PORTAL_DIR/includes/db.json — the portal will return HTTP 500."
fi
if command -v curl >/dev/null 2>&1; then
    # end-to-end: PHP + config + DB credentials. 200 = healthy; 500 = PHP cannot run the portal
    HA=$(curl -skL -o /dev/null -w '%{http_code}' --max-time 10 http://127.0.0.1/recording/api/health.php 2>/dev/null || true)
    case "$HA" in
        200) ok "PHP + config + database working";;
        500) warn "Portal API returned HTTP 500 — PHP cannot read its config or reach MySQL. See: tail -n 20 /var/log/apache2/error_log (or /var/log/httpd/error_log)";;
        *)   warn "Portal API check returned HTTP ${HA:-none} (expected 200). Check the Apache vhost/Alias.";;
    esac
    HX=$(curl -skL -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1/recording/includes/db.json 2>/dev/null || true)
    if [ "$HX" = "200" ]; then
        rm -f "$PORTAL_DIR/includes/db.json"
        err "SECURITY: /recording/includes/db.json was downloadable over the web (database password exposed). Removed it and aborted — check that Apache includes $VHOST_DIR/recording_portal.conf."
    fi
    HC=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 http://127.0.0.1/recording/ 2>/dev/null || true)
    case "$HC" in
        2*|3*) ok "Portal answers locally (HTTP $HC)";;
        *)     warn "Local request to /recording/ returned HTTP ${HC:-none}. Check that your Apache vhost serves this Alias (HTTPS-only vhosts / rewrites can hide it).";;
    esac
fi

###############################################################################
# STEP 7 — INDEXER (PHP CLI, single-instance, batched, load-aware)
###############################################################################
info "Creating indexer..."
cat > "$PORTAL_BASE/indexer.php" << 'PHPEOF'
<?php
/*
 * Recording indexer — low-impact design
 *  - single instance (flock)           - incremental via find -mmin
 *  - 500 files / batch, 3 queries each - waits while server load is high
 *  - metadata from VICIdial recording_log + vicidial_list (PRIMARY KEY lookups)
 * Usage: php indexer.php [--full]
 */
declare(strict_types=1);
if (PHP_SAPI !== 'cli') { exit(1); }
require_once '__CONFIG__';

const LOGF     = '__LOG__';
const BATCH    = 500;
const PAUSE_US = 250000;      // 0.25s breather between batches
$startTime = time();
$full = in_array('--full', $argv, true);

function logm(string $m): void {
    $l = date('Y-m-d H:i:s')." [IDX] $m\n";
    @file_put_contents(LOGF, $l, FILE_APPEND);
    // echo only on an interactive terminal; cron already redirects stdout into the log (would duplicate every line)
    if (function_exists('stream_isatty') && stream_isatty(STDOUT)) echo $l;
}
function ph(int $n): string { return implode(',', array_fill(0, $n, '?')); }

// ── single instance ─────────────────────────────────────────────────────────
$lock = fopen('/var/lock/recording_portal_indexer.lock', 'c');
if (!$lock || !flock($lock, LOCK_EX | LOCK_NB)) { logm('Another indexer is already running — exiting.'); exit(0); }

// ── load guard ──────────────────────────────────────────────────────────────
$cores   = max(1, (int)trim((string)@shell_exec('nproc 2>/dev/null')));
$maxLoad = (float)(getenv('IDX_MAX_LOAD') ?: max(1.0, $cores * 0.75));
function load_ok(float $max): bool {
    $waited = 0;
    while (true) {
        $l = sys_getloadavg(); $cur = $l ? (float)$l[0] : 0.0;
        if ($cur <= $max) { if ($waited) logm('  load back to '.round($cur,2)." — resuming after {$waited}s"); return true; }
        if ($waited === 0) logm('  load '.round($cur,2)." > limit $max — pausing until it drops");
        if ($waited >= 1800) return false;      // give up after 30 min; next cron run continues
        sleep(15); $waited += 15;
    }
}
if (!load_ok($maxLoad)) { logm("Load stayed above $maxLoad for 30 min — skipping this run."); exit(0); }

if (!is_dir(REC_DIR)) { logm('ERROR: '.REC_DIR.' not found'); exit(1); }

try {
    $pdo  = db();
    $vdb  = new PDO('mysql:host='.DB_HOST.';dbname='.VICI_DB.';charset=utf8mb4', DB_USER, DB_PASS,
                    [PDO::ATTR_ERRMODE=>PDO::ERRMODE_EXCEPTION, PDO::ATTR_DEFAULT_FETCH_MODE=>PDO::FETCH_ASSOC]);
    // never block the live dialer: dirty reads, short lock waits
    $vdb->exec('SET SESSION TRANSACTION ISOLATION LEVEL READ UNCOMMITTED');
    $vdb->exec('SET SESSION innodb_lock_wait_timeout=5');
    $lists = $vdb->query('SELECT list_id, campaign_id FROM vicidial_lists')->fetchAll(PDO::FETCH_KEY_PAIR);
} catch (Throwable $e) { logm('DB error: '.$e->getMessage()); exit(1); }

function process(array $items, PDO $pdo, PDO $vdb, array $lists): int {
    // 1) skip files already indexed (one query for the batch)
    $names = array_keys($items);
    $st = $pdo->prepare('SELECT filename FROM rec_file_index WHERE filename IN ('.ph(count($names)).')');
    $st->execute($names);
    foreach ($st->fetchAll(PDO::FETCH_COLUMN) as $e) unset($items[$e]);
    if (!$items) return 0;

    // 2) VICIdial recording_log lookup (indexed on filename)
    $bases = []; $keys = [];
    foreach ($items as $fn => $_) {
        $b = preg_replace('/(-all)?\.mp3$/i', '', (string)$fn);
        $bases[$fn] = $b; $keys[$b] = 1; $keys[$b.'-all'] = 1;
    }
    $keys = array_keys($keys);
    $rl = [];
    $q = $vdb->prepare('SELECT filename,lead_id,user,length_in_sec,start_time FROM recording_log WHERE filename IN ('.ph(count($keys)).')');
    $q->execute($keys);
    foreach ($q->fetchAll() as $r) $rl[$r['filename']] = $r;

    // 3) lead info by PRIMARY KEY
    $ids = [];
    foreach ($rl as $r) if (!empty($r['lead_id'])) $ids[(int)$r['lead_id']] = 1;
    $leads = [];
    if ($ids) {
        $ids = array_keys($ids);
        $q = $vdb->prepare('SELECT lead_id,list_id,phone_number,first_name,last_name FROM vicidial_list WHERE lead_id IN ('.ph(count($ids)).')');
        $q->execute($ids);
        foreach ($q->fetchAll() as $r) $leads[(int)$r['lead_id']] = $r;
    }

    // 4) build rows + one multi-row INSERT
    $vals = []; $par = [];
    foreach ($items as $fn => [$path, $size]) {
        $b  = $bases[$fn];
        $r  = $rl[$b] ?? ($rl[$b.'-all'] ?? null);
        $ld = ($r && !empty($r['lead_id'])) ? ($leads[(int)$r['lead_id']] ?? null) : null;

        $date = $dt = null;
        if (preg_match('/^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})_/', (string)$fn, $m)) {
            $date = "$m[1]-$m[2]-$m[3]"; $dt = "$date $m[4]:$m[5]:$m[6]";
        }
        if ($r && !empty($r['start_time'])) { $dt = $r['start_time']; $date = substr($dt, 0, 10); }

        $phone = null;
        if (preg_match('/_(\d{7,15})/', (string)$fn, $m)) $phone = $m[1];
        if (!$phone && $ld) $phone = preg_replace('/\D/', '', (string)$ld['phone_number']);
        $phone = $phone ? substr($phone, 0, 20) : null;

        $agent = $r['user'] ?? null;
        $list  = $ld ? (int)$ld['list_id'] : null;
        $camp  = $list !== null ? ($lists[$list] ?? null) : null;

        array_push($par,
            (string)$fn, (string)$path, $phone, $phone ? strrev($phone) : null, $date, $dt,
            $agent, $camp, $ld ? (int)$ld['lead_id'] : null, $list,
            ($r && $r['length_in_sec'] !== null) ? (int)$r['length_in_sec'] : null,
            (int)round($size / 1024),
            $ld ? substr((string)$ld['first_name'], 0, 50) : null,
            $ld ? substr((string)$ld['last_name'], 0, 50) : null);
        $vals[] = '('.ph(14).')';
    }
    $pdo->beginTransaction();
    $ins = $pdo->prepare('INSERT IGNORE INTO rec_file_index
        (filename,filepath,phone_number,phone_rev,call_date,call_datetime,agent_user,campaign_id,lead_id,list_id,duration_sec,file_size_kb,first_name,last_name)
        VALUES '.implode(',', $vals));
    $ins->execute($par);
    $n = $ins->rowCount();
    $pdo->commit();
    return $n;
}

// ── file discovery: find (incremental unless --full or first run) ───────────
$pre = '';
if (trim((string)@shell_exec('command -v ionice 2>/dev/null')) !== '') $pre .= 'ionice -c3 ';
$pre .= 'nice -n 19 ';
$cmd = $pre.'find '.escapeshellarg(REC_DIR).' -type f -name '.escapeshellarg('*.mp3').' -mmin +2';  // +2: skip files still being written
$mode = 'FULL';
if (!$full && is_file(STATE_FILE)) {
    $mins = (int)ceil((time() - filemtime(STATE_FILE)) / 60) + 60;   // 1h overlap for safety
    $cmd .= ' -mmin -'.$mins;
    $mode = "incremental (last $mins min)";
}
$cmd .= ' -printf '.escapeshellarg('%p\t%s\n');
logm("=== Indexer started: $mode, load limit $maxLoad ===");

$h = popen($cmd, 'r');
if (!$h) { logm('ERROR: cannot run find'); exit(1); }

$batch = []; $seen = 0; $new = 0; $ok = true; $failed = false;
try {
    while (($line = fgets($h)) !== false) {
        $line = rtrim($line, "\n");
        $parts = explode("\t", $line, 2);
        if (count($parts) !== 2) continue;
        $batch[basename($parts[0])] = [$parts[0], (int)$parts[1]];
        $seen++;
        if (count($batch) >= BATCH) {
            $new += process($batch, $pdo, $vdb, $lists);
            $batch = [];
            if ($seen % 5000 === 0) logm("  ... scanned $seen, indexed $new new");
            usleep(PAUSE_US);
            if (!load_ok($maxLoad)) { logm('Load too high for 30 min — stopping early, next run resumes.'); $ok = false; break; }
        }
    }
    if ($ok && $batch) $new += process($batch, $pdo, $vdb, $lists);
} catch (Throwable $e) {
    if ($pdo->inTransaction()) $pdo->rollBack();
    logm('ERROR: '.$e->getMessage()); $ok = false; $failed = true;
}
pclose($h);

// Only advance the checkpoint on a clean finish (touch to run START time)
if ($ok) {
    @touch(STATE_FILE, $startTime);
    try {   // housekeeping: keep the small tables small
        $pdo->exec('DELETE FROM rec_sessions   WHERE expires_at < NOW()');
        $pdo->exec('DELETE FROM rec_login_fail WHERE attempted_at < DATE_SUB(NOW(), INTERVAL 1 DAY)');
        $pdo->exec('DELETE FROM rec_audit      WHERE logged_at < DATE_SUB(NOW(), INTERVAL 180 DAY) LIMIT 5000');
    } catch (Throwable $e) { logm('housekeeping: '.$e->getMessage()); }
}
logm(($failed ? "=== FINISHED WITH ERRORS" : "=== Done").". Scanned: $seen, new files indexed: $new ===");
exit($failed ? 1 : 0);   // non-zero exit so cron/monitoring can see failures
PHPEOF

cat > "$PORTAL_BASE/manage_users.php" << 'PHPEOF'
<?php
/* Portal user management (CLI only).
 *   php manage_users.php list
 *   php manage_users.php add <username> [admin|viewer] ["Full Name"] [--generate]
 *   php manage_users.php passwd <username> [--generate]
 *   php manage_users.php enable|disable|delete <username>
 */
if (PHP_SAPI !== 'cli') exit(1);
require_once '__CONFIG__';
$a = array_values(array_filter($argv, fn($x) => $x !== '--generate'));
$gen = in_array('--generate', $argv, true);
$cmd = $a[1] ?? ''; $user = $a[2] ?? '';

function ask_password(): string {
    if (function_exists('stream_isatty') && stream_isatty(STDIN)) {
        fwrite(STDERR, 'Password (min 8 chars): '); shell_exec('stty -echo');
        $p1 = rtrim((string)fgets(STDIN), "\r\n"); shell_exec('stty echo'); fwrite(STDERR, "\nRepeat: ");
        shell_exec('stty -echo'); $p2 = rtrim((string)fgets(STDIN), "\r\n"); shell_exec('stty echo'); fwrite(STDERR, "\n");
        if ($p1 !== $p2) { fwrite(STDERR, "Passwords do not match.\n"); exit(1); }
        return $p1;
    }
    return rtrim((string)fgets(STDIN), "\r\n");           // piped: read one line
}
function new_password(bool $gen): array {
    if ($gen) { $p = substr(strtr(base64_encode(random_bytes(12)), '+/=', 'xyz'), 0, 14); return [$p, true]; }
    return [ask_password(), false];
}
function need_user(string $u) {
    $s = db()->prepare('SELECT id FROM rec_users WHERE username=?'); $s->execute([$u]);
    $id = $s->fetchColumn(); if (!$id) { fwrite(STDERR, "No such user: $u\n"); exit(1); } return (int)$id;
}

switch ($cmd) {
case 'list':
    foreach (db()->query('SELECT username,role,full_name,active,last_login FROM rec_users ORDER BY username') as $r)
        printf("%-20s %-7s %-8s %-24s last login: %s\n", $r['username'], $r['role'], $r['active'] ? 'active' : 'DISABLED', $r['full_name'], $r['last_login'] ?: 'never');
    break;
case 'add':
    if (!preg_match('/^[A-Za-z0-9._-]{3,50}$/', $user)) { fwrite(STDERR, "Username: 3-50 chars, letters/digits/._-\n"); exit(1); }
    $role = in_array($a[3] ?? 'viewer', ['admin','viewer'], true) ? ($a[3] ?? 'viewer') : 'viewer';
    $full = $a[4] ?? $user;
    [$pw, $shown] = new_password($gen);
    if (strlen($pw) < 8 || strlen($pw) > 72) { fwrite(STDERR, "Password must be 8-72 characters.\n"); exit(1); }
    try {
        db()->prepare('INSERT INTO rec_users(username,pass_hash,full_name,role,active)VALUES(?,?,?,?,1)')
            ->execute([$user, password_hash($pw, PASSWORD_BCRYPT), $full, $role]);
    } catch (PDOException $e) { fwrite(STDERR, "User already exists.\n"); exit(1); }
    echo "Created $role '$user'".($shown ? "  password: $pw" : '')."\n"; break;
case 'passwd':
    $id = need_user($user); [$pw, $shown] = new_password($gen);
    if (strlen($pw) < 8 || strlen($pw) > 72) { fwrite(STDERR, "Password must be 8-72 characters.\n"); exit(1); }
    db()->prepare('UPDATE rec_users SET pass_hash=? WHERE id=?')->execute([password_hash($pw, PASSWORD_BCRYPT), $id]);
    db()->prepare('DELETE FROM rec_sessions WHERE user_id=?')->execute([$id]);
    echo "Password updated for '$user' (all sessions signed out)".($shown ? "  new password: $pw" : '')."\n"; break;
case 'enable': case 'disable':
    $id = need_user($user);
    db()->prepare('UPDATE rec_users SET active=? WHERE id=?')->execute([$cmd === 'enable' ? 1 : 0, $id]);
    if ($cmd === 'disable') db()->prepare('DELETE FROM rec_sessions WHERE user_id=?')->execute([$id]);
    echo "User '$user' {$cmd}d\n"; break;
case 'delete':
    $id = need_user($user);
    db()->prepare('DELETE FROM rec_sessions WHERE user_id=?')->execute([$id]);
    db()->prepare('DELETE FROM rec_users WHERE id=?')->execute([$id]);
    echo "User '$user' deleted\n"; break;
default:
    fwrite(STDERR, "Usage: php manage_users.php list | add <user> [admin|viewer] [\"Full Name\"] [--generate] | passwd <user> [--generate] | enable|disable|delete <user>\n"); exit(1);
}
PHPEOF

sed -i "s#__CONFIG__#$PORTAL_DIR/includes/config.php#g; s#__LOG__#$LOG#g" "$PORTAL_BASE/indexer.php" "$PORTAL_BASE/manage_users.php"
chown root:root "$PORTAL_BASE/indexer.php" "$PORTAL_BASE/manage_users.php"; chmod 700 "$PORTAL_BASE/indexer.php" "$PORTAL_BASE/manage_users.php"
for f in "$PORTAL_BASE"/*.php "$PORTAL_DIR"/api/*.php "$PORTAL_DIR"/includes/*.php; do
    php -l "$f" >/dev/null 2>&1 || err "PHP syntax error in $f"
done
ok "Indexer created"

###############################################################################
# STEP 8 — CRON + LOGROTATE
###############################################################################
info "Installing cron jobs..."
PHPBIN=$(command -v php)
IDX="nice -n 19 $PHPBIN $PORTAL_BASE/indexer.php"
command -v ionice >/dev/null 2>&1 && IDX="ionice -c3 $IDX"
# Incremental every 30 min (cheap: only new files) + weekly full reconcile (Sun 03:30 server time)
# `flock -n` + the indexer's own lock = it is impossible to have 2 running at once
(crontab -l 2>/dev/null | grep -v "recording_portal" || true; \
 echo "*/30 * * * * flock -n /var/lock/recording_portal_cron.lock timeout 20m $IDX >> $LOG 2>&1"; \
 echo "30 3 * * 0 flock -n /var/lock/recording_portal_cron.lock timeout 6h $IDX --full >> $LOG 2>&1") | crontab -

cat > /etc/logrotate.d/recording_portal << LREOF
$LOG {
    weekly
    rotate 4
    compress
    missingok
    notifempty
}
LREOF
ok "Cron installed (incremental every 30 min, full reconcile Sundays 03:30)"

###############################################################################
# STEP 9 — INITIAL INDEX (background, throttled, single instance)
###############################################################################
info "Starting initial index in background (lowest CPU/IO priority, load-aware)..."
nohup flock -n /var/lock/recording_portal_cron.lock timeout 12h $IDX --full >> "$LOG" 2>&1 &
ok "Initial indexer started (PID $!). It pauses automatically whenever server load is high."

###############################################################################
# DONE
###############################################################################
DOMAIN=$(hostname -f 2>/dev/null || hostname)
PUB_DOMAIN=$(grep -rhE '^[[:space:]]*ServerName[[:space:]]+[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+[[:space:]]*$' /etc/apache2/vhosts.d /etc/httpd/conf.d /etc/apache2/sites-enabled 2>/dev/null | awk '{print $2}' | grep -vE '^(localhost|127\.)' | head -1 || true)
[ -n "${PUB_DOMAIN:-}" ] && DOMAIN="$PUB_DOMAIN"

echo ""
echo "╔══════════════════════════════════════════════════════════╗"
echo "║   ✅  Recording Portal v3 — Installation Complete!       ║"
echo "╚══════════════════════════════════════════════════════════╝"
echo "  URL:        https://$DOMAIN/recording"
echo "  Username:   $PORTAL_ADMIN_USER"
echo "  Password:   $PORTAL_ADMIN_PASS      (save it now — change after first login)"
echo ""
echo "  Recordings: $RECORDING_DIR"
echo "  Database:   $PORTAL_DB"
echo "  Web files:  $PORTAL_DIR"
echo "  Indexer:    $PORTAL_BASE/indexer.php   (log: $LOG)"
echo ""
echo "  Monitor:    tail -f $LOG"
echo "  Add users:  $PHPBIN $PORTAL_BASE/manage_users.php add <username> viewer \"Full Name\""
echo "  Users list: $PHPBIN $PORTAL_BASE/manage_users.php list"
echo "  Manual run: $PHPBIN $PORTAL_BASE/indexer.php [--full]"
echo "  Tune load:  IDX_MAX_LOAD=3.0 $PHPBIN $PORTAL_BASE/indexer.php"
[ "$WARNINGS" -gt 0 ] && echo "  ⚠  $WARNINGS warning(s) above — please review them."
echo ""
