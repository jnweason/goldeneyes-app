<?php
// 黃金瞳 GoldenEyes 測試版 — 一次性安裝精靈
// 完成後會自動鎖定；建議安裝完成後用 FTP 刪除本檔案。
declare(strict_types=1);
require __DIR__ . '/api/schema.php';

$cfgFile = __DIR__ . '/api/config.php';
$done = is_file($cfgFile);
$msg = ''; $ok = false;

if (!$done && ($_SERVER['REQUEST_METHOD'] ?? '') === 'POST') {
    $host = trim($_POST['host'] ?? 'localhost') ?: 'localhost';
    $name = trim($_POST['name'] ?? '');
    $user = trim($_POST['user'] ?? '');
    $pass = (string)($_POST['pass'] ?? '');
    try {
        if ($name === '' || $user === '') throw new RuntimeException('請填寫資料庫名稱與使用者名稱。');
        $dsn = 'mysql:host=' . $host . ';dbname=' . $name . ';charset=utf8mb4';
        $pdo = new PDO($dsn, $user, $pass, [PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION]);
        foreach (ge_schema('mysql') as $sql) {
            try { $pdo->exec($sql); }
            catch (PDOException $e) { if (stripos($e->getMessage(), 'Duplicate key name') === false) throw $e; }
        }
        $php = "<?php\n// 由 install.php 自動產生，請勿公開\nreturn " . var_export(['dsn' => $dsn, 'user' => $user, 'pass' => $pass], true) . ";\n";
        if (file_put_contents($cfgFile, $php, LOCK_EX) === false) throw new RuntimeException('無法寫入 api/config.php，請確認 api 資料夾權限為 755。');
        @chmod($cfgFile, 0640);
        $ok = true; $done = true;
    } catch (Throwable $e) {
        $msg = $e instanceof PDOException ? '資料庫連線或建表失敗：' . $e->getMessage() : $e->getMessage();
    }
}
$phpOk = version_compare(PHP_VERSION, '8.0.0', '>=');
$pdoOk = extension_loaded('pdo_mysql');
$https = (!empty($_SERVER['HTTPS']) && $_SERVER['HTTPS'] !== 'off') || (($_SERVER['HTTP_X_FORWARDED_PROTO'] ?? '') === 'https');
$h = fn($s) => htmlspecialchars((string)$s, ENT_QUOTES, 'UTF-8');
?><!DOCTYPE html>
<html lang="zh-Hant"><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>黃金瞳 安裝精靈</title>
<style>
body{margin:0;background:#faf7f0;color:#1d1a14;font:16px/1.6 "Noto Sans TC","Microsoft JhengHei",system-ui,sans-serif}
main{max-width:560px;margin:0 auto;padding:28px 18px}
h1{font-size:28px;margin:0 0 4px}h1 b{color:#8a6508}
.card{background:#fff;border:1px solid #e6dfcf;border-radius:16px;padding:18px;margin:16px 0}
label{display:block;font-weight:700;margin:12px 0 4px}
input{width:100%;box-sizing:border-box;font:16px inherit;padding:10px 12px;border:1px solid #d8cfbb;border-radius:10px}
button,.btn{display:inline-block;margin-top:16px;background:#c9971c;color:#1d1a14;border:0;border-radius:999px;padding:12px 22px;font:700 16px inherit;text-decoration:none;cursor:pointer}
.ok{color:#1b7a3a}.bad{color:#b3261e}.err{background:#fdecea;color:#b3261e;padding:10px 12px;border-radius:10px}
small{color:#6b6457}
li{margin:4px 0}
</style></head><body><main>
<h1><b>黃金瞳</b> 安裝精靈</h1>
<small>測試版 0.9.0　·　只需執行一次</small>

<div class="card">
  <b>環境檢查</b>
  <ul>
    <li class="<?= $phpOk ? 'ok' : 'bad' ?>">PHP 版本 <?= $h(PHP_VERSION) ?>（需要 8.0 以上）<?= $phpOk ? '　✓' : '　✗ 請到主機控制台切換 PHP 版本' ?></li>
    <li class="<?= $pdoOk ? 'ok' : 'bad' ?>">MySQL 連線模組 pdo_mysql <?= $pdoOk ? '✓' : '✗' ?></li>
    <li class="<?= $https ? 'ok' : 'bad' ?>">HTTPS 安全連線 <?= $https ? '✓' : '✗ 手機相機與 GPS 必須使用 https:// 開頭的網址' ?></li>
  </ul>
</div>

<?php if ($ok): ?>
  <div class="card">
    <h2 class="ok" style="margin:0">安裝完成 ✓</h2>
    <p>資料表已建立，設定已儲存。</p>
    <p><b>請立刻用 FTP 刪除伺服器上的 install.php</b>（本頁已自動鎖定，但刪除最安全）。</p>
    <a class="btn" href="./">開啟黃金瞳 App</a>
  </div>
<?php elseif ($done): ?>
  <div class="card">
    <b>系統已安裝。</b>
    <p>為了安全，安裝精靈已鎖定。若需要重新安裝，請先用 FTP 刪除 <code>api/config.php</code>。</p>
    <a class="btn" href="./">開啟黃金瞳 App</a>
  </div>
<?php else: ?>
  <form class="card" method="post" autocomplete="off">
    <b>MySQL 資料庫設定</b>
    <small><br>資料可在主機控制台「MySQL Databases」頁面找到。密碼只會存放在伺服器的 api/config.php，不會傳到其他地方。</small>
    <?php if ($msg): ?><p class="err"><?= $h($msg) ?></p><?php endif; ?>
    <label for="host">資料庫主機</label>
    <input id="host" name="host" value="<?= $h($_POST['host'] ?? 'localhost') ?>">
    <label for="name">資料庫名稱</label>
    <input id="name" name="name" value="<?= $h($_POST['name'] ?? '') ?>" placeholder="例如 xxxxx_GoldenEyes" required>
    <label for="user">資料庫使用者名稱</label>
    <input id="user" name="user" value="<?= $h($_POST['user'] ?? '') ?>" placeholder="例如 xxxxx_geuser" required>
    <label for="pass">資料庫密碼</label>
    <input id="pass" name="pass" type="password">
    <button type="submit">建立資料表並完成安裝</button>
  </form>
<?php endif; ?>
</main></body></html>
