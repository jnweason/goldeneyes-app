<?php
// 黃金瞳 GoldenEyes 測試版 — 共用函式（此檔禁止直接以網址存取，見 .htaccess）
declare(strict_types=1);

const GE_VERSION = '1.5.0-beta';
define('GE_T0', $_SERVER['REQUEST_TIME_FLOAT'] ?? microtime(true));
const SCHEMA_VERSION = 4;
const UWB_RANGE_M = 60;      // 只與這個距離內的人建立 UWB 測距
const MOTION_RANGE_M = 40;
const SOS_RADIUS_M = 5000;
const BUILDING_RADIUS_M = 2000;
const ONLINE_SEC = 25;          // 超過 25 秒沒有心跳視為離線
const NEAR_PEOPLE_M = 500;      // 人物 / 車輛查詢半徑
const NEAR_MERCHANT_M = 2000;   // 店家查詢半徑
const DRIVE_LOCK_MPS = 4.17;    // 15 km/h
const DAILY_ICEBREAKERS = 20;

function ge_config(): array {
    static $cfg = null;
    if ($cfg === null) {
        $f = __DIR__ . '/config.php';
        if (!is_file($f)) { fail('系統尚未安裝，請先開啟 install.php 完成安裝。', 503); }
        $cfg = require $f;
    }
    return $cfg;
}

function db(): PDO {
    static $pdo = null;
    if ($pdo === null) {
        $c = ge_config();
        $pdo = new PDO($c['dsn'], $c['user'] ?? null, $c['pass'] ?? null, [
            PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
            PDO::ATTR_DEFAULT_FETCH_MODE => PDO::FETCH_ASSOC,
            PDO::ATTR_EMULATE_PREPARES => false,
            // 持久連線：省去每次請求重新連 MySQL 的時間（共享主機上約 20–80 ms）
            PDO::ATTR_PERSISTENT => !str_starts_with($c['dsn'], 'sqlite'),
        ]);
        if (str_starts_with($c['dsn'], 'sqlite')) { $pdo->exec('PRAGMA foreign_keys = ON'); }
        ensure_schema($pdo, str_starts_with($c['dsn'], 'sqlite') ? 'sqlite' : 'mysql');
    }
    return $pdo;
}

/** 資料庫自動升級：舊版安裝會在第一次呼叫 API 時自動新增資料表與欄位，資料完全保留 */
function ensure_schema(PDO $pdo, string $driver): void {
    $v = 0;
    try { $r = $pdo->query("SELECT v FROM meta WHERE k = 'schema'")->fetch(); $v = $r ? (int)$r['v'] : 0; } catch (Throwable $e) { $v = 0; }
    if ($v >= SCHEMA_VERSION) return;
    require_once __DIR__ . '/schema.php';
    foreach (ge_schema($driver) as $sql) { try { $pdo->exec($sql); } catch (Throwable $e) { /* 已存在的索引 */ } }
    foreach (ge_alters() as $sql) { try { $pdo->exec($sql); } catch (Throwable $e) { /* 欄位已存在 */ } }
    try { $pdo->exec("DELETE FROM meta WHERE k = 'schema'"); $pdo->exec("INSERT INTO meta (k, v) VALUES ('schema', '" . SCHEMA_VERSION . "')"); } catch (Throwable $e) {}
}

function q(string $sql, array $p = []): PDOStatement { $s = db()->prepare($sql); $s->execute($p); return $s; }
function one(string $sql, array $p = []): ?array { $r = q($sql, $p)->fetch(); return $r === false ? null : $r; }
function all(string $sql, array $p = []): array { return q($sql, $p)->fetchAll(); }

function gz_start(): void {
    static $on = false;
    if ($on || headers_sent()) return;
    $on = true;
    if (extension_loaded('zlib') && !ini_get('zlib.output_compression') && str_contains($_SERVER['HTTP_ACCEPT_ENCODING'] ?? '', 'gzip')) ob_start('ob_gzhandler');
}
function out($data) {
    gz_start();
    header('Content-Type: application/json; charset=utf-8');
    header('Cache-Control: no-store');
    // srv_ms：伺服器處理時間（毫秒），App 用來區分「網路延遲」與「主機處理」
    echo json_encode(['ok' => true, 'data' => $data, 'srv_ms' => (int)round((microtime(true) - GE_T0) * 1000)], JSON_UNESCAPED_UNICODE);
    exit;
}
function fail(string $msg, int $code = 400) {
    http_response_code($code);
    header('Content-Type: application/json; charset=utf-8');
    echo json_encode(['ok' => false, 'error' => $msg], JSON_UNESCAPED_UNICODE);
    exit;
}

function body(): array {
    static $b = null;
    if ($b === null) {
        $raw = file_get_contents('php://input') ?: '';
        $b = $raw !== '' ? (json_decode($raw, true) ?: []) : [];
        $b = array_merge($_GET, $_POST, $b);
    }
    return $b;
}
function str_in(string $k, int $max, bool $required = true): string {
    $v = trim((string)(body()[$k] ?? ''));
    if ($required && $v === '') fail("缺少欄位：$k");
    if (mb_strlen($v) > $max) fail("$k 最多 $max 字");
    return $v;
}
function num_in(string $k, ?float $min = null, ?float $max = null, bool $required = true): ?float {
    $v = body()[$k] ?? null;
    if ($v === null || $v === '') { if ($required) fail("缺少欄位：$k"); return null; }
    if (!is_numeric($v)) fail("$k 必須是數字");
    $v = (float)$v;
    if (($min !== null && $v < $min) || ($max !== null && $v > $max)) fail("$k 超出範圍");
    return $v;
}

function now(): int { return time(); }

function auth(): array {
    $t = $_SERVER['HTTP_X_TOKEN'] ?? (body()['token'] ?? '');
    if (!is_string($t) || strlen($t) !== 64) fail('請先登入', 401);
    static $cache = [];
    if (isset($cache[$t])) return $cache[$t];
    $u = one('SELECT u.*, s.last_at AS sess_last_at FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.token = ?', [hash('sha256', $t)]);
    if (!$u || $u['status'] !== 'active') fail('登入已失效，請重新登入', 401);
    // 每分鐘最多寫入一次（原本每 2 秒同步都寫一次資料庫）
    if ((int)$u['sess_last_at'] < now() - 60) q('UPDATE sessions SET last_at = ? WHERE token = ?', [now(), hash('sha256', $t)]);
    unset($u['sess_last_at']);
    return $cache[$t] = $u;
}

function haversine(float $lat1, float $lon1, float $lat2, float $lon2): float {
    $r = 6371008.8;
    $p1 = deg2rad($lat1); $p2 = deg2rad($lat2);
    $dp = $p2 - $p1; $dl = deg2rad($lon2 - $lon1);
    $a = sin($dp / 2) ** 2 + cos($p1) * cos($p2) * sin($dl / 2) ** 2;
    return 2 * $r * asin(min(1, sqrt($a)));
}
function bearing(float $lat1, float $lon1, float $lat2, float $lon2): float {
    $p1 = deg2rad($lat1); $p2 = deg2rad($lat2); $dl = deg2rad($lon2 - $lon1);
    $y = sin($dl) * cos($p2);
    $x = cos($p1) * sin($p2) - sin($p1) * cos($p2) * cos($dl);
    return fmod(rad2deg(atan2($y, $x)) + 360, 360);
}
function offset(float $lat, float $lon, float $bearingDeg, float $dist): array {
    $b = deg2rad($bearingDeg);
    $dn = cos($b) * $dist; $de = sin($b) * $dist;
    return [$lat + $dn / 111320.0, $lon + $de / (111320.0 * cos(deg2rad($lat)))];
}
function bbox(float $lat, float $lon, float $r): array {
    $dLat = $r / 111320.0; $dLon = $r / (111320.0 * max(0.01, cos(deg2rad($lat))));
    return [$lat - $dLat, $lat + $dLat, $lon - $dLon, $lon + $dLon];
}

// ---------------- 即時推播（VPS 版才有；共享主機會自動略過） ----------------
/** 把事件排入佇列，回應送出給使用者後才通知推播伺服器（不拖慢 API） */
function push_notify(array $ev): void {
    static $queue = null;
    $cfg = ge_config()['push'] ?? null;
    if (!$cfg || empty($cfg['notify'])) return;
    if ($queue === null) {
        $queue = [];
        register_shutdown_function(function () use (&$queue, $cfg) {
            if (!$queue) return;
            if (function_exists('fastcgi_finish_request')) fastcgi_finish_request();
            $ctx = stream_context_create(['http' => ['method' => 'POST', 'timeout' => 0.3, 'ignore_errors' => true,
                'header' => "Content-Type: application/json\r\nX-Secret: " . $cfg['secret'] . "\r\n", 'content' => json_encode($queue)]]);
            @file_get_contents($cfg['notify'], false, $ctx);
        });
    }
    $queue[] = $ev;
}
function ws_ticket() {
    $u = auth();
    $cfg = ge_config()['push'] ?? null;
    if (!$cfg || empty($cfg['public'])) out(null);
    $payload = rtrim(strtr(base64_encode(json_encode(['uid' => (int)$u['id'], 'exp' => now() + 3600])), '+/', '-_'), '=');
    $sig = rtrim(strtr(base64_encode(hash_hmac('sha256', $payload, $cfg['secret'], true)), '+/', '-_'), '=');
    out(['url' => $cfg['public'], 'ticket' => $payload . '.' . $sig, 'ttl' => 3600]);
}

/** 一次取出與某人有封鎖關係的所有人（同步時避免每位對象各查一次） */
function blocked_set(int $uid): array {
    static $c = [];
    if (isset($c[$uid])) return $c[$uid];
    $s = [];
    foreach (all('SELECT blocker_id, blocked_id FROM blocks WHERE blocker_id = ? OR blocked_id = ?', [$uid, $uid]) as $r)
        $s[(int)$r['blocker_id'] === $uid ? (int)$r['blocked_id'] : (int)$r['blocker_id']] = true;
    return $c[$uid] = $s;
}
function is_blocked_between(int $a, int $b): bool {
    return (bool)one('SELECT 1 FROM blocks WHERE (blocker_id = ? AND blocked_id = ?) OR (blocker_id = ? AND blocked_id = ?)', [$a, $b, $b, $a]);
}

function age_ok(string $birth): bool {
    $d = DateTime::createFromFormat('Y-m-d', $birth);
    if (!$d || $d->format('Y-m-d') !== $birth) return false;
    return $d->diff(new DateTime('today'))->y >= 18;
}

function public_user(array $u): array {
    return [
        'id' => (int)$u['id'], 'nickname' => $u['nickname'], 'bubble_text' => $u['bubble_text'],
        'mode' => $u['mode'], 'car_model' => $u['car_model'], 'club' => $u['club'], 'rescuer' => (int)($u['rescuer'] ?? 0),
        'is_bot' => (int)$u['is_bot'],
    ];
}
function me_view(array $u): array {
    return public_user($u) + [
        'email' => $u['email'], 'birth_date' => $u['birth_date'],
        'is_visible' => (int)$u['is_visible'], 'allow_dm' => (int)$u['allow_dm'],
        'rescuer' => (int)($u['rescuer'] ?? 0),
        'cur_building' => $u['cur_building'] ?? null, 'cur_floor' => isset($u['cur_floor']) ? (int)$u['cur_floor'] : null, 'floor_src' => $u['floor_src'] ?? null,
    ];
}

function floor_label(?int $f): string {
    if ($f === null) return '';
    return $f < 0 ? 'B' . (-$f) : $f . 'F';
}
