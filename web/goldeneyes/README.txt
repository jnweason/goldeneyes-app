黃金瞳 GoldenEyes 測試版 1.0.0
================================
這個資料夾就是要上傳到網站空間的全部檔案。

1. 雙擊上一層資料夾的「一鍵部署_黃金瞳.bat」，或用 FileZilla 把整個「goldeneyes」資料夾上傳（詳見手冊第 2 章）。已安裝過的網站重新上傳即可更新，資料庫會自動升級。
2. 用手機或電腦開啟 https://你的網域/goldeneyes/install.php ，輸入 MySQL 資料，按「建立資料表並完成安裝」。
3. 安裝成功後，用 FileZilla 刪除伺服器上的 install.php。
4. 用手機開啟 https://你的網域/goldeneyes/ 開始測試，可「加入主畫面」當 App 使用。

需求：PHP 8.0 以上、MySQL 5.7 / MariaDB 10.3 以上、HTTPS。
