[h1]Minidoracat Vehicle Manager for B42 42.22.2-0.19.0[/h1]
[i]2026-12-15[/i]

[b]English summary[/b]
[list]
[*] This version requires PZ 42.23.0; stay on the previous version for older game builds.
[*] Positions, owner notices, map marker looks and paid slot settings now live in the 42.23 mod storage folder; old data is read and continued.
[*] Server owners: stop and back up before upgrading. If you already ran the old mod on 42.23, follow "Upgrading to 42.23" in the guide.
[*] Admins can recover vehicle claims without logging into the game, using host tools linked in the guide.
[*] If some claims cannot load at startup, saving skips them and ownership changes pause; keep players out until checked.
[*] Owners can unlock with the virtual key from outside when the key is left in the ignition.
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]管理員不用登入遊戲就能處理車籍復原[/b]：停服後可用主機工具還原整套備份、確認資料完整，或明確接受損失。工具只建立副本，不會替換原世界。下載方式見完整說明的「管理員工具」。
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]改用 PZ 42.23.0[/b]：本版起需要 PZ 42.23.0 以上，舊版遊戲請留在上一版。車輛位置紀錄、車主通知、地圖標記外觀和兩份付費名額設定改存到 42.23 的 MOD 專用資料夾，舊資料夾的資料會先讀進來接續。付費綁定和防破壞名額設定視窗會顯示新的寫入位置。
[*] [b]服主升版前請先停服備份[/b]：備份世界和新舊兩個資料夾，核對並搬好兩份付費名額設定；外部查車工具也要改讀新位置。42.23 上已經跑過舊版本 MOD 的伺服器，照完整說明「管理員工具」裡「升到 42.23」的步驟先核對兩個資料夾再開服。
[*] 配合 42.23 的車輛零件維修動作調整，沿用原本的維修權限。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]開服時暫時讀不到部分車籍，關服存檔可能把原資料蓋成空白[/b]：現在存檔會略過讀不到的部分，並暫停所有權變更。請先不要讓玩家進場，排除讀取問題後再核對車籍。
[*] 鑰匙留在點火孔、身上沒帶鑰匙時，車主和有開門權限的玩家現在也能在車外右鍵選「解鎖（虛擬鑰匙）」。
[*] 開服後立刻移車也會先找回其他車的最後位置；寫檔中斷後，會先確認資料完整再接續。讀不到車主通知或地圖偏好時，不再用空白資料覆蓋。
[/list]
