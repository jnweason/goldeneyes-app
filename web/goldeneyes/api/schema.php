<?php
// 資料表結構：MySQL（正式）與 SQLite（本機測試）共用
declare(strict_types=1);

function ge_schema(string $driver): array {
    $my = $driver === 'mysql';
    $pk = $my ? 'INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY' : 'INTEGER PRIMARY KEY AUTOINCREMENT';
    $int = $my ? 'INT UNSIGNED' : 'INTEGER';
    $tail = $my ? ' ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci' : '';
    $t = [];
    $t[] = "CREATE TABLE IF NOT EXISTS users (
        id $pk,
        email VARCHAR(190) NOT NULL UNIQUE,
        pass_hash VARCHAR(255) NOT NULL,
        nickname VARCHAR(40) NOT NULL,
        birth_date DATE NOT NULL,
        bubble_text VARCHAR(60) NOT NULL DEFAULT '歡迎跟我認識！',
        mode VARCHAR(10) NOT NULL DEFAULT 'person',
        car_model VARCHAR(60) NOT NULL DEFAULT '',
        club VARCHAR(40) NOT NULL DEFAULT '',
        is_visible TINYINT NOT NULL DEFAULT 0,
        allow_dm TINYINT NOT NULL DEFAULT 0,
        is_bot TINYINT NOT NULL DEFAULT 0,
        bot_owner $int NULL,
        bot_lat DOUBLE NULL, bot_lon DOUBLE NULL, bot_phase DOUBLE NULL,
        status VARCHAR(16) NOT NULL DEFAULT 'active',
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS sessions (
        token CHAR(64) NOT NULL PRIMARY KEY,
        user_id $int NOT NULL,
        created_at $int NOT NULL,
        last_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS positions (
        user_id $int NOT NULL PRIMARY KEY,
        lat DOUBLE NOT NULL, lon DOUBLE NOT NULL,
        acc DOUBLE NOT NULL DEFAULT 10,
        speed DOUBLE NOT NULL DEFAULT 0,
        heading DOUBLE NULL,
        updated_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS privacy_zones (
        id $pk,
        user_id $int NOT NULL,
        name VARCHAR(40) NOT NULL,
        lat DOUBLE NOT NULL, lon DOUBLE NOT NULL,
        radius_m $int NOT NULL,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS blocks (
        blocker_id $int NOT NULL, blocked_id $int NOT NULL, created_at $int NOT NULL,
        PRIMARY KEY (blocker_id, blocked_id)
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS reports (
        id $pk,
        reporter_id $int NOT NULL,
        target_type VARCHAR(16) NOT NULL,
        target_id $int NOT NULL,
        reason VARCHAR(32) NOT NULL,
        detail VARCHAR(500) NOT NULL DEFAULT '',
        status VARCHAR(16) NOT NULL DEFAULT 'open',
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS merchants (
        id $pk,
        owner_id $int NOT NULL,
        name VARCHAR(80) NOT NULL,
        category VARCHAR(40) NOT NULL DEFAULT '',
        intro VARCHAR(80) NOT NULL DEFAULT '',
        lat DOUBLE NOT NULL, lon DOUBLE NOT NULL,
        radius_m $int NOT NULL DEFAULT 40,
        is_test TINYINT NOT NULL DEFAULT 1,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS reviews (
        id $pk,
        merchant_id $int NOT NULL,
        user_id $int NOT NULL,
        rating TINYINT NOT NULL,
        content VARCHAR(1000) NOT NULL,
        onsite TINYINT NOT NULL DEFAULT 0,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS conversations (
        id $pk,
        user_low $int NOT NULL, user_high $int NOT NULL, initiator $int NOT NULL,
        status VARCHAR(16) NOT NULL DEFAULT 'pending',
        created_at $int NOT NULL, updated_at $int NOT NULL,
        UNIQUE (user_low, user_high)
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS messages (
        id $pk,
        conv_id $int NOT NULL,
        sender_id $int NOT NULL,
        body VARCHAR(1000) NOT NULL,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS conv_reads (
        conv_id $int NOT NULL, user_id $int NOT NULL, last_read_id $int NOT NULL DEFAULT 0,
        PRIMARY KEY (conv_id, user_id)
    )$tail";
    // 索引（兩種資料庫語法相同）
    $t[] = "CREATE INDEX idx_pos_geo ON positions (lat, lon)";
    $t[] = "CREATE INDEX idx_pos_time ON positions (updated_at)";
    $t[] = "CREATE INDEX idx_zone_user ON privacy_zones (user_id)";
    $t[] = "CREATE INDEX idx_mer_geo ON merchants (lat, lon)";
    $t[] = "CREATE INDEX idx_rev_mer ON reviews (merchant_id, created_at)";
    $t[] = "CREATE INDEX idx_msg_conv ON messages (conv_id, id)";
    $t[] = "CREATE INDEX idx_sess_user ON sessions (user_id)";
    // ---------- v2：定位碼、大樓樓層、緊急救援 ----------
    $t[] = "CREATE TABLE IF NOT EXISTS meta (k VARCHAR(40) NOT NULL PRIMARY KEY, v VARCHAR(255) NOT NULL)$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS codes (
        code $int NOT NULL PRIMARY KEY,
        kind VARCHAR(16) NOT NULL,
        ref_id $int NOT NULL DEFAULT 0,
        floor INT NULL,
        label VARCHAR(60) NOT NULL DEFAULT '',
        owner_id $int NOT NULL,
        dynamic TINYINT NOT NULL DEFAULT 0,
        sonic_id $int NULL,
        expires_at $int NULL,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS buildings (
        id $pk,
        owner_id $int NOT NULL,
        kind VARCHAR(12) NOT NULL DEFAULT 'building',
        name VARCHAR(60) NOT NULL,
        address VARCHAR(120) NOT NULL DEFAULT '',
        lat DOUBLE NOT NULL, lon DOUBLE NOT NULL,
        radius_m $int NOT NULL DEFAULT 40,
        floors_above INT NOT NULL DEFAULT 1,
        floors_below INT NOT NULL DEFAULT 0,
        floor_h DOUBLE NOT NULL DEFAULT 3.2,
        ground_alt DOUBLE NULL,
        ground_n INT NOT NULL DEFAULT 0,
        is_test TINYINT NOT NULL DEFAULT 1,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS sos (
        id $pk,
        user_id $int NOT NULL,
        status VARCHAR(12) NOT NULL DEFAULT 'active',
        lat DOUBLE NOT NULL, lon DOUBLE NOT NULL, acc DOUBLE NOT NULL DEFAULT 30,
        alt DOUBLE NULL, alt_acc DOUBLE NULL,
        building_id $int NULL, floor INT NULL, floor_src VARCHAR(8) NULL,
        battery INT NULL, people INT NOT NULL DEFAULT 1,
        injured TINYINT NOT NULL DEFAULT 0, trapped TINYINT NOT NULL DEFAULT 0,
        note VARCHAR(200) NOT NULL DEFAULT '',
        created_at $int NOT NULL, updated_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS sos_acks (
        id $pk,
        sos_id $int NOT NULL,
        rescuer_id $int NOT NULL,
        status VARCHAR(12) NOT NULL,
        msg VARCHAR(200) NOT NULL DEFAULT '',
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS uwb_msgs (
        id $pk,
        to_id $int NOT NULL,
        from_id $int NOT NULL,
        kind VARCHAR(16) NOT NULL,
        payload TEXT NOT NULL,
        created_at $int NOT NULL
    )$tail";
    $t[] = "CREATE TABLE IF NOT EXISTS friends (
        id $pk,
        user_low $int NOT NULL,
        user_high $int NOT NULL,
        requester $int NOT NULL,
        status VARCHAR(10) NOT NULL DEFAULT 'pending',
        created_at $int NOT NULL,
        updated_at $int NOT NULL
    )$tail";
    $t[] = "CREATE UNIQUE INDEX idx_friend_pair ON friends (user_low, user_high)";
    $t[] = "CREATE INDEX idx_uwb_to ON uwb_msgs (to_id, id)";
    $t[] = "CREATE INDEX idx_codes_sonic ON codes (sonic_id)";
    $t[] = "CREATE INDEX idx_codes_owner ON codes (owner_id)";
    $t[] = "CREATE INDEX idx_bld_geo ON buildings (lat, lon)";
    $t[] = "CREATE INDEX idx_sos_geo ON sos (status, lat, lon)";
    $t[] = "CREATE INDEX idx_sosack ON sos_acks (sos_id, id)";
    return $t;
}

/** 既有資料表需新增的欄位（升級用，重複執行無妨） */
function ge_alters(): array {
    return [
        "ALTER TABLE positions ADD COLUMN alt DOUBLE NULL",
        "ALTER TABLE positions ADD COLUMN alt_acc DOUBLE NULL",
        "ALTER TABLE users ADD COLUMN cur_building INT NULL",
        "ALTER TABLE users ADD COLUMN cur_floor INT NULL",
        "ALTER TABLE users ADD COLUMN floor_src VARCHAR(8) NULL",
        "ALTER TABLE users ADD COLUMN floor_at INT NULL",
        "ALTER TABLE users ADD COLUMN rescuer TINYINT NOT NULL DEFAULT 0",
        "ALTER TABLE merchants ADD COLUMN building_id INT NULL",
        "ALTER TABLE merchants ADD COLUMN floor INT NULL",
        // v3：原生 App（UWB、藍牙、動作特徵）
        "ALTER TABLE positions ADD COLUMN platform VARCHAR(8) NULL",
        "ALTER TABLE positions ADD COLUMN uwb TINYINT NOT NULL DEFAULT 0",
        "ALTER TABLE positions ADD COLUMN ble_eid INT NULL",
        "ALTER TABLE positions ADD COLUMN motion VARCHAR(700) NULL",
        "ALTER TABLE positions ADD COLUMN motion_t BIGINT NULL",
    ];
}
