[h1]Minidoracat Vehicle Manager for B42 42.22.2-0.17.1[/h1]
[i]2026-12-04[/i]

[b]English summary[/b]
[list]
[*] With Minidoracat Server Patch (42.22.2-0.6.1 or later), claimed KI5 vehicles now get the accessories KI5 adds on first load (sun visor, mudflaps, spare tire...), even when another player or a far-away owner loads the car first.
[*] Before, that accessory was blocked and never given, and whoever saw the car got a denial message. Nothing already on the car was removed.
[*] Accessories missed before are not given again. The slot is just empty: the owner or anyone with a Repair share can install one as usual.
[*] KI5 replacing old parts with new versions also works; the new part's condition is set by KI5.
[*] Without Server Patch nothing changes: only the owner or someone with a Repair share standing next to the car gets them.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]綁定的 KI5 車少拿到隨車附送的配件[/b]（伺服器要裝 Minidoracat Server Patch 42.22.2-0.6.1 起）：KI5 的車第一次載入時會隨機附送配件（例如遮陽板、擋泥板、備胎），這次附送有時會被擋下，那件配件就不會出現，之後也不會再送。現在會照常附送。從第一版就有。
[list]
[*] 會被擋下的情況：第一個載入這台車的人沒有「安裝與修理零件」權限（例如路過的其他玩家），或是有權限的人（包括車主）在約 10 格外。看到車的人還會跳出拒絕提示，現在不會了。
[*] 車上原本的零件不受影響，沒有東西被拿走。
[*] KI5 自動把舊版零件換成新版時也換得上，換上的件車況由 KI5 重新給（和沒綁定的車相同）。
[*] 之前沒拿到的配件不會補送。那個槽只是空著，車主或分享了「安裝與修理零件」的人拿到配件，照一般方式就能裝上。這些配件本來就常常沒附，槽空著不一定是這個問題造成的。
[*] 沒裝 Server Patch 的伺服器照舊：只有車主或分享了「安裝與修理零件」的人在車旁時才拿得到。
[/list]
[/list]
