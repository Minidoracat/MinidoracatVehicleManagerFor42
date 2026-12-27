[h1]Minidoracat Vehicle Manager for B42 42.23.0-0.20.7[/h1]
[i]2026-12-28[/i]

[b]English summary[/b]
[list]
[*] Fixed: when a player without the Fuel permission used a gas pump on a claimed vehicle, no fuel went in but the pump still lost fuel. They are now stopped at the start and the pump keeps its fuel.
[*] Fixed: refueling from a tanker truck without the Fuel permission made the tank level look lower than it was. It now stays correct. The tank never really lost fuel.
[*] Fixed: owners could not refuel from a gas pump or tanker truck when waiting in the action queue plus refueling took over 3 minutes.
[*] Owners, players with the Fuel permission and unclaimed vehicles refuel as before.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]沒有「加油」權限的人替綁定的車用加油機加油，車沒加到、加油機的油卻變少[/b]：現在一開始就會擋下並提示，加油機不會變少。車主、有「加油」權限的人、沒綁定的車照常加油。
[*] [b]沒有「加油」權限的人用油罐車加油，被擋下後看到的油罐油量變少[/b]：現在一開始就會擋下並提示，看到的數字不變。油罐裡的油本來就沒有真的少。
[*] [b]車主用加油機或油罐車加油，前面排了別的動作再加上加油超過 3 分鐘，最後加不進去[/b]：現在排隊加上加油超過 3 分鐘也加得進去。
[/list]
