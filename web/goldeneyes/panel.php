<?php
// 黃金瞳：App 面板套件（v1.5.4）
// 把 index.html 與 style.css、gecode.js、sonic.js、app.js 合併成「單一檔案」給原生 App 下載保存。
// App 之後開面板直接讀手機裡的這份檔案（不必等網路），只有資料才連伺服器；網站更新時 App 會自動重新下載。
declare(strict_types=1);
$dir = __DIR__;
$ver = '0';
if (preg_match("/const GE_VERSION = '([^']+)'/", (string)@file_get_contents("$dir/api/lib.php"), $m)) $ver = $m[1];
$html = (string)file_get_contents("$dir/index.html");
$html = preg_replace_callback('#<link rel="stylesheet" href="([a-z0-9_\-]+\.css)(\?[^"]*)?">#i', function ($m) use ($dir) {
    $css = @file_get_contents($dir . '/' . $m[1]);
    return $css === false ? $m[0] : "<style>\n" . str_ireplace('</style', '<\/style', $css) . "\n</style>";
}, $html);
$html = preg_replace_callback('#<script src="([a-z0-9_\-]+\.js)(\?[^"]*)?"></script>#i', function ($m) use ($dir) {
    $js = @file_get_contents($dir . '/' . $m[1]);
    return $js === false ? $m[0] : "<script>\n" . str_ireplace('</script', '<\/script', $js) . "\n</script>";
}, $html);
header('Content-Type: text/html; charset=utf-8');
header('Cache-Control: no-store');
header('X-GE-Version: ' . $ver);
header('Access-Control-Expose-Headers: X-GE-Version');
echo $html;
