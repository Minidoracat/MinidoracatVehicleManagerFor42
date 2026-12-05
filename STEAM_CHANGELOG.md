[h1]Minidoracat Vehicle Manager for B42 42.22.2-0.17.2[/h1]
[i]2026-12-05[/i]

[b]English summary[/b]
[list]
[*] PZ 42.23 servers no longer get stuck in read-only claims ("RECOVERY REQUIRED") after a restart. Install this before upgrading to 42.23.
[*] An Autotsar tow truck carrying a claimed vehicle must unload it before loading another, even for the owner.
[*] While it carries a claimed vehicle, its tow parts can't be changed and it can't be removed whole, even by owners or admins.
[*] With Vehicle Repair Overhaul, salvaging a trailer that carries a vehicle asks you to unload it first.
[*] With Pack & Throw, vehicles are less often mistaken as carrying cargo after a restart. If one still is, unpack and unload the original trailer.
[*] With Pack & Throw, server-side checks are strengthened: a packed trailer carrying a claimed vehicle keeps its claim until that vehicle is unloaded.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]伺服器升到 PZ 42.23 後一開服，車輛綁定就只能看、不能改[/b]：這版在 42.23 開服後照常能綁定、解除綁定與改分享，在 42.22 照舊。舊版在 42.23 會在伺服器紀錄印出「RECOVERY REQUIRED」，之後只能看。
[list]
[*] 42.23 新開的世界是第二次開服起才會這樣。
[*] 請在伺服器升到 42.23 之前先換上這版。用舊版在 42.23 開過服的伺服器，換上這版也不會自動恢復：照 README「還原備份時」換回升級前備份的帳本檔。
[/list]
[*] [b]Autotsar 拖吊車載著綁定的車時，要先卸下才能再裝[/b]（伺服器裝了 Tsar's Common Library）：強化了拖吊車裝車的伺服器端驗證。拖吊車上已經載著綁定的車時，車主也要先卸下才能再裝別台，畫面會提示原因。
[*] [b]Autotsar 拖吊車載著綁定的車時，拖吊車上記著那台車的零件不能動，拖吊車也不能整台移除[/b]（伺服器裝了 Tsar's Common Library）：強化了伺服器端驗證。要先把車卸下，車主和管理員也一樣。
[*] [b]裝了 Vehicle Repair Overhaul 時，整車拆解載著車的拖車會提示先卸下[/b]（Autotsar 拖吊車或 MSW 多槽拖車，載的車有沒有綁定都算）：拆掉拖車，上面的車會一起消失。拆到一半才裝上車也會停下。車主拆自己綁定、載著車的拖車，改成先提示卸下，不再提示先解除綁定。
[*] [b]和 Pack & Throw 一起裝時，載著綁定車的拖車收進膠囊、伺服器重開後，另一台車可能被當成載著車[/b]：拖車有綁定時，現在較不會再認錯；拖車沒綁定或仍被認錯時，先把原本那台拖車放出來卸車。被認錯的車不能解除綁定、回報遺失或被釋出、刪除。
[*] [b]和 Pack & Throw 一起裝時，收在膠囊裡、載著綁定車的拖車，綁定先不結束[/b]：強化了伺服器端驗證。車主太久沒上線、租用保留到期、回報遺失或管理員釋出都一樣；把拖車放出來、卸下上面的車之後照常。
[/list]
