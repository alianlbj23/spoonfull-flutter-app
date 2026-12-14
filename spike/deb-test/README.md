# 安裝方式實驗 (拋棄式,不合併到 main)

目的:確認「瀏覽器從 GitHub 下載 `.deb` → 點兩下」在 Jetson / Pi 5 / Ubuntu 上實際會發生什麼事,
用來決定正式安裝檔的格式。

下載:Releases 裡的 pre-release `deb-test` → `spoonfull-deb-test_0.0.2_all.deb` (arm64 / x64 同一個檔)。

## 每台機器回報

1. 點兩下後開了什麼程式?(沒反應 / 文字編輯器 / 壓縮檔管理員 → 截圖)
2. 有沒有問密碼?圖形視窗還是終端機?
3. 裝完有沒有自己跳出報告視窗?
4. 桌面有沒有圖示?能直接點開,還是要右鍵「允許執行」?
5. 應用程式選單裡有沒有「Spoonfull 安裝測試」?
6. 貼上 `~/spoonfull-deb-test-report.txt` 的內容。

點兩下裝不起來:先記下右鍵「開啟方式」有哪些選項,再用
`sudo apt install ./spoonfull-deb-test_0.0.2_all.deb` 裝,報告一樣會產生。

移除:`sudo apt remove --purge spoonfull-deb-test` (桌面圖示與紀錄檔一起刪)。
