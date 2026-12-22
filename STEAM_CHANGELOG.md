[h1]Minidoracat Vehicle Manager for B42 42.23.0-0.20.3[/h1]
[i]2026-12-23[/i]

[b]English summary[/b]
[list]
[*] Claimed car positions no longer stop being recorded after wiping the world under the same server name, or after loading the wrong save and switching back.
[*] Each world now keeps its own positions, so the map and fleet list can find the last position again after a server crash.
[*] Nothing has to be moved when updating. Owners and sharing permissions stay the same.
[*] Server owners: external tools that read vehicle positions must switch to the new file for each world. See the README on GitHub.
[/list]

[h3]🔄 變更[/h3]
[list]
[*] [b]外部查車工具要改讀新的位置檔[/b]：每個世界各有自己的一份，舊的那份會留著但不再更新。只在遊戲裡使用的玩家不用做任何事。檔名見 GitHub 的 README「資料存在哪裡」。
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]清世界後沿用同一個伺服器名稱，或開錯存檔再換回來，車輛位置會停止記錄[/b]：之後伺服器當機，地圖和車隊清單可能指到車的舊位置。現在每個世界各存一份位置，互不影響，換回原本的世界也會接著記。升級不用搬檔，車主和分享權限不受影響。
[/list]
