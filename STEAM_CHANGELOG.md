[h1]Minidoracat Vehicle Manager for B42 42.23.0-0.20.1[/h1]
[i]2026-12-16[/i]

[b]English summary[/b]
[list]
[*] Vehicle Manager now skips MVCK claims with unrecognizable vehicle IDs instead of assigning them to the wrong car.
[*] Existing pending claims stay with the original owner and keep their original expiry dates.
[*] Before removing MVCK, server admins should check the vehicles and owners for any skipped or pending claims.
[/list]

[h3]🔧 修正[/h3]
[list]
[*] [b]從 MVCK 匯入時，認不出舊車號就不再自動綁車[/b]：新匯入會略過這些車。已在待轉清單的仍留在原車主名下，期限不變。若有略過或待轉的車，請管理員先核對車主再移除 MVCK。
[/list]
