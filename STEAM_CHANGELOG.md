[h1]Minidoracat Vehicle Manager for B42 42.23.0-0.20.5[/h1]
[i]2026-12-23[/i]

[b]English summary[/b]
[list]
[*] If the server was force-closed just as it began saving vehicle positions, it stopped recording them on every later start. It now picks up again on its own at the next start.
[*] The same kind of forced close could leave owners unable to see their Notices tab, or players unable to change a car's map icon and color. Both now recover on their own the next time the game loads them.
[*] No files to move or delete. Damaged files still stop as before, so nothing gets overwritten.
[*] Affects versions 0.19.0 to 0.20.4. Games and servers that always shut down normally were never affected.
[*] Stronger server-side validation. Updating the server is recommended.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器正要存車輛位置時被強制關閉，之後每次開服都不再記錄位置[/b]：再當機一次，地圖和車隊清單可能指到車的舊位置。現在下次開服會自動接著記，不用動檔案。0.19.0 到 0.20.4 有這個問題，正常關服不會遇到。
[*] [b]正要存檔時被強制關閉，車主從此看不到車隊視窗的「紀錄」，或改不了車輛在地圖上的圖示和顏色[/b]：現在下次開啟會自動接著用，不用動檔案。0.19.0 到 0.20.4 有這個問題，正常關閉不會遇到。
[*] [b]強化伺服器端驗證[/b]：建議伺服器更新。
[/list]
