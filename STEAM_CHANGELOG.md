[h1]Minidoracat Vehicle Manager for B42 42.22.2-0.18.0[/h1]
[i]2026-12-12[/i]

[b]English summary[/b]
[list]
[*] Redesigned Vehicle Fleet window: the details side now scrolls, vehicles that need attention are highlighted in the list, and actions you cannot undo moved to the bottom.
[*] Manage sharing: pick a player, faction or everyone first, then choose permissions; existing shares can be edited or stopped.
[*] Notices can be filtered by type. Admins get Players & vehicles and Server settings pages; server-wide changes show the old and new value before applying.
[*] Claim slots and Guard slots are now tabs in one window. Update the server and clients together: on an old server, new clients cannot share or change server settings.
[*] Servers on PZ 42.23: a partly damaged vehicle ownership save no longer loads silently with those vehicles unprotected; the server log shows RECOVERY REQUIRED, as on 42.22.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]車隊視窗改版[/b]：一樣是左邊清單、右邊詳情，右邊內容太長時可以捲動，不再被截掉。
[list]
[*] 我的車：被租用名額鎖住、隔離中、等待解除綁定這類要注意的車，清單上直接標色；詳情最上面寫鎖定原因，租用名額到期鎖住的車有「查看綁定租約」；解除綁定、轉讓這類不能復原的按鈕移到最下面。
[*] 分享：按「管理分享」進分享頁，先選對象（玩家／陣營／所有人）再勾權限；送出前會寫出這次保留、新增、移除哪些權限。已經分享的對象可以直接編輯或停止分享，停止前會先確認。帳號欄底下寫明「帳號名稱要完全相同，且對方至少登入過本伺服器一次」。
[*] 紀錄：可以依類型篩選（攻擊與防破壞、租用與名額、陣營與分享）；右邊顯示那台車現在的狀況，可以「前往這台車」或在地圖上顯示。打了搜尋字時不會順便把全部通知標成已讀。
[*] 管理頁（管理員）：拆成「玩家與車輛」「伺服器設定」兩頁，越權開關固定在最上面；批次設定名額改用開關與「已加入」。改全服設定前會再確認一次，寫出原本的值與新的值；別的管理員剛改過同一項時不會蓋掉，會請你看過再試。身分驗證的衝突帳號全部列出。
[*] 操作完成改用畫面上的通知，寫出做了什麼、對哪一台車。
[/list]
[*] [b]名額視窗合成一個視窗[/b]：綁定名額與防破壞名額改成兩個分頁；錢包在最上面、每張租約寫每期金額、寬限中的租約會標色、還在確認的付款排最上面。管理員的付費名額設定，套用前在同一個視窗裡看完影響再按套用。
[*] [b]車被擋下時，提示寫出車主是誰、缺哪一項權限[/b]；綁定確認框寫出車款。
[*] [b]地圖標記外觀視窗[/b]改成不透明，按鈕順序改為「恢復預設｜取消、套用」，並註明只影響你自己的地圖。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器跑 PZ 42.23 時，車輛綁定的存檔有一部分壞掉（例如存檔途中當機）可能照常開服，那部分的車沒了保護也沒有任何提示[/b]：現在 42.22 與 42.23 一樣，會在伺服器紀錄印出「RECOVERY REQUIRED」、停止所有權變更，請照 README「還原備份時」從同一份備份還原。
[/list]
