<?php
// 黃金瞳 GoldenEyes 測試版 API — 呼叫方式：api/?a=動作名稱，JSON 內容
declare(strict_types=1);
require __DIR__ . '/lib.php';
require __DIR__ . '/ext.php';

$a = (string)(body()['a'] ?? '');
try {
    switch ($a) {
        case 'ping': out(['version' => GE_VERSION, 'time' => now()]);
        case 'register': register();
        case 'login': login();
        case 'logout': logout();
        case 'me': out(me_view(auth()));
        case 'update_profile': update_profile();
        case 'delete_account': delete_account();
        case 'sync': sync();
        case 'zones': out(zones_of((int)auth()['id']));
        case 'zone_add': zone_add();
        case 'zone_delete': zone_delete();
        case 'user_card': user_card();
        case 'start_chat': start_chat();
        case 'respond_chat': respond_chat();
        case 'conversations': conversations();
        case 'messages': messages();
        case 'send': send_message();
        case 'block': block_user();
        case 'report': report();
        case 'merchant_create': merchant_create();
        case 'merchant': merchant_detail();
        case 'review_add': review_add();
        case 'demo_spawn': demo_spawn();
        case 'demo_clear': demo_clear();
        case 'diag': diag();
        case 'code_mine': code_mine();
        case 'code_create': code_create();
        case 'codes': codes_list();
        case 'code_delete': code_delete();
        case 'code_resolve': code_resolve();
        case 'building_create': building_create();
        case 'building': building_detail();
        case 'floor_set': floor_set();
        case 'sos_start': sos_start();
        case 'sos_cancel': sos_cancel();
        case 'sos_mine': sos_mine();
        case 'sos_list': sos_list();
        case 'sos_ack': sos_ack();
        case 'uwb_send': uwb_send();
        case 'friend_request': friend_request();
        case 'friend_respond': friend_respond();
        case 'friend_remove': friend_remove();
        case 'friends': friends_list();
        case 'merchant_update': merchant_update();
        case 'merchant_delete': merchant_delete();
        case 'my_merchants': my_merchants();
        case 'ws_ticket': ws_ticket();
        default: fail('未知的 API 動作', 404);
    }
} catch (PDOException $e) {
    error_log('[GoldenEyes] ' . $e->getMessage());
    fail('資料庫錯誤，請稍後再試', 500);
}

// ---------------- 帳號 ----------------
function register() {
    $email = strtolower(str_in('email', 190));
    if (!filter_var($email, FILTER_VALIDATE_EMAIL)) fail('Email 格式不正確');
    $pw = (string)(body()['password'] ?? '');
    if (strlen($pw) < 8) fail('密碼至少 8 個字元');
    $nick = str_in('nickname', 20);
    $birth = str_in('birth_date', 10);
    if (!age_ok($birth)) fail('本服務僅限年滿 18 歲使用');
    if (one('SELECT id FROM users WHERE email = ?', [$email])) fail('這個 Email 已經註冊過了');
    q('INSERT INTO users (email, pass_hash, nickname, birth_date, created_at, is_visible) VALUES (?,?,?,?,?,1)',   // 新帳號預設「探索中」
        [$email, password_hash($pw, PASSWORD_DEFAULT), $nick, $birth, now()]);
    $id = (int)db()->lastInsertId();
    out(['token' => new_session($id), 'me' => me_view(one('SELECT * FROM users WHERE id = ?', [$id]))]);
}
function login() {
    $email = strtolower(str_in('email', 190));
    $pw = (string)(body()['password'] ?? '');
    $u = one('SELECT * FROM users WHERE email = ? AND is_bot = 0', [$email]);
    if (!$u || !password_verify($pw, $u['pass_hash'])) { usleep(400000); fail('Email 或密碼錯誤'); }
    if ($u['status'] !== 'active') fail('此帳號已停用');
    out(['token' => new_session((int)$u['id']), 'me' => me_view($u)]);
}
function new_session(int $uid): string {
    $t = bin2hex(random_bytes(32));
    q('INSERT INTO sessions (token, user_id, created_at, last_at) VALUES (?,?,?,?)', [hash('sha256', $t), $uid, now(), now()]);
    return $t;
}
function logout() {
    $u = auth();
    q('DELETE FROM sessions WHERE token = ?', [hash('sha256', (string)($_SERVER['HTTP_X_TOKEN'] ?? body()['token'] ?? ''))]);
    q('DELETE FROM positions WHERE user_id = ?', [$u['id']]);
    out(true);
}
function update_profile() {
    $u = auth(); $b = body(); $set = []; $p = [];
    if (array_key_exists('nickname', $b)) { $set[] = 'nickname = ?'; $p[] = str_in('nickname', 20); }
    if (array_key_exists('bubble_text', $b)) { $set[] = 'bubble_text = ?'; $p[] = str_in('bubble_text', 30, false); }
    if (array_key_exists('mode', $b)) { $m = in_array($b['mode'], ['vehicle', 'device'], true) ? $b['mode'] : 'person'; $set[] = 'mode = ?'; $p[] = $m; }
    if (array_key_exists('rescuer', $b)) { $set[] = 'rescuer = ?'; $p[] = $b['rescuer'] ? 1 : 0; }
    if (array_key_exists('car_model', $b)) { $set[] = 'car_model = ?'; $p[] = str_in('car_model', 40, false); }
    if (array_key_exists('club', $b)) { $set[] = 'club = ?'; $p[] = str_in('club', 20, false); }
    if (array_key_exists('allow_dm', $b)) { $set[] = 'allow_dm = ?'; $p[] = $b['allow_dm'] ? 1 : 0; }
    if (array_key_exists('is_visible', $b)) {
        $v = $b['is_visible'] ? 1 : 0; $set[] = 'is_visible = ?'; $p[] = $v;
        if (!$v) q('DELETE FROM positions WHERE user_id = ?', [$u['id']]); // 隱身立即移除位置
    }
    if ($set) { $p[] = $u['id']; q('UPDATE users SET ' . implode(', ', $set) . ' WHERE id = ?', $p); }
    out(me_view(one('SELECT * FROM users WHERE id = ?', [$u['id']])));
}
function delete_account() {
    $u = auth(); $id = (int)$u['id'];
    $pw = (string)(body()['password'] ?? '');
    if (!password_verify($pw, $u['pass_hash'])) fail('密碼錯誤');
    demo_clear_for($id);
    foreach (['sessions', 'positions', 'privacy_zones'] as $t) q("DELETE FROM $t WHERE user_id = ?", [$id]);
    q('DELETE FROM blocks WHERE blocker_id = ? OR blocked_id = ?', [$id, $id]);
    q('DELETE FROM friends WHERE user_low = ? OR user_high = ?', [$id, $id]);
    $convs = all('SELECT id FROM conversations WHERE user_low = ? OR user_high = ?', [$id, $id]);
    foreach ($convs as $c) { q('DELETE FROM messages WHERE conv_id = ?', [$c['id']]); q('DELETE FROM conv_reads WHERE conv_id = ?', [$c['id']]); }
    q('DELETE FROM conversations WHERE user_low = ? OR user_high = ?', [$id, $id]);
    q('DELETE FROM reviews WHERE user_id = ?', [$id]);
    q('DELETE FROM users WHERE id = ?', [$id]);
    out(true);
}

// ---------------- 屏蔽區 ----------------
function zones_of(int $uid): array {
    return array_map(fn($z) => ['id' => (int)$z['id'], 'name' => $z['name'], 'lat' => (float)$z['lat'], 'lon' => (float)$z['lon'], 'radius_m' => (int)$z['radius_m']],
        all('SELECT * FROM privacy_zones WHERE user_id = ? ORDER BY id', [$uid]));
}
function zone_add() {
    $u = auth();
    if ((int)one('SELECT COUNT(*) c FROM privacy_zones WHERE user_id = ?', [$u['id']])['c'] >= 10) fail('最多設定 10 個屏蔽區');
    $name = str_in('name', 20);
    $lat = num_in('lat', -90, 90); $lon = num_in('lon', -180, 180);
    $r = (int)num_in('radius_m', 50, 2000);
    q('INSERT INTO privacy_zones (user_id, name, lat, lon, radius_m, created_at) VALUES (?,?,?,?,?,?)', [$u['id'], $name, $lat, $lon, $r, now()]);
    out(zones_of((int)$u['id']));
}
function zone_delete() {
    $u = auth();
    q('DELETE FROM privacy_zones WHERE id = ? AND user_id = ?', [(int)num_in('id'), $u['id']]);
    out(zones_of((int)$u['id']));
}
function in_zone(int $uid, float $lat, float $lon): ?string {
    foreach (all('SELECT name, lat, lon, radius_m FROM privacy_zones WHERE user_id = ?', [$uid]) as $z) {
        if (haversine($lat, $lon, (float)$z['lat'], (float)$z['lon']) <= (float)$z['radius_m']) return $z['name'];
    }
    return null;
}

// ---------------- 位置同步 + 附近查詢（每 2 秒一次） ----------------
function sync() {
    $u = auth(); $uid = (int)$u['id'];
    $lat = num_in('lat', -90, 90); $lon = num_in('lon', -180, 180);
    $acc = num_in('acc', 0, 100000, false) ?? 30;
    $speed = max(0, num_in('speed', -1, 200, false) ?? 0);
    $heading = num_in('heading', -1, 360, false);
    $alt = num_in('alt', -500, 9000, false); $altAcc = num_in('alt_acc', 0, 1000, false);
    // 原生 App 回報：平台、是否有 UWB、藍牙臨時 ID、手機動作特徵（10Hz 垂直加速度，最近 4 秒）
    $b0 = body();
    $platform = in_array($b0['platform'] ?? 'web', ['ios', 'android', 'web'], true) ? ($b0['platform'] ?? 'web') : 'web';
    $uwbCap = !empty($b0['uwb']) ? 1 : 0;
    $bleEid = isset($b0['ble_eid']) && is_numeric($b0['ble_eid']) ? (int)$b0['ble_eid'] : null;
    $motion = isset($b0['motion']) && is_string($b0['motion']) && preg_match('/^-?\d{1,3}(,-?\d{1,3}){0,99}$/', $b0['motion']) ? $b0['motion'] : null;
    $motionT = isset($b0['motion_t']) && is_numeric($b0['motion_t']) ? (int)$b0['motion_t'] : null;
    $t = now();
    update_floor_state($u, $lat, $lon, $acc, $alt, $altAcc);

    $zone = in_zone($uid, $lat, $lon);
    $published = false;
    if ($u['is_visible'] && $zone === null) {
        $ex = one('SELECT user_id FROM positions WHERE user_id = ?', [$uid]);
        if ($ex) q('UPDATE positions SET lat=?, lon=?, acc=?, speed=?, heading=?, alt=?, alt_acc=?, platform=?, uwb=?, ble_eid=?, motion=?, motion_t=?, updated_at=? WHERE user_id=?', [$lat, $lon, $acc, $speed, $heading, $alt, $altAcc, $platform, $uwbCap, $bleEid, $motion, $motionT, $t, $uid]);
        else q('INSERT INTO positions (user_id, lat, lon, acc, speed, heading, alt, alt_acc, platform, uwb, ble_eid, motion, motion_t, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)', [$uid, $lat, $lon, $acc, $speed, $heading, $alt, $altAcc, $platform, $uwbCap, $bleEid, $motion, $motionT, $t]);
        $published = true;
        push_notify(['t' => 'pos', 'uid' => $uid, 'lat' => $lat, 'lon' => $lon]);
    } else {
        // 隱身中或位於屏蔽區：不保存任何位置
        q('DELETE FROM positions WHERE user_id = ?', [$uid]);
        push_notify(['t' => 'gone', 'uid' => $uid]);
    }
    // 清除離線者（避免幽靈氣泡），並移除 1 小時前的示範假人
    if (random_int(1, 6) === 1) q('DELETE FROM positions WHERE updated_at < ?', [$t - ONLINE_SEC]);   // 查詢本身已過濾離線者，清理不必每次做
    if (random_int(1, 20) === 1) clean_old_bots();
    $blk = blocked_set($uid);

    $entities = [];
    // 互惠可見：自己公開才看得到人物 / 車輛
    if ($u['is_visible']) {
        [$a1, $a2, $o1, $o2] = bbox($lat, $lon, NEAR_PEOPLE_M);
        $rows = all('SELECT p.*, u.nickname, u.bubble_text, u.mode, u.car_model, u.club, u.is_bot, u.cur_building, u.cur_floor, u.floor_src, u.rescuer
            FROM positions p JOIN users u ON u.id = p.user_id
            WHERE p.lat BETWEEN ? AND ? AND p.lon BETWEEN ? AND ? AND p.user_id <> ? AND p.updated_at >= ?
              AND u.is_visible = 1 AND u.status = \'active\' AND u.is_bot = 0',
            [$a1, $a2, $o1, $o2, $uid, $t - ONLINE_SEC]);
        $fr = friend_ids($uid);
        foreach ($rows as $r) {
            if (isset($blk[(int)$r['user_id']])) continue;
            $entities[] = entity_from($r, $lat, $lon) + ['friend' => isset($fr[(int)$r['user_id']]) ? 1 : 0];
        }
        // 自己召喚的示範假人（只有自己看得到），會在原地小範圍走動
        foreach (all('SELECT * FROM users WHERE is_bot = 1 AND bot_owner = ?', [$uid]) as $b) {
            if (isset($blk[(int)$b['id']])) continue;
            $ph = (float)$b['bot_phase'];
            $sway = $b['mode'] === 'vehicle' ? 0 : 4.0;
            [$bl, $bo] = offset((float)$b['bot_lat'], (float)$b['bot_lon'], fmod($ph * 57 + 90, 360), $sway * sin($t / 6 + $ph));
            $entities[] = entity_from($b + ['user_id' => $b['id'], 'lat' => $bl, 'lon' => $bo, 'acc' => 5, 'speed' => $sway ? 0.6 : 0, 'heading' => null, 'updated_at' => $t], $lat, $lon) + ['friend' => isset($fr[(int)$b['id']]) ? 1 : 0];
        }
    }
    [$a1, $a2, $o1, $o2] = bbox($lat, $lon, NEAR_MERCHANT_M);
    $ms = all('SELECT * FROM merchants WHERE lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?', [$a1, $a2, $o1, $o2]);
    $rt = [];
    if ($ms) {
        $ids = array_map(fn($m) => (int)$m['id'], $ms);
        foreach (all('SELECT merchant_id, COUNT(*) n, AVG(rating) avg FROM reviews WHERE merchant_id IN (' . implode(',', $ids) . ') GROUP BY merchant_id') as $r) $rt[(int)$r['merchant_id']] = $r;
    }
    foreach ($ms as $m) {
        $st = $rt[(int)$m['id']] ?? ['n' => 0, 'avg' => null];
        $entities[] = [
            'id' => 'm' . $m['id'], 'kind' => 'merchant', 'ref' => (int)$m['id'], 'mine' => (int)$m['owner_id'] === $uid ? 1 : 0,
            'name' => $m['name'], 'text' => $m['intro'], 'category' => $m['category'],
            'lat' => (float)$m['lat'], 'lon' => (float)$m['lon'], 'acc' => 3,
            'dist' => round(haversine($lat, $lon, (float)$m['lat'], (float)$m['lon']), 1),
            'bearing' => round(bearing($lat, $lon, (float)$m['lat'], (float)$m['lon']), 1),
            'rating' => $st['avg'] !== null ? round((float)$st['avg'], 1) : null, 'reviews' => (int)$st['n'],
            'building_id' => $m['building_id'] === null ? null : (int)$m['building_id'], 'floor' => $m['floor'] === null ? null : (int)$m['floor'], 'floor_label' => floor_label($m['floor'] === null ? null : (int)$m['floor']),
        ];
    }
    // 大樓 / 房屋
    [$a1, $a2, $o1, $o2] = bbox($lat, $lon, BUILDING_RADIUS_M);
    $bs = all('SELECT * FROM buildings WHERE lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?', [$a1, $a2, $o1, $o2]);
    $bc = []; $bsos = [];
    if ($bs) {
        $in = implode(',', array_map(fn($b) => (int)$b['id'], $bs));
        if ($u['is_visible']) foreach (all("SELECT x.cur_building b, COUNT(*) c FROM users x JOIN positions p ON p.user_id = x.id WHERE x.cur_building IN ($in) AND p.updated_at >= ? AND x.is_visible = 1 GROUP BY x.cur_building", [$t - ONLINE_SEC]) as $r) $bc[(int)$r['b']] = (int)$r['c'];
        foreach (all("SELECT building_id b, COUNT(*) c FROM sos WHERE building_id IN ($in) AND status = 'active' AND updated_at >= ? GROUP BY building_id", [$t - 86400]) as $r) $bsos[(int)$r['b']] = (int)$r['c'];
    }
    foreach ($bs as $b) {
        $cnt = $bc[(int)$b['id']] ?? 0;
        $sosN = $bsos[(int)$b['id']] ?? 0;
        $entities[] = ['id' => 'b' . $b['id'], 'kind' => 'building', 'ref' => (int)$b['id'], 'name' => $b['name'], 'btype' => $b['kind'],
            'text' => ($b['kind'] === 'house' ? '房屋' : '大樓') . ' · ' . $b['floors_above'] . ' 層' . ($b['floors_below'] ? ' / 地下 ' . $b['floors_below'] . ' 層' : ''),
            'lat' => (float)$b['lat'], 'lon' => (float)$b['lon'], 'acc' => 3, 'floors_above' => (int)$b['floors_above'], 'people' => $cnt, 'sos' => $sosN, 'radius_m' => (int)$b['radius_m'],
            'dist' => round(haversine($lat, $lon, (float)$b['lat'], (float)$b['lon']), 1), 'bearing' => round(bearing($lat, $lon, (float)$b['lat'], (float)$b['lon']), 1)];
    }
    // 求救訊號（不受雷達公開與否限制，任何人都看得到附近的求救）
    foreach (sos_nearby($uid, $lat, $lon, true) as $s) {
        if ($s['mine']) continue;
        $entities[] = ['id' => 's' . $s['id'], 'kind' => 'sos', 'ref' => $s['id'], 'name' => 'SOS ' . $s['nickname'], 'text' => trim(($s['building'] ? $s['building'] . ' ' : '') . $s['floor_label'] . ($s['trapped'] ? ' 受困' : '') . ($s['injured'] ? ' 受傷' : '') . ' ' . $s['people'] . ' 人'),
            'lat' => $s['lat'], 'lon' => $s['lon'], 'acc' => $s['acc'], 'dist' => $s['dist'], 'bearing' => $s['bearing'], 'stale' => $s['stale'], 'age' => $s['age'], 'floor' => $s['floor'], 'acks' => count($s['acks'])];
    }
    $mySos = one("SELECT id FROM sos WHERE user_id = ? AND status = 'active'", [$uid]);
    $inbox = uwb_inbox($uid);
    $unread = unread_total($uid);
    $pending = (int)one("SELECT COUNT(*) c FROM conversations WHERE (user_low = ? OR user_high = ?) AND status = 'pending' AND initiator <> ?", [$uid, $uid, $uid])['c'];
    $friendReq = (int)one("SELECT COUNT(*) c FROM friends WHERE (user_low = ? OR user_high = ?) AND status = 'pending' AND requester <> ?", [$uid, $uid, $uid])['c'];
    out([
        'published' => $published, 'zone' => $zone, 'visible' => (int)$u['is_visible'],
        'drive_lock' => $speed > DRIVE_LOCK_MPS, 'entities' => $entities,
        'unread' => $unread, 'pending' => $pending, 'server_time' => $t, 'server_ms' => (int)round(microtime(true) * 1000), 'version' => GE_VERSION, 'uwb_inbox' => $inbox, 'friend_req' => $friendReq, 'me' => me_view($u), 'my_sos' => $mySos ? (int)$mySos['id'] : null,
        'place' => $u['cur_building'] !== null ? ['building_id' => (int)$u['cur_building'], 'floor' => $u['cur_floor'] === null ? null : (int)$u['cur_floor'], 'floor_label' => floor_label($u['cur_floor'] === null ? null : (int)$u['cur_floor']), 'src' => $u['floor_src'], 'name' => (one('SELECT name FROM buildings WHERE id = ?', [(int)$u['cur_building']])['name'] ?? '')] : null,
    ]);
}
function entity_from(array $r, float $lat, float $lon): array {
    $kind = $r['mode'] === 'vehicle' ? 'vehicle' : ($r['mode'] === 'device' ? 'device' : 'person');
    return [
        'id' => 'u' . $r['user_id'], 'kind' => $kind, 'ref' => (int)$r['user_id'],
        'name' => $kind === 'vehicle' && $r['car_model'] !== '' ? $r['car_model'] . '・' . $r['nickname'] : $r['nickname'],
        'text' => $r['bubble_text'], 'club' => $r['club'], 'is_bot' => (int)$r['is_bot'],
        'lat' => (float)$r['lat'], 'lon' => (float)$r['lon'], 'acc' => (float)$r['acc'],
        'speed' => (float)$r['speed'], 'heading' => $r['heading'] === null ? null : (float)$r['heading'],
        'dist' => round(haversine($lat, $lon, (float)$r['lat'], (float)$r['lon']), 1),
        'bearing' => round(bearing($lat, $lon, (float)$r['lat'], (float)$r['lon']), 1),
        'age' => now() - (int)$r['updated_at'],
        'floor' => isset($r['cur_floor']) && $r['cur_floor'] !== null ? (int)$r['cur_floor'] : null, 'floor_label' => floor_label(isset($r['cur_floor']) && $r['cur_floor'] !== null ? (int)$r['cur_floor'] : null), 'floor_src' => $r['floor_src'] ?? null,
        'building_id' => isset($r['cur_building']) && $r['cur_building'] !== null ? (int)$r['cur_building'] : null, 'rescuer' => (int)($r['rescuer'] ?? 0),
        'platform' => $r['platform'] ?? 'web', 'uwb' => (int)($r['uwb'] ?? 0), 'ble_eid' => isset($r['ble_eid']) && $r['ble_eid'] !== null ? (int)$r['ble_eid'] : null,
        'motion' => (isset($r['motion']) && $r['motion'] !== null && haversine($lat, $lon, (float)$r['lat'], (float)$r['lon']) <= MOTION_RANGE_M) ? $r['motion'] : null, 'motion_t' => isset($r['motion_t']) && $r['motion_t'] !== null ? (int)$r['motion_t'] : null,
    ];
}

function user_card() {
    $u = auth();
    $id = (int)num_in('id');
    $t = one('SELECT * FROM users WHERE id = ? AND status = \'active\'', [$id]);
    if (!$t || is_blocked_between((int)$u['id'], $id)) fail('找不到這位用戶', 404);
    $conv = one('SELECT * FROM conversations WHERE user_low = ? AND user_high = ?', [min($u['id'], $id), max($u['id'], $id)]);
    out(public_user($t) + ['allow_dm' => (int)$t['allow_dm'], 'conversation' => $conv ? conv_view($conv, (int)$u['id']) : null, 'friend' => friend_state((int)$u['id'], $id)]);
}

// ---------------- 私訊 ----------------
function drive_locked(int $uid): bool {
    $p = one('SELECT speed, updated_at FROM positions WHERE user_id = ?', [$uid]);
    return $p && (float)$p['speed'] > DRIVE_LOCK_MPS && (int)$p['updated_at'] > now() - 15;
}
function conv_view(array $c, int $me): array {
    $other = (int)$c['user_low'] === $me ? (int)$c['user_high'] : (int)$c['user_low'];
    return ['id' => (int)$c['id'], 'other_id' => $other, 'status' => $c['status'], 'initiator' => (int)$c['initiator'], 'mine' => (int)$c['initiator'] === $me];
}
function start_chat() {
    $u = auth(); $me = (int)$u['id'];
    $to = (int)num_in('to');
    $msg = str_in('body', 300);
    if ($to === $me) fail('不能傳訊給自己');
    if (drive_locked($me)) fail('行進中（超過 15 km/h）已鎖定傳訊，請停車後再試');
    $t = one('SELECT * FROM users WHERE id = ? AND status = \'active\'', [$to]);
    if (!$t || is_blocked_between($me, $to)) fail('無法傳訊給這位用戶');
    $lo = min($me, $to); $hi = max($me, $to);
    $c = one('SELECT * FROM conversations WHERE user_low = ? AND user_high = ?', [$lo, $hi]);
    if ($c) {
        if ($c['status'] === 'accepted') { insert_msg((int)$c['id'], $me, $msg); bot_reply($t, (int)$c['id']); out(conv_view(one('SELECT * FROM conversations WHERE id = ?', [$c['id']]), $me)); }
        if ($c['status'] === 'pending') fail((int)$c['initiator'] === $me ? '已送出招呼，請等待對方同意' : '對方已向你打招呼，請到訊息中接受');
        fail('這段對話已關閉');
    }
    $today = (int)one('SELECT COUNT(*) c FROM conversations WHERE initiator = ? AND created_at >= ?', [$me, now() - 86400])['c'];
    if ($today >= DAILY_ICEBREAKERS) fail('今日破冰次數已達上限（' . DAILY_ICEBREAKERS . ' 次）');
    $status = ((int)$t['allow_dm'] || (int)$t['is_bot']) ? 'accepted' : 'pending';
    q('INSERT INTO conversations (user_low, user_high, initiator, status, created_at, updated_at) VALUES (?,?,?,?,?,?)', [$lo, $hi, $me, $status, now(), now()]);
    $cid = (int)db()->lastInsertId();
    insert_msg($cid, $me, $msg);
    bot_reply($t, $cid);
    out(conv_view(one('SELECT * FROM conversations WHERE id = ?', [$cid]), $me));
}
function respond_chat() {
    $u = auth(); $me = (int)$u['id'];
    $c = one('SELECT * FROM conversations WHERE id = ? AND (user_low = ? OR user_high = ?)', [(int)num_in('id'), $me, $me]);
    if (!$c || $c['status'] !== 'pending' || (int)$c['initiator'] === $me) fail('找不到待回覆的招呼');
    $st = (body()['accept'] ?? false) ? 'accepted' : 'declined';
    q('UPDATE conversations SET status = ?, updated_at = ? WHERE id = ?', [$st, now(), $c['id']]);
    out(conv_view(one('SELECT * FROM conversations WHERE id = ?', [$c['id']]), $me));
}
function insert_msg(int $cid, int $sender, string $body): void {
    q('INSERT INTO messages (conv_id, sender_id, body, created_at) VALUES (?,?,?,?)', [$cid, $sender, $body, now()]);
    $c = one('SELECT user_low, user_high FROM conversations WHERE id = ?', [$cid]);
    if ($c) push_notify(['t' => 'poke', 'uid' => (int)$c['user_low'] === $sender ? (int)$c['user_high'] : (int)$c['user_low'], 'why' => 'msg']);
    q('UPDATE conversations SET updated_at = ? WHERE id = ?', [now(), $cid]);
}
function unread_total(int $me): int {
    $n = 0;
    foreach (all("SELECT id FROM conversations WHERE (user_low = ? OR user_high = ?) AND status = 'accepted'", [$me, $me]) as $c) $n += unread_in((int)$c['id'], $me);
    return $n;
}
function unread_in(int $cid, int $me): int {
    $r = one('SELECT last_read_id FROM conv_reads WHERE conv_id = ? AND user_id = ?', [$cid, $me]);
    return (int)one('SELECT COUNT(*) c FROM messages WHERE conv_id = ? AND sender_id <> ? AND id > ?', [$cid, $me, $r ? (int)$r['last_read_id'] : 0])['c'];
}
function conversations() {
    $u = auth(); $me = (int)$u['id']; $res = [];
    foreach (all("SELECT * FROM conversations WHERE (user_low = ? OR user_high = ?) AND status <> 'blocked' ORDER BY updated_at DESC", [$me, $me]) as $c) {
        $v = conv_view($c, $me);
        if (is_blocked_between($me, $v['other_id'])) continue;
        $o = one('SELECT nickname, is_bot FROM users WHERE id = ?', [$v['other_id']]);
        $last = one('SELECT body, sender_id, created_at FROM messages WHERE conv_id = ? ORDER BY id DESC LIMIT 1', [$c['id']]);
        $res[] = $v + ['other_name' => $o['nickname'] ?? '（已刪除）', 'last' => $last['body'] ?? '', 'last_at' => (int)($last['created_at'] ?? $c['updated_at']), 'unread' => unread_in((int)$c['id'], $me)];
    }
    out($res);
}
function messages() {
    $u = auth(); $me = (int)$u['id'];
    $cid = (int)num_in('id'); $after = (int)(num_in('after', 0, null, false) ?? 0);
    $c = one('SELECT * FROM conversations WHERE id = ? AND (user_low = ? OR user_high = ?)', [$cid, $me, $me]);
    if (!$c) fail('找不到對話', 404);
    $rows = all('SELECT id, sender_id, body, created_at FROM messages WHERE conv_id = ? AND id > ? ORDER BY id LIMIT 200', [$cid, $after]);
    if ($rows) {
        $lastId = (int)end($rows)['id'];
        $ex = one('SELECT last_read_id FROM conv_reads WHERE conv_id = ? AND user_id = ?', [$cid, $me]);
        if ($ex) q('UPDATE conv_reads SET last_read_id = ? WHERE conv_id = ? AND user_id = ?', [max($lastId, (int)$ex['last_read_id']), $cid, $me]);
        else q('INSERT INTO conv_reads (conv_id, user_id, last_read_id) VALUES (?,?,?)', [$cid, $me, $lastId]);
    }
    out(['conversation' => conv_view($c, $me), 'messages' => array_map(fn($m) => ['id' => (int)$m['id'], 'me' => (int)$m['sender_id'] === $me, 'body' => $m['body'], 'at' => (int)$m['created_at']], $rows)]);
}
function send_message() {
    $u = auth(); $me = (int)$u['id'];
    $c = one('SELECT * FROM conversations WHERE id = ? AND (user_low = ? OR user_high = ?)', [(int)num_in('id'), $me, $me]);
    if (!$c) fail('找不到對話', 404);
    if ($c['status'] !== 'accepted') fail($c['status'] === 'pending' ? '對方尚未接受你的招呼' : '這段對話已關閉');
    if (drive_locked($me)) fail('行進中（超過 15 km/h）已鎖定傳訊，請停車後再試');
    $v = conv_view($c, $me);
    if (is_blocked_between($me, $v['other_id'])) fail('無法傳訊');
    insert_msg((int)$c['id'], $me, str_in('body', 1000));
    $o = one('SELECT * FROM users WHERE id = ?', [$v['other_id']]);
    if ($o) bot_reply($o, (int)$c['id']);
    out(true);
}

// ---------------- 封鎖 / 檢舉 ----------------
function block_user() {
    $u = auth(); $me = (int)$u['id']; $id = (int)num_in('id');
    if ($id === $me) fail('不能封鎖自己');
    if (!one('SELECT 1 FROM blocks WHERE blocker_id = ? AND blocked_id = ?', [$me, $id]))
        q('INSERT INTO blocks (blocker_id, blocked_id, created_at) VALUES (?,?,?)', [$me, $id, now()]);
    q("UPDATE conversations SET status = 'blocked' WHERE user_low = ? AND user_high = ?", [min($me, $id), max($me, $id)]);
    q('DELETE FROM friends WHERE user_low = ? AND user_high = ?', [min($me, $id), max($me, $id)]);
    out(true);
}
function report() {
    $u = auth();
    $type = in_array(body()['target_type'] ?? '', ['user', 'merchant', 'review', 'message'], true) ? body()['target_type'] : fail('檢舉類型錯誤');
    $reason = in_array(body()['reason'] ?? '', ['harassment', 'stalking', 'spam', 'fake', 'minor', 'other'], true) ? body()['reason'] : 'other';
    q('INSERT INTO reports (reporter_id, target_type, target_id, reason, detail, created_at) VALUES (?,?,?,?,?,?)',
        [$u['id'], $type, (int)num_in('target_id'), $reason, str_in('detail', 500, false), now()]);
    out(true);
}

// ---------------- 店家與評論 ----------------
function merchant_create() {
    $u = auth();
    if ((int)one('SELECT COUNT(*) c FROM merchants WHERE owner_id = ?', [$u['id']])['c'] >= 20) fail('每個帳號最多建立 20 家測試店家');
    q('INSERT INTO merchants (owner_id, name, category, intro, lat, lon, radius_m, is_test, created_at) VALUES (?,?,?,?,?,?,?,1,?)', [
        $u['id'], str_in('name', 40), str_in('category', 20, false), str_in('intro', 40, false),
        num_in('lat', -90, 90), num_in('lon', -180, 180), (int)(num_in('radius_m', 15, 300, false) ?? 40), now()]);
    $mid = (int)db()->lastInsertId();
    $bid = num_in('building_id', 0, null, false);
    if ($bid && one('SELECT id FROM buildings WHERE id = ?', [(int)$bid])) q('UPDATE merchants SET building_id = ?, floor = ? WHERE id = ?', [(int)$bid, num_in('floor', -20, 200, false), $mid]);
    out(['id' => $mid]);
}
function merchant_detail() {
    $u = auth();
    $m = one('SELECT * FROM merchants WHERE id = ?', [(int)num_in('id')]);
    if (!$m) fail('找不到店家', 404);
    $st = one('SELECT COUNT(*) n, AVG(rating) avg FROM reviews WHERE merchant_id = ?', [$m['id']]);
    $dist = [];
    foreach (all('SELECT rating, COUNT(*) n FROM reviews WHERE merchant_id = ? GROUP BY rating', [$m['id']]) as $r) $dist[(int)$r['rating']] = (int)$r['n'];
    $sort = body()['sort'] ?? 'new';
    $order = $sort === 'top' ? 'r.rating DESC, r.created_at DESC' : ($sort === 'onsite' ? 'r.onsite DESC, r.created_at DESC' : 'r.created_at DESC');
    $revs = all("SELECT r.*, u.nickname FROM reviews r JOIN users u ON u.id = r.user_id WHERE r.merchant_id = ? ORDER BY $order LIMIT 100", [$m['id']]);
    out([
        'id' => (int)$m['id'], 'name' => $m['name'], 'category' => $m['category'], 'intro' => $m['intro'],
        'lat' => (float)$m['lat'], 'lon' => (float)$m['lon'], 'radius_m' => (int)$m['radius_m'], 'is_test' => (int)$m['is_test'],
        'mine' => (int)$m['owner_id'] === (int)$u['id'],
        'rating' => $st['avg'] !== null ? round((float)$st['avg'], 1) : null, 'count' => (int)$st['n'], 'dist' => $dist,
        'reviews' => array_map(fn($r) => ['id' => (int)$r['id'], 'nickname' => $r['nickname'], 'rating' => (int)$r['rating'], 'content' => $r['content'], 'onsite' => (int)$r['onsite'], 'at' => (int)$r['created_at'], 'mine' => (int)$r['user_id'] === (int)$u['id']], $revs),
    ]);
}
function review_add() {
    $u = auth();
    $m = one('SELECT * FROM merchants WHERE id = ?', [(int)num_in('merchant_id')]);
    if (!$m) fail('找不到店家', 404);
    $rating = (int)num_in('rating', 1, 5);
    $content = str_in('content', 500);
    if (one('SELECT id FROM reviews WHERE merchant_id = ? AND user_id = ? AND created_at > ?', [$m['id'], $u['id'], now() - 30 * 86400]))
        fail('30 天內每家店只能評論一次');
    $lat = num_in('lat', -90, 90, false); $lon = num_in('lon', -180, 180, false);
    $acc = min(30.0, num_in('acc', 0, 100000, false) ?? 30);
    $onsite = 0;
    if ($lat !== null && $lon !== null) {
        $onsite = haversine($lat, $lon, (float)$m['lat'], (float)$m['lon']) <= (float)$m['radius_m'] + $acc ? 1 : 0;
    }
    q('INSERT INTO reviews (merchant_id, user_id, rating, content, onsite, created_at) VALUES (?,?,?,?,?,?)', [$m['id'], $u['id'], $rating, $content, $onsite, now()]);
    out(['onsite' => $onsite]);
}

// ---------------- 連線診斷（只回傳與 sync 相同可見範圍內的資訊） ----------------
function diag() {
    $u = auth(); $uid = (int)$u['id']; $t = now();
    $lat = num_in('lat', -90, 90, false); $lon = num_in('lon', -180, 180, false);
    $pos = one('SELECT * FROM positions WHERE user_id = ?', [$uid]);
    $zone = ($lat !== null && $lon !== null) ? in_zone($uid, $lat, $lon) : null;
    $total = (int)one('SELECT COUNT(*) c FROM positions p JOIN users u ON u.id = p.user_id WHERE p.updated_at >= ? AND u.is_visible = 1 AND u.is_bot = 0', [$t - ONLINE_SEC])['c'];
    $nearby = []; $hidden = 0;
    if ($lat !== null && $lon !== null && $u['is_visible']) {
        [$a1, $a2, $o1, $o2] = bbox($lat, $lon, NEAR_PEOPLE_M);
        foreach (all('SELECT p.*, u.nickname FROM positions p JOIN users u ON u.id = p.user_id WHERE p.lat BETWEEN ? AND ? AND p.lon BETWEEN ? AND ? AND p.user_id <> ? AND p.updated_at >= ? AND u.is_visible = 1 AND u.is_bot = 0',
            [$a1, $a2, $o1, $o2, $uid, $t - ONLINE_SEC]) as $r) {
            if (is_blocked_between($uid, (int)$r['user_id'])) { $hidden++; continue; }
            $nearby[] = ['id' => (int)$r['user_id'], 'nickname' => $r['nickname'], 'dist' => round(haversine($lat, $lon, (float)$r['lat'], (float)$r['lon']), 1), 'acc' => (float)$r['acc'], 'age' => $t - (int)$r['updated_at']];
        }
    }
    out([
        'me' => ['id' => $uid, 'nickname' => $u['nickname'], 'is_visible' => (int)$u['is_visible'], 'published' => (bool)$pos, 'pos_age' => $pos ? $t - (int)$pos['updated_at'] : null, 'in_zone' => $zone],
        'online_total' => $total, 'radius_m' => NEAR_PEOPLE_M, 'nearby' => $nearby, 'hidden_nearby' => $hidden, 'server_time' => $t, 'version' => GE_VERSION,
    ]);
}

// ---------------- 示範假人（單人測試用） ----------------
function demo_spawn() {
    $u = auth(); $me = (int)$u['id'];
    $lat = num_in('lat', -90, 90); $lon = num_in('lon', -180, 180);
    $h = num_in('heading', -1, 360, false) ?? 0;
    demo_clear_for($me);
    $bots = [
        ['小安（示範）', '剛買完咖啡，歡迎認識！', 'person', '', -12, 12],
        ['阿哲（示範）', '尋找附近喝咖啡夥伴', 'person', '', 8, 22],
        ['Mia（示範）', '週末想找人一起看展', 'person', '', 25, 45],
        ['阿凱（示範）', '同款車友打招呼！', 'vehicle', 'Model 3', -30, 70],
    ];
    foreach ($bots as $i => [$nick, $text, $mode, $car, $db, $dist]) {
        [$bl, $bo] = offset($lat, $lon, fmod($h + $db + 360, 360), $dist);
        q('INSERT INTO users (email, pass_hash, nickname, birth_date, bubble_text, mode, car_model, is_visible, allow_dm, is_bot, bot_owner, bot_lat, bot_lon, bot_phase, created_at)
           VALUES (?,?,?,?,?,?,?,1,1,1,?,?,?,?,?)',
            ['bot' . $me . '_' . $i . '_' . bin2hex(random_bytes(3)) . '@demo.local', '-', $nick, '1995-01-01', $text, $mode, $car, $me, $bl, $bo, $i * 1.7, now()]);
    }
    // 若附近 300m 內沒有店家，在正前方 35m 建一家示範店家
    $merchant = null;
    [$a1, $a2, $o1, $o2] = bbox($lat, $lon, 300);
    if (!one('SELECT id FROM merchants WHERE lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?', [$a1, $a2, $o1, $o2])) {
        [$ml, $mo] = offset($lat, $lon, $h, 35);
        q('INSERT INTO merchants (owner_id, name, category, intro, lat, lon, radius_m, is_test, created_at) VALUES (?,?,?,?,?,?,40,1,?)',
            [$me, '晨光手沖咖啡（示範）', '咖啡', '手沖單品買一送一', $ml, $mo, now()]);
        $merchant = (int)db()->lastInsertId();
    }
    out(['bots' => count($bots), 'merchant' => $merchant]);
}
function demo_clear() { $u = auth(); demo_clear_for((int)$u['id']); out(true); }
function demo_clear_for(int $owner): void {
    foreach (all('SELECT id FROM users WHERE is_bot = 1 AND bot_owner = ?', [$owner]) as $b) {
        $id = (int)$b['id'];
        foreach (all('SELECT id FROM conversations WHERE user_low = ? OR user_high = ?', [$id, $id]) as $c) {
            q('DELETE FROM messages WHERE conv_id = ?', [$c['id']]); q('DELETE FROM conv_reads WHERE conv_id = ?', [$c['id']]);
        }
        q('DELETE FROM conversations WHERE user_low = ? OR user_high = ?', [$id, $id]);
        q('DELETE FROM blocks WHERE blocker_id = ? OR blocked_id = ?', [$id, $id]);
    q('DELETE FROM friends WHERE user_low = ? OR user_high = ?', [$id, $id]);
        q('DELETE FROM users WHERE id = ?', [$id]);
    }
}
function clean_old_bots(): void {
    foreach (all('SELECT DISTINCT bot_owner FROM users WHERE is_bot = 1 AND created_at < ?', [now() - 3600]) as $r) demo_clear_for((int)$r['bot_owner']);
}
function bot_reply(array $bot, int $cid): void {
    if (!(int)$bot['is_bot']) return;
    $n = (int)one('SELECT COUNT(*) c FROM messages WHERE conv_id = ? AND sender_id = ?', [$cid, $bot['id']])['c'];
    $lines = ['嗨～我也在附近，看到你的氣泡了！', '我在咖啡店門口，你呢？', '這個 App 滿有趣的耶 😄', '好呀，有空可以一起喝杯咖啡', '（示範假人只會說這幾句，真人測試請用兩支手機）'];
    insert_msg($cid, (int)$bot['id'], $lines[min($n, count($lines) - 1)]);
}

// ---------------- UWB 配對資訊交換（iOS NearbyInteraction token、Android UWB 參數） ----------------
function uwb_send() {
    $u = auth(); $me = (int)$u['id'];
    $to = (int)num_in('to');
    $kind = (string)(body()['kind'] ?? '');
    if (!in_array($kind, ['ni_token', 'and_addr', 'and_ctrl', 'reset'], true)) fail('UWB 訊息類型錯誤');
    $payload = (string)(body()['payload'] ?? '');
    if (strlen($payload) > 4000) fail('UWB 訊息過長');
    if (!$u['is_visible'] || is_blocked_between($me, $to)) fail('無法與這位用戶建立 UWB');
    $a = one('SELECT lat, lon, updated_at FROM positions WHERE user_id = ?', [$me]);
    $b = one('SELECT lat, lon, updated_at FROM positions WHERE user_id = ?', [$to]);
    if (!$a || !$b || $b['updated_at'] < now() - ONLINE_SEC) fail('對方目前不在線上');
    if (haversine((float)$a['lat'], (float)$a['lon'], (float)$b['lat'], (float)$b['lon']) > UWB_RANGE_M + 40) fail('距離太遠，無法建立 UWB');
    q('DELETE FROM uwb_msgs WHERE created_at < ?', [now() - 120]);
    if ((int)one('SELECT COUNT(*) c FROM uwb_msgs WHERE to_id = ?', [$to])['c'] > 60) fail('對方的 UWB 訊息過多，稍後再試');
    q('INSERT INTO uwb_msgs (to_id, from_id, kind, payload, created_at) VALUES (?,?,?,?,?)', [$to, $me, $kind, $payload, now()]);
    push_notify(['t' => 'poke', 'uid' => $to, 'why' => 'uwb']);
    out(true);
}
function uwb_inbox(int $uid): array {
    $rows = all('SELECT id, from_id, kind, payload, created_at FROM uwb_msgs WHERE to_id = ? ORDER BY id LIMIT 40', [$uid]);
    if ($rows) q('DELETE FROM uwb_msgs WHERE to_id = ? AND id <= ?', [$uid, (int)end($rows)['id']]);
    return array_map(fn($r) => ['from' => (int)$r['from_id'], 'kind' => $r['kind'], 'payload' => $r['payload'], 'at' => (int)$r['created_at']], $rows);
}

// ---------------- 好友 ----------------
function friend_ids(int $uid): array {
    $out = [];
    foreach (all("SELECT user_low, user_high FROM friends WHERE (user_low = ? OR user_high = ?) AND status = 'accepted'", [$uid, $uid]) as $r)
        $out[(int)$r['user_low'] === $uid ? (int)$r['user_high'] : (int)$r['user_low']] = true;
    return $out;
}
/** none / friend / sent（我送出等待中）/ received（對方邀請我） */
function friend_state(int $me, int $other): string {
    $f = one('SELECT * FROM friends WHERE user_low = ? AND user_high = ?', [min($me, $other), max($me, $other)]);
    if (!$f) return 'none';
    if ($f['status'] === 'accepted') return 'friend';
    return (int)$f['requester'] === $me ? 'sent' : 'received';
}
function friend_request() {
    $u = auth(); $me = (int)$u['id']; $id = (int)num_in('id');
    if ($id === $me) fail('不能加自己為好友');
    $t = one("SELECT id, is_bot FROM users WHERE id = ? AND status = 'active'", [$id]);
    if (!$t || is_blocked_between($me, $id)) fail('找不到這位用戶', 404);
    $lo = min($me, $id); $hi = max($me, $id); $now = now();
    $f = one('SELECT * FROM friends WHERE user_low = ? AND user_high = ?', [$lo, $hi]);
    if (!$f) {
        if ((int)one("SELECT COUNT(*) c FROM friends WHERE requester = ? AND status = 'pending' AND created_at > ?", [$me, $now - 86400])['c'] >= 50) fail('今天送出的好友邀請太多了');
        // 示範假人自動接受，方便測試
        q('INSERT INTO friends (user_low, user_high, requester, status, created_at, updated_at) VALUES (?,?,?,?,?,?)', [$lo, $hi, $me, (int)$t['is_bot'] ? 'accepted' : 'pending', $now, $now]);
        push_notify(['t' => 'poke', 'uid' => $id, 'why' => 'friend']);
    } elseif ($f['status'] === 'pending' && (int)$f['requester'] !== $me) {
        q("UPDATE friends SET status = 'accepted', updated_at = ? WHERE id = ?", [$now, $f['id']]);   // 對方也邀請過我 → 直接成為好友
    }
    out(['friend' => friend_state($me, $id)]);
}
function friend_respond() {
    $u = auth(); $me = (int)$u['id']; $id = (int)num_in('id');
    $f = one("SELECT * FROM friends WHERE user_low = ? AND user_high = ? AND status = 'pending' AND requester = ?", [min($me, $id), max($me, $id), $id]);
    if (!$f) fail('找不到這個好友邀請', 404);
    if (!empty(body()['accept'])) q("UPDATE friends SET status = 'accepted', updated_at = ? WHERE id = ?", [now(), $f['id']]);
    else q('DELETE FROM friends WHERE id = ?', [$f['id']]);
    out(['friend' => friend_state($me, $id)]);
}
function friend_remove() {
    $u = auth(); $me = (int)$u['id']; $id = (int)num_in('id');
    q('DELETE FROM friends WHERE user_low = ? AND user_high = ?', [min($me, $id), max($me, $id)]);
    out(['friend' => 'none']);
}
function friends_list() {
    $u = auth(); $me = (int)$u['id'];
    $rows = all("SELECT f.*, x.id uid, x.nickname, x.bubble_text, x.mode, p.updated_at seen FROM friends f
        JOIN users x ON x.id = CASE WHEN f.user_low = ? THEN f.user_high ELSE f.user_low END
        LEFT JOIN positions p ON p.user_id = x.id
        WHERE (f.user_low = ? OR f.user_high = ?) AND x.status = 'active' ORDER BY f.updated_at DESC LIMIT 500", [$me, $me, $me]);
    $out = ['friends' => [], 'received' => [], 'sent' => []];
    foreach ($rows as $r) {
        $v = ['id' => (int)$r['uid'], 'nickname' => $r['nickname'], 'text' => $r['bubble_text'], 'mode' => $r['mode'],
              'online' => $r['seen'] !== null && (int)$r['seen'] >= now() - ONLINE_SEC, 'at' => (int)$r['updated_at']];
        if ($r['status'] === 'accepted') $out['friends'][] = $v;
        elseif ((int)$r['requester'] === $me) $out['sent'][] = $v; else $out['received'][] = $v;
    }
    out($out);
}

// ---------------- 店家管理 ----------------
function own_merchant(int $uid): array {
    $m = one('SELECT * FROM merchants WHERE id = ?', [(int)num_in('id')]);
    if (!$m) fail('找不到店家', 404);
    if ((int)$m['owner_id'] !== $uid) fail('只有建立者可以修改這家店', 403);
    return $m;
}
function merchant_update() {
    $u = auth(); $m = own_merchant((int)$u['id']);
    $b = body();
    $name = array_key_exists('name', $b) ? str_in('name', 40) : $m['name'];
    $cat = array_key_exists('category', $b) ? (string)str_in('category', 20, false) : $m['category'];
    $intro = array_key_exists('intro', $b) ? (string)str_in('intro', 40, false) : $m['intro'];
    $rad = array_key_exists('radius_m', $b) ? (int)num_in('radius_m', 15, 300) : (int)$m['radius_m'];
    $lat = (float)$m['lat']; $lon = (float)$m['lon'];
    if (!empty($b['move_here'])) { $lat = num_in('lat', -90, 90); $lon = num_in('lon', -180, 180); }
    q('UPDATE merchants SET name = ?, category = ?, intro = ?, radius_m = ?, lat = ?, lon = ? WHERE id = ?', [$name, $cat, $intro, $rad, $lat, $lon, $m['id']]);
    out(['id' => (int)$m['id']]);
}
function merchant_delete() {
    $u = auth(); $m = own_merchant((int)$u['id']);
    q('DELETE FROM reviews WHERE merchant_id = ?', [$m['id']]);
    q('DELETE FROM merchants WHERE id = ?', [$m['id']]);
    out(true);
}
function my_merchants() {
    $u = auth();
    out(array_map(fn($m) => ['id' => (int)$m['id'], 'name' => $m['name'], 'category' => $m['category'], 'intro' => $m['intro'], 'radius_m' => (int)$m['radius_m'],
        'lat' => (float)$m['lat'], 'lon' => (float)$m['lon']], all('SELECT * FROM merchants WHERE owner_id = ? ORDER BY id DESC', [(int)$u['id']])));
}
