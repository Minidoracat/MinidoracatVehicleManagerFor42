[h1]Minidoracat Vehicle Manager for B42 42.22.2-0.17.0[/h1]
[i]2026-11-30[/i]

[b]English summary[/b]
[list]
[*] With Pack & Throw (42.22.2-0.5.11 or later), a claimed vehicle sold in a capsule through the Economy Center now passes its claim to the buyer, with all shares cleared.
[*] Only the owner can list it. If the buyer has no free claim slot, the claim is released and the buyer can claim it after unpacking.
[*] A trailer still carrying claimed vehicles can't be listed; unload it first.
[*] A trailer packed into a capsule and dropped again still knows it's carrying vehicles, and a failed load no longer marks a car as carried.
[/list]

[h3]✨ 新增[/h3]
[list]
[*] [b]和 Pack & Throw 一起裝時，收進膠囊的綁定車可以連同綁定一起賣[/b]（要搭配 Pack & Throw 42.22.2-0.5.11 起）：在經濟中心賣出或拍賣得標後，綁定轉到買家名下、算買家的綁定名額，原本的分享全部清空。
[list]
[*] 只有車主能上架，被分享的人和管理員都不行。
[*] 買家能綁的車已經滿了（還在寬限期的租用名額不算），或伺服器不讓綁新車：綁定解除，買家展開後自己綁。
[*] 上面還載著已綁定車輛的拖車不能上架，要先卸下。
[*] 一時查不到買家的付費名額時先不轉，稍後再試；一直這樣請通知管理員。
[/list]
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]載著車的拖車收進膠囊再放出來後，仍記得上面載著車[/b]：之前放出來的拖車會被當成空的，還載著車就能解除綁定。從第一版就有。
[*] [b]裝車沒成功的車，不再被記成載在那台拖車上[/b]：之前沒裝上的車之後收進膠囊時，那台拖車會被當成還載著它，不能解除綁定。從第一版就有。
[/list]
