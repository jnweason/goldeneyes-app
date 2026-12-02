<?php
// 黃金瞳 1.0 擴充：GE-Code 定位碼、聲波 ID、大樓樓層、緊急求救與救援
declare(strict_types=1);

const CODE_KINDS_STATIC = ['vehicle', 'house', 'building', 'floor', 'merchant', 'device'];
const DYN_CODE_TTL = 600;      // 動態碼有效 10 分鐘（每 5 分鐘輪換，前後重疊避免掃描中斷）
const DYN_CODE_ROTATE = 300;

// ================= 定位碼 =================
function new_code_value(): int {
    for ($i = 0; $i < 20; $i++) {
        $c = random_int(1, (1 << 24) - 1);
        if (!one('SELECT code FROM codes WHERE code = ?', [$c])) return $c;
    }
    fail('無法產生定位碼，請稍後再試', 500);
}
function new_sonic_id(): int {
    for ($i = 0; $i < 40; $i++) {
        $s = random_int(1, 65535);
        if (!one('SELECT code FROM codes WHERE sonic_id = ? AND (expires_at IS NULL OR expires_at > ?)', [$s, now()])) return $s;
    }
    return random_int(1, 65535);
}
/** 我的動態信標碼（螢幕顯示用）：每 5 分鐘輪換，舊碼保留到過期，避免正在掃描的人斷線 */
function code_mine() {
    $u = auth(); $uid = (int)$u['id']; $t = now();
    q('DELETE FROM codes WHERE dynamic = 1 AND expires_at < ?', [$t]);
    $c = one('SELECT * FROM codes WHERE owner_id = ? AND dynamic = 1 AND expires_at > ? ORDER BY expires_at DESC LIMIT 1', [$uid, $t]);
    if (!$c || (int)$c['expires_at'] - $t < DYN_CODE_TTL - DYN_CODE_ROTATE) {
        $code = new_code_value(); $sid = new_sonic_id();
        q('INSERT INTO codes (code, kind, ref_id, label, owner_id, dynamic, sonic_id, expires_at, created_at) VALUES (?,?,?,?,?,1,?,?,?)',
            [$code, $u['mode'] === 'vehicle' ? 'vehicle_live' : ($u['mode'] === 'device' ? 'device' : 'user'), $uid, $u['nickname'], $uid, $sid, $t + DYN_CODE_TTL, $t]);
        $c = one('SELECT * FROM codes WHERE code = ?', [$code]);
    }
    out(['code' => (int)$c['code'], 'sonic_id' => (int)$c['sonic_id'], 'expires_at' => (int)$c['expires_at'], 'rotate_in' => max(5, (int)$c['created_at'] + DYN_CODE_ROTATE - $t)]);
}
function code_create() {
    $u = auth(); $uid = (int)$u['id'];
    $kind = (string)(body()['kind'] ?? '');
    if (!in_array($kind, CODE_KINDS_STATIC, true)) fail('定位碼類型錯誤');
    if ((int)one('SELECT COUNT(*) c FROM codes WHERE owner_id = ? AND dynamic = 0', [$uid])['c'] >= 200) fail('每個帳號最多 200 個固定定位碼');
    $ref = (int)(num_in('ref_id', 0, null, false) ?? 0); $floor = null; $label = str_in('label', 40, false);
    if (in_array($kind, ['house', 'building', 'floor'], true)) {
        $b = one('SELECT * FROM buildings WHERE id = ? AND owner_id = ?', [$ref, $uid]);
        if (!$b) fail('只能為自己建立的大樓或房屋產生定位碼');
        if ($kind === 'floor') {
            $floor = (int)num_in('floor', -20, 200);
            if ($floor === 0 || $floor > (int)$b['floors_above'] || $floor < -(int)$b['floors_below']) fail('樓層超出這棟建築的範圍');
            $label = $label ?: $b['name'] . ' ' . floor_label($floor);
        } else $label = $label ?: $b['name'];
    } elseif ($kind === 'merchant') {
        $m = one('SELECT * FROM merchants WHERE id = ? AND owner_id = ?', [$ref, $uid]);
        if (!$m) fail('只能為自己建立的店家產生定位碼');
        $label = $label ?: $m['name'];
    } elseif ($kind === 'vehicle') {
        $ref = $uid; $label = $label ?: ($u['car_model'] ?: '我的車');
    } else { $ref = $uid; $label = $label ?: '我的裝置'; }
    $code = new_code_value();
    q('INSERT INTO codes (code, kind, ref_id, floor, label, owner_id, dynamic, created_at) VALUES (?,?,?,?,?,?,0,?)', [$code, $kind, $ref, $floor, $label, $uid, now()]);
    out(['code' => $code, 'kind' => $kind, 'label' => $label, 'floor' => $floor]);
}
function codes_list() {
    $u = auth();
    out(array_map(fn($c) => ['code' => (int)$c['code'], 'kind' => $c['kind'], 'ref_id' => (int)$c['ref_id'], 'floor' => $c['floor'] === null ? null : (int)$c['floor'], 'label' => $c['label'], 'created_at' => (int)$c['created_at']],
        all('SELECT * FROM codes WHERE owner_id = ? AND dynamic = 0 ORDER BY created_at DESC', [$u['id']])));
}
function code_delete() {
    $u = auth();
    q('DELETE FROM codes WHERE code = ? AND owner_id = ? AND dynamic = 0', [(int)num_in('code'), $u['id']]);
    out(true);
}
/** 解析畫面中掃到的定位碼 / 聽到的聲波 ID */
function code_resolve() {
    $u = auth(); $uid = (int)$u['id']; $t = now();
    $codes = array_slice(array_map('intval', (array)(body()['codes'] ?? [])), 0, 20);
    $sonics = array_slice(array_map('intval', (array)(body()['sonic'] ?? [])), 0, 20);
    $res = [];
    foreach ($codes as $code) {
        $c = one('SELECT * FROM codes WHERE code = ? AND (expires_at IS NULL OR expires_at > ?)', [$code, $t]);
        $res[] = ['code' => $code] + ($c ? describe_code($c, $uid) : ['found' => false]);
    }
    foreach ($sonics as $sid) {
        $c = one('SELECT * FROM codes WHERE sonic_id = ? AND expires_at > ?', [$sid, $t]);
        $res[] = ['sonic' => $sid] + ($c ? describe_code($c, $uid) : ['found' => false]);
    }
    out($res);
}
function describe_code(array $c, int $viewer): array {
    $owner = (int)$c['owner_id'];
    if ($owner !== $viewer && is_blocked_between($viewer, $owner)) return ['found' => false];
    $kind = $c['kind'];
    if (in_array($kind, ['user', 'vehicle_live', 'device'], true) || ($kind === 'vehicle')) {
        $o = one('SELECT * FROM users WHERE id = ? AND status = \'active\'', [$owner]);
        if (!$o) return ['found' => false];
        // 固定車貼碼：車主目前沒有公開時，只顯示「未公開車輛」，不洩漏身分
        if ($kind === 'vehicle' && !(int)$o['is_visible'] && $owner !== $viewer) return ['found' => true, 'kind' => 'vehicle', 'private' => true, 'label' => '未公開的車輛'];
        $ek = $kind === 'user' ? 'person' : ($kind === 'device' ? 'device' : 'vehicle');
        return ['found' => true, 'kind' => $ek, 'entity_id' => 'u' . $owner, 'ref' => $owner, 'label' => $c['label'] ?: $o['nickname'],
            'user' => public_user($o), 'floor' => $o['cur_floor'] === null ? null : (int)$o['cur_floor'], 'building_id' => $o['cur_building'] === null ? null : (int)$o['cur_building']];
    }
    if (in_array($kind, ['house', 'building', 'floor'], true)) {
        $b = one('SELECT * FROM buildings WHERE id = ?', [(int)$c['ref_id']]);
        if (!$b) return ['found' => false];
        return ['found' => true, 'kind' => $kind, 'entity_id' => 'b' . $b['id'], 'ref' => (int)$b['id'], 'label' => $c['label'], 'building' => building_view($b), 'floor' => $c['floor'] === null ? null : (int)$c['floor']];
    }
    if ($kind === 'merchant') {
        $m = one('SELECT * FROM merchants WHERE id = ?', [(int)$c['ref_id']]);
        if (!$m) return ['found' => false];
        return ['found' => true, 'kind' => 'merchant', 'entity_id' => 'm' . $m['id'], 'ref' => (int)$m['id'], 'label' => $m['name'], 'floor' => $m['floor'] === null ? null : (int)$m['floor']];
    }
    return ['found' => false];
}

// ================= 大樓 / 房屋 / 樓層 =================
function building_view(array $b): array {
    return ['id' => (int)$b['id'], 'kind' => $b['kind'], 'name' => $b['name'], 'address' => $b['address'], 'lat' => (float)$b['lat'], 'lon' => (float)$b['lon'],
        'radius_m' => (int)$b['radius_m'], 'floors_above' => (int)$b['floors_above'], 'floors_below' => (int)$b['floors_below'], 'floor_h' => (float)$b['floor_h'],
        'ground_alt' => $b['ground_alt'] === null ? null : round((float)$b['ground_alt'], 1)];
}
function building_create() {
    $u = auth();
    if ((int)one('SELECT COUNT(*) c FROM buildings WHERE owner_id = ?', [$u['id']])['c'] >= 20) fail('每個帳號最多建立 20 棟測試建築');
    $kind = (body()['kind'] ?? '') === 'house' ? 'house' : 'building';
    q('INSERT INTO buildings (owner_id, kind, name, address, lat, lon, radius_m, floors_above, floors_below, floor_h, created_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)', [
        $u['id'], $kind, str_in('name', 40), str_in('address', 100, false), num_in('lat', -90, 90), num_in('lon', -180, 180),
        (int)(num_in('radius_m', 10, 300, false) ?? 40), (int)num_in('floors_above', 1, 200), (int)(num_in('floors_below', 0, 20, false) ?? 0), num_in('floor_h', 2.4, 8, false) ?? 3.2, now()]);
    $id = (int)db()->lastInsertId();
    // 樓層碼一次產生
    if (body()['make_floor_codes'] ?? false) {
        $b = one('SELECT * FROM buildings WHERE id = ?', [$id]);
        for ($f = -(int)$b['floors_below']; $f <= (int)$b['floors_above']; $f++) {
            if ($f === 0) continue;
            q('INSERT INTO codes (code, kind, ref_id, floor, label, owner_id, dynamic, created_at) VALUES (?,?,?,?,?,?,0,?)', [new_code_value(), 'floor', $id, $f, $b['name'] . ' ' . floor_label($f), $u['id'], now()]);
        }
        q('INSERT INTO codes (code, kind, ref_id, label, owner_id, dynamic, created_at) VALUES (?,?,?,?,?,0,?)', [new_code_value(), $kind, $id, $b['name'], $u['id'], now()]);
    }
    out(['id' => $id]);
}
function building_detail() {
    $u = auth(); $uid = (int)$u['id'];
    $b = one('SELECT * FROM buildings WHERE id = ?', [(int)num_in('id')]);
    if (!$b) fail('找不到這棟建築', 404);
    $t = now(); $floors = [];
    for ($f = (int)$b['floors_above']; $f >= -(int)$b['floors_below']; $f--) { if ($f !== 0) $floors[$f] = ['floor' => $f, 'label' => floor_label($f), 'people' => [], 'merchants' => [], 'sos' => []]; }
    $unknown = ['people' => [], 'sos' => []];
    if ($u['is_visible']) {
        foreach (all('SELECT u.id, u.nickname, u.bubble_text, u.mode, u.cur_floor, u.floor_src FROM users u JOIN positions p ON p.user_id = u.id WHERE u.cur_building = ? AND p.updated_at >= ? AND u.is_visible = 1', [$b['id'], $t - ONLINE_SEC]) as $p) {
            if ((int)$p['id'] !== $uid && is_blocked_between($uid, (int)$p['id'])) continue;
            $row = ['id' => (int)$p['id'], 'nickname' => $p['nickname'], 'text' => $p['bubble_text'], 'mode' => $p['mode'], 'src' => $p['floor_src'], 'me' => (int)$p['id'] === $uid];
            if ($p['cur_floor'] !== null && isset($floors[(int)$p['cur_floor']])) $floors[(int)$p['cur_floor']]['people'][] = $row; else $unknown['people'][] = $row;
        }
    }
    foreach (all('SELECT id, name, intro, floor FROM merchants WHERE building_id = ?', [$b['id']]) as $m) {
        $row = ['id' => (int)$m['id'], 'name' => $m['name'], 'intro' => $m['intro']];
        if ($m['floor'] !== null && isset($floors[(int)$m['floor']])) $floors[(int)$m['floor']]['merchants'][] = $row;
    }
    foreach (all("SELECT s.*, u.nickname FROM sos s JOIN users u ON u.id = s.user_id WHERE s.building_id = ? AND s.status = 'active'", [$b['id']]) as $s) {
        if (is_blocked_between($uid, (int)$s['user_id'])) continue;
        $row = sos_view($s, null, null, $uid);
        if ($s['floor'] !== null && isset($floors[(int)$s['floor']])) $floors[(int)$s['floor']]['sos'][] = $row; else $unknown['sos'][] = $row;
    }
    out(building_view($b) + ['mine' => (int)$b['owner_id'] === $uid, 'floors' => array_values($floors), 'unknown_floor' => $unknown,
        'codes' => (int)$b['owner_id'] === $uid ? array_map(fn($c) => ['code' => (int)$c['code'], 'kind' => $c['kind'], 'floor' => $c['floor'] === null ? null : (int)$c['floor'], 'label' => $c['label']], all('SELECT * FROM codes WHERE ref_id = ? AND kind IN (\'floor\', \'building\', \'house\') ORDER BY floor DESC', [$b['id']])) : []]);
}
/** 設定目前所在樓層：code = 掃描樓層碼（最準）、manual = 手動選擇 */
function floor_set() {
    $u = auth(); $uid = (int)$u['id'];
    $bid = num_in('building_id', 0, null, false);
    if ($bid === null || (int)$bid === 0) { q('UPDATE users SET cur_building = NULL, cur_floor = NULL, floor_src = NULL, floor_at = NULL WHERE id = ?', [$uid]); out(['building_id' => null]); }
    $b = one('SELECT * FROM buildings WHERE id = ?', [(int)$bid]);
    if (!$b) fail('找不到這棟建築', 404);
    $f = (int)num_in('floor', -20, 200);
    if ($f === 0 || $f > (int)$b['floors_above'] || $f < -(int)$b['floors_below']) fail('樓層超出範圍');
    $src = (body()['src'] ?? '') === 'code' ? 'code' : 'manual';
    q('UPDATE users SET cur_building = ?, cur_floor = ?, floor_src = ?, floor_at = ? WHERE id = ?', [$b['id'], $f, $src, now(), $uid]);
    // 以掃碼當下的 GPS 高度自我校正建築地面高度（加權平均）
    $alt = num_in('alt', -500, 9000, false); $altAcc = num_in('alt_acc', 0, 1000, false);
    if ($src === 'code' && $alt !== null && $altAcc !== null && $altAcc <= 15) {
        $ground = $alt - ($f > 0 ? ($f - 1) : $f) * (float)$b['floor_h'];
        $n = min(50, (int)$b['ground_n']);
        $g = $b['ground_alt'] === null ? $ground : ((float)$b['ground_alt'] * $n + $ground) / ($n + 1);
        q('UPDATE buildings SET ground_alt = ?, ground_n = ? WHERE id = ?', [$g, $n + 1, $b['id']]);
    }
    out(['building_id' => (int)$b['id'], 'floor' => $f, 'label' => floor_label($f), 'src' => $src, 'name' => $b['name']]);
}
/** sync 時更新樓層狀態：離開建築就清除；沒有掃碼 / 手動時用 GPS 高度推估 */
function update_floor_state(array &$u, float $lat, float $lon, float $acc, ?float $alt, ?float $altAcc): void {
    $uid = (int)$u['id'];
    if ($u['cur_building'] !== null) {
        $b = one('SELECT * FROM buildings WHERE id = ?', [(int)$u['cur_building']]);
        $out = !$b || haversine($lat, $lon, (float)$b['lat'], (float)$b['lon']) > (float)$b['radius_m'] + max(25.0, min($acc, 60.0)) * 1.5;
        if ($out) { q('UPDATE users SET cur_building = NULL, cur_floor = NULL, floor_src = NULL, floor_at = NULL WHERE id = ?', [$uid]); $u['cur_building'] = $u['cur_floor'] = $u['floor_src'] = null; }
        elseif ($u['floor_src'] === 'gps' && $alt !== null && $altAcc !== null && $altAcc <= 8 && $b['ground_alt'] !== null) {
            $f = gps_floor($b, $alt);
            if ($f !== (int)$u['cur_floor']) { q('UPDATE users SET cur_floor = ?, floor_at = ? WHERE id = ?', [$f, now(), $uid]); $u['cur_floor'] = $f; }
        }
        return;
    }
    // 尚未在任何建築中：找最近且位於範圍內的建築
    [$a1, $a2, $o1, $o2] = bbox($lat, $lon, 300);
    $best = null; $bd = INF;
    foreach (all('SELECT * FROM buildings WHERE lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?', [$a1, $a2, $o1, $o2]) as $b) {
        $d = haversine($lat, $lon, (float)$b['lat'], (float)$b['lon']);
        if ($d <= (float)$b['radius_m'] + min($acc, 20.0) && $d < $bd) { $bd = $d; $best = $b; }
    }
    if ($best && $best['ground_alt'] !== null && $alt !== null && $altAcc !== null && $altAcc <= 8) {
        $f = gps_floor($best, $alt);
        q('UPDATE users SET cur_building = ?, cur_floor = ?, floor_src = ?, floor_at = ? WHERE id = ?', [$best['id'], $f, 'gps', now(), $uid]);
        $u['cur_building'] = $best['id']; $u['cur_floor'] = $f; $u['floor_src'] = 'gps';
    } elseif ($best) {
        q('UPDATE users SET cur_building = ?, cur_floor = NULL, floor_src = NULL, floor_at = ? WHERE id = ?', [$best['id'], now(), $uid]);
        $u['cur_building'] = $best['id']; $u['cur_floor'] = null; $u['floor_src'] = null;
    }
}
function gps_floor(array $b, float $alt): int {
    $rel = ($alt - (float)$b['ground_alt']) / (float)$b['floor_h'];
    $f = (int)round($rel); $f = $f >= 0 ? $f + 1 : $f;          // 地面層 = 1F，地下一層 = B1（-1）
    $min = (int)$b['floors_below'] > 0 ? -(int)$b['floors_below'] : 1;
    $f = max($min, min((int)$b['floors_above'], $f));
    return $f === 0 ? 1 : $f;
}

// ================= 緊急求救 SOS =================
function sos_view(array $s, ?float $lat, ?float $lon, int $viewer): array {
    $acks = all('SELECT a.status, a.msg, a.created_at, u.nickname FROM sos_acks a JOIN users u ON u.id = a.rescuer_id WHERE a.sos_id = ? ORDER BY a.id DESC LIMIT 10', [$s['id']]);
    $b = $s['building_id'] ? one('SELECT name FROM buildings WHERE id = ?', [$s['building_id']]) : null;
    $age = now() - (int)$s['updated_at'];
    $v = ['id' => (int)$s['id'], 'user_id' => (int)$s['user_id'], 'nickname' => $s['nickname'] ?? '', 'status' => $s['status'], 'stale' => $age > 180,
        'lat' => (float)$s['lat'], 'lon' => (float)$s['lon'], 'acc' => (float)$s['acc'], 'alt' => $s['alt'] === null ? null : (float)$s['alt'],
        'building' => $b['name'] ?? null, 'building_id' => $s['building_id'] === null ? null : (int)$s['building_id'], 'floor' => $s['floor'] === null ? null : (int)$s['floor'], 'floor_label' => floor_label($s['floor'] === null ? null : (int)$s['floor']), 'floor_src' => $s['floor_src'],
        'battery' => $s['battery'] === null ? null : (int)$s['battery'], 'people' => (int)$s['people'], 'injured' => (int)$s['injured'], 'trapped' => (int)$s['trapped'], 'note' => $s['note'],
        'created_at' => (int)$s['created_at'], 'updated_at' => (int)$s['updated_at'], 'age' => $age,
        'acks' => array_map(fn($a) => ['status' => $a['status'], 'msg' => $a['msg'], 'at' => (int)$a['created_at'], 'name' => $a['nickname']], $acks),
        'mine' => (int)$s['user_id'] === $viewer];
    if ($lat !== null) { $v['dist'] = round(haversine($lat, $lon, (float)$s['lat'], (float)$s['lon']), 1); $v['bearing'] = round(bearing($lat, $lon, (float)$s['lat'], (float)$s['lon']), 1); }
    return $v;
}
function sos_fields(array $u): array {
    $b = body();
    return [
        num_in('lat', -90, 90), num_in('lon', -180, 180), num_in('acc', 0, 100000, false) ?? 30,
        num_in('alt', -500, 9000, false), num_in('alt_acc', 0, 1000, false),
        $u['cur_building'] ?? null, isset($u['cur_floor']) ? (int)$u['cur_floor'] : null, $u['floor_src'] ?? null,
        isset($b['battery']) && is_numeric($b['battery']) ? max(0, min(100, (int)$b['battery'])) : null,
        max(1, min(50, (int)($b['people'] ?? 1))), !empty($b['injured']) ? 1 : 0, !empty($b['trapped']) ? 1 : 0,
        mb_substr(trim((string)($b['note'] ?? '')), 0, 200),
    ];
}
/** 發出 / 更新求救：不受隱身與屏蔽區限制（使用者主動求救） */
function sos_start() {
    $u = auth(); $uid = (int)$u['id']; $t = now();
    $f = sos_fields($u);
    $s = one("SELECT * FROM sos WHERE user_id = ? AND status = 'active'", [$uid]);
    if ($s) q('UPDATE sos SET lat=?, lon=?, acc=?, alt=?, alt_acc=?, building_id=?, floor=?, floor_src=?, battery=?, people=?, injured=?, trapped=?, note=?, updated_at=? WHERE id=?', array_merge($f, [$t, $s['id']]));
    else { q('INSERT INTO sos (lat, lon, acc, alt, alt_acc, building_id, floor, floor_src, battery, people, injured, trapped, note, user_id, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)', array_merge($f, [$uid, $t, $t])); }
    $s = one("SELECT s.*, u.nickname FROM sos s JOIN users u ON u.id = s.user_id WHERE s.user_id = ? AND s.status = 'active'", [$uid]);
    $near = (int)one('SELECT COUNT(*) c FROM positions WHERE updated_at >= ? AND user_id <> ?', [$t - ONLINE_SEC, $uid])['c'];
    push_notify(['t' => 'sos', 'uid' => $uid, 'lat' => (float)$s['lat'], 'lon' => (float)$s['lon']]);
    out(sos_view($s, null, null, $uid) + ['online_users' => $near]);
}
function sos_cancel() {
    $u = auth();
    $st = (body()['resolved'] ?? false) ? 'resolved' : 'cancelled';
    q("UPDATE sos SET status = ?, updated_at = ? WHERE user_id = ? AND status = 'active'", [$st, now(), $u['id']]);
    out(true);
}
function sos_mine() {
    $u = auth();
    $s = one("SELECT s.*, u.nickname FROM sos s JOIN users u ON u.id = s.user_id WHERE s.user_id = ? AND s.status = 'active'", [$u['id']]);
    out($s ? sos_view($s, null, null, (int)$u['id']) : null);
}
function sos_list() {
    $u = auth(); $uid = (int)$u['id'];
    $lat = num_in('lat', -90, 90); $lon = num_in('lon', -180, 180);
    out(sos_nearby($uid, $lat, $lon, true));
}
function sos_nearby(int $uid, float $lat, float $lon, bool $includeStale): array {
    [$a1, $a2, $o1, $o2] = bbox($lat, $lon, SOS_RADIUS_M);
    $rows = all("SELECT s.*, u.nickname FROM sos s JOIN users u ON u.id = s.user_id WHERE s.status = 'active' AND s.lat BETWEEN ? AND ? AND s.lon BETWEEN ? AND ? AND s.updated_at >= ?",
        [$a1, $a2, $o1, $o2, now() - ($includeStale ? 86400 : 1800)]);
    $res = [];
    $blk = blocked_set($uid);
    foreach ($rows as $s) { if ((int)$s['user_id'] !== $uid && isset($blk[(int)$s['user_id']])) continue; $res[] = sos_view($s, $lat, $lon, $uid); }
    usort($res, fn($a, $b) => $a['dist'] <=> $b['dist']);
    return $res;
}
function sos_ack() {
    $u = auth();
    $s = one("SELECT * FROM sos WHERE id = ? AND status = 'active'", [(int)num_in('sos_id')]);
    if (!$s) fail('這則求救已結束或不存在');
    if ((int)$s['user_id'] === (int)$u['id']) fail('不能回應自己的求救');
    $st = in_array(body()['status'] ?? '', ['received', 'enroute', 'arrived', 'called119'], true) ? body()['status'] : 'received';
    q('INSERT INTO sos_acks (sos_id, rescuer_id, status, msg, created_at) VALUES (?,?,?,?,?)', [$s['id'], $u['id'], $st, str_in('msg', 200, false), now()]);
    out(true);
}
