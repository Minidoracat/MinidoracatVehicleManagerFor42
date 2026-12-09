[h1]Minidoracat Vehicle Manager for B42 42.22.2-0.17.3[/h1]
[i]2026-12-09[/i]

[b]English summary[/b]
[list]
[*] Multiplayer: after the owner or a shared player does something on a guarded car, other damage that hasn't been repaired yet is still repaired.
[*] Only the parts they actually changed (repaired, installed, removed, AutoDrive devices swapped) keep their new state.
[*] Other mods can now tell damage guard to keep wear they apply on purpose, such as Tesla battery wear, without affecting other repairs.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]防破壞中的車，車主或有分享的人在車上做過事之後，車上其他還沒補回的損傷就不補了[/b]（多人伺服器）：現在只有真正被改到的零件以新的狀態為準，其他零件照樣補回。開門、插鑰匙、開車內燈這類不動零件的操作，不再影響補回。
[list]
[*] 修理、拆裝零件、換 AutoDrive 裝置之後，改到的那個零件照新的狀態保留，不會被補回原樣。
[/list]
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]給其他 MOD 的防破壞介面[/b]：其他 MOD 自己扣了某個零件的耐久（例：特斯拉的電池用電磨損），可以通知本 MOD 只調整那個零件，防破壞不會把這筆補回去，也不影響其他零件的補回。
[/list]
