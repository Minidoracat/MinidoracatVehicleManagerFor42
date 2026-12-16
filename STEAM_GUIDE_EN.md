<!-- 指南網址：https://steamcommunity.com/sharedfiles/filedetails/?id=3817840709 -->
<!-- Steam guide source (English): the full reference for this mod; the Workshop description only summarizes. Format and sync: pz-family-docs/release.md「完整說明：Steam 指南」 -->
<!-- 標題：📖 Vehicle Manager Mod Guide: Claims, Protection & Fleet -->
<!-- 摘要：Illustrated guide to the Minidoracat Vehicle Manager mod: claiming cars and what claims protect, damage guard, sharing, the fleet window, minimap tracking, paid slots, admin tools, and moving from Mysterious Vehicle Claim Key. -->
=== 🚀 Quick start
[b]繁體中文版：[/b][url=https://steamcommunity.com/sharedfiles/filedetails/?id=3817840665]車輛管理 MOD 完整說明[/url]

The mod on Steam Workshop:
https://steamcommunity.com/sharedfiles/filedetails/?id=3813972279

Vehicle Manager lets you claim a car under your server login name so other players can no longer drive it, siphon its fuel, strip its parts or tow it away. You can share it with friends or your faction and manage your cars from a fleet window and the minimap.
[olist]
[*] [b]Server setup[/b]: enable this mod and [url=https://steamcommunity.com/sharedfiles/filedetails/?id=3789836701]Minidoracat UI Library[/url].
[list]
[*] To see your cars on the map: add [url=https://steamcommunity.com/sharedfiles/filedetails/?id=3763913359]Minidoracat MiniMap[/url]
[*] To let players buy claim slots: add [url=https://steamcommunity.com/sharedfiles/filedetails/?id=3801482125]Minidoracat Economy[/url]
[/list]
[*] [b]Claim[/b]: walk up to a side of the vehicle you can reach directly. Right-click, choose "Vehicle Manager → Claim vehicle", and confirm what the protection covers. You can't claim through a wall, fence, closed door, window frame or restricted safehouse area.
[*] [b]Manage[/b]: open the fleet window with the steering wheel icon in the family toolbar to view, rename or share your cars.
[/olist]
{{img:01-claim-menu-en.jpg}}
{{img:02-claim-confirm-en.jpg}}
=== 🧰 Claiming and protection
{{img:03-protected-en.jpg}}
[list]
[*] [b]Keep your vehicles after respawning[/b]: use your original server login name with the same capitalization.
[*] [b]How many[/b]: the server sets how many cars each player can claim.
[*] [b]Players without permission cannot[/b]:
[list]
[*] open or close doors, unlock, get in, start the engine
[*] add or siphon fuel, deflate tires
[*] install or remove parts, repair, smash windows, tow
[*] install/remove AutoDrive GPS and autopilot modules, or take the headphones or the CD out of the car radio
[/list]
[*] [b]When blocked[/b]: they see "This vehicle is claimed; you need the owner's share to use it" and the car stays as it was.
[*] [b]While another car tows it[/b]: if someone without tow permission gets in the driver's seat of the car towing yours, your car is unhitched and stays where it is, and you get a notice. The towing car isn't protected unless it's claimed too, so it can be driven away.
[*] [b]While on an Autotsar tow truck[/b] (servers with Tsar's Common Library): a tow truck carrying a claimed car must unload it before loading another; its tow parts can't be changed and the tow truck can't be removed whole, even by the owner or an admin.
[*] [b]AutoDrive summon[/b]: calling the car over with AutoDrive needs the Drive permission for it; if the share is taken back mid-summon, the car stops.
[*] [b]Who owns it[/b]: right-click next to the car and open Vehicle Manager: the first line shows the owner's account name; for cars shared with you or with everyone, the next line lists what you can do.
[*] [b]Weapons aren't blocked[/b]: to keep a parked car safe from axes and guns, see "Damage guard".
[*] [b]Doors, hood and trunk[/b]: opening, closing, locking or unlocking a door needs the permission for that door: seat doors need Ride, the trunk needs Trunk, the hood needs Repair or Salvage. Adjusting the headlight angle needs Repair.
[*] [b]No key needed[/b]: owners and players they share with can unlock, open doors (without the alarm) and start the car without a physical key, within the permissions above; starting needs Drive (servers can turn this off).
[/list]
[h3]Containers[/h3]
They follow permissions; without permission they don't show up in the inventory.
[table]
[tr][th]Container[/th][th]Permission needed[/th][/tr]
[tr][td]Trunk, truck bed, trailers, modded cargo boxes[/td][td]Trunk[/td][/tr]
[tr][td]Seats, glovebox[/td][td]Ride[/td][/tr]
[/table]
On servers that also run Project RV Interior, entering the interior room of a claimed vehicle needs the Trunk permission too.
=== 🧰 Damage guard
Claiming stops other players from driving, opening or stripping your car; damage guard is what keeps a parked car safe from axes and guns.
[h3]When it works[/h3]
[list]
[*] [b]Active[/b]: while no owner or shared player is inside and the car isn't being towed or summoned by AutoDrive, weapons (melee or guns) can't damage a claimed car.
[*] [b]Paused[/b]: while someone is inside, the car is towed or AutoDrive is summoning it; it starts again when they get out or the summon ends.
[*] [b]While driving[/b]: crashes and zombies damage the car as usual, and that damage isn't repaired.
[/list]
[h3]Repairs[/h3]
[list]
[*] [b]How often[/b]: about every 10 seconds the server repairs damage, puts back broken windows and clears the broken glass.
[*] [b]Tampered durability[/b]: durability lowered directly by a cheating client or another mod is repaired at the next check too; wear a cooperating mod applies on purpose (e.g. Tesla battery wear) is kept.
[*] [b]Not restored[/b]: fuel, battery charge and cargo; parts removed or windows smashed by the owner or someone with permission.
[/list]
[h3]Attacks and notices[/h3]
[list]
[*] [b]What an attacker sees[/b]: "This vehicle has damage guard; weapons cannot damage it"; on a car without damage guard, "This vehicle is claimed; its owner will be notified".
[*] [b]Owner notices[/b]: when someone hits your car with a weapon (melee or gunfire, anywhere on the car), you're told who, which car and whether damage guard stopped it.
[list]
[*] At most once a minute per attacker
[*] While you're offline it goes to the Notices tab of the fleet window
[*] Players you shared Salvage with don't count as attackers
[/list]
[*] [b]Which cars have it[/b]: in the fleet list, cars with damage guard show a shield and "Damage guard" on the right of their status line; vehicle details also show the damage guard status.
[/list]
[h3]Server modes[/h3]
Set by admins:
[table]
[tr][th]Mode[/th][th]Which cars have damage guard[/th][/tr]
[tr][td]All claimed vehicles (default)[/td][td]Every claimed car, for free[/td][/tr]
[tr][td]Off[/td][td]None[/td][/tr]
[tr][td]By guard slots[/td][td]Only some cars per player: 1 free guard slot by default, which admins can change for everyone or per player; with Economy on the server you can also buy or rent more, see "Paid slots (optional)"[/td][/tr]
[/table]
[h3]With guard slots[/h3]
[list]
[*] [b]Automatic[/b]: slots go to your earliest claimed cars, so changing the mode, claiming a new car or buying slots needs no setup.
[*] [b]Guard a different car[/b]: tick "Damage guard" in that car's details and the slot moves there.
[*] [b]Untick[/b]: gives the slot to the next car, and it won't come back on its own.
[*] [b]Fewer slots[/b]: cars you never ticked pause first (newest claim first), then the most recently ticked ones; you get a notice when cars pause.
[*] [b]Slots come back[/b]: those cars resume.
[/list]
=== 🧰 Sharing
{{img:06-public-share-en.jpg}}
[h3]Sharing with players or your faction[/h3]
[list]
[*] [b]Private by default[/b]: nothing is shared automatically.
[*] [b]Sharing page[/b]: press "Manage sharing" in vehicle details. The top lists who it's shared with and what each can do; below, add a share by choosing who first (a player, your faction or everyone), then ticking each permission.
[*] [b]Account name[/b]: enter the exact server login name, including capitalization. The player must have joined this server at least once.
[*] [b]Select all[/b]: the button above the switches turns them all on (including Salvage, Tow and Location) and then becomes "Select none".
[*] [b]Check before sending[/b]: the line above the button says which permissions are kept, added and removed.
[*] [b]Edit[/b]: press "Edit" on an existing share to change its permissions.
[*] [b]Stop sharing[/b]: every row has "Stop sharing"; after you confirm, they lose those permissions right away.
[*] [b]Owner only[/b]: rename, share, unclaim and transfer; these rights can't be shared.
[/list]
[h3]Share with everyone[/h3]
[list]
[*] Any player can use what you tick, limited to the permissions that can be public below.
[*] Other players see what everyone can do in the car's right-click menu.
[/list]
[table]
[tr][th]Permission[/th][th]Can be public[/th][/tr]
[tr][td]Ride, Drive, Trunk, Fuel, Repair[/td][td]Yes[/td][/tr]
[tr][td]Salvage, Tow, Location[/td][td]No, only for specific players or your faction[/td][/tr]
[/table]
{{img:07-shared-with-me-en.jpg}}
[h3]Faction renamed, disbanded or new leader[/h3]
[list]
[*] [b]Paused together[/b]: sharing with that faction pauses for all its cars at once and owners get a notice (kept in the Notices tab if they're offline).
[*] [b]What members see[/b]: which faction paused how many cars at the top of "Shared with me"; trying to use those cars tells them to ask the owner.
[*] [b]Restoring after a leader change[/b]: the owner finds the faction at the top of "My vehicles" in the fleet window, ticks the cars to restore (all ticked by default) and presses once; permissions stay the same.
[*] [b]After a rename or disband[/b]: share with the faction again.
[*] [b]Paused shares can only be stopped[/b]: on the sharing page a paused faction only has "Stop sharing"; editing can't hand it to the new leader. To keep sharing, restore it as above or share again.
[*] [b]Warning before handover[/b]: when a faction leader presses "Change Owner" in the vanilla faction window and the faction has cars shared with it, a warning first says how many cars will pause; the handover only happens after confirming.
[/list]
=== 🧰 Fleet window
{{img:04-fleet-window-en.jpg}}
[h3]Opening it[/h3]
[list]
[*] [b]Steering wheel icon[/b]: in the family toolbar; press "." to expand the toolbar when it's collapsed.
[*] [b]Hide the icon[/b]: untick "Show Vehicle Fleet button" under Options → MODS → Vehicle Manager and press Apply; then open the fleet from the right-click menu next to a car: "Vehicle Manager → Open fleet".
[*] [b]Admin override on[/b]: the icon always shows.
[/list]
[h3]Viewing and managing[/h3]
[list]
[*] [b]See[/b]: your cars, cars shared with you and where they were last seen. Cars that need attention (locked by an ended rental, quarantined, waiting to be unclaimed) are colored in the list; a locked car's details say why at the top.
[*] [b]Copy coordinates[/b]: press "Copy coordinates" next to the coordinates in vehicle details to paste them to others.
[*] [b]Actions[/b]: rename, manage sharing, transfer or unclaim. Buttons that can't be undone are at the bottom and ask first; a notice tells you what was done.
[*] [b]Choose guarded cars[/b]: when the server uses guard slots, choose which cars have damage guard in their details (see "Damage guard").
[/list]
[h3]Notices tab[/h3]
[list]
[*] [b]What it records[/b]:
[list]
[*] who hit which of your cars and whether damage guard stopped it
[*] who got in the car towing yours, which unhitched your car
[*] repairs done by damage guard
[*] cars that lost damage guard because your guard slots went down
[*] rented slots locking, unlocking, keeping or unclaiming cars
[/list]
[*] [b]Recorded while offline[/b]: when you log in with new notices you get a message, the steering wheel icon shows the unread count and the tab shows it as "Notices (count)". Opening the tab marks them read (not while a filter or search is on; use "Mark all as read").
[*] [b]Filter[/b]: by type (Attacks & guard, Rent & slots, Factions & sharing), or search events, vehicles or players.
[*] [b]See the car[/b]: pick a notice and the right side shows how that car is now, with "Go to this vehicle" and "Show on map".
[*] [b]Grouped[/b]: repeated attacks on the same car by the same player within 10 minutes become one entry with a count.
[*] [b]Kept[/b]: 30 days, up to 50, on the server; only you can see yours.
[/list]
[h3]Lost cars and the keep date[/h3]
[list]
[*] [b]Unclaim lost vehicle[/b]: for a car that was destroyed, disappeared or can't be found when you can't get to it.
[list]
[*] It's unclaimed after a waiting period (24 hours by default) and frees your slot; the car stays claimed meanwhile.
[*] If the server sees it in that time, this is cancelled.
[*] Admins aren't notified.
[/list]
[*] [b]Kept until[/b]: if the owner doesn't log in for the number of days the server sets (30 by default), their cars are unclaimed automatically.
[list]
[*] Vehicle details show the date, which moves forward every time you play.
[*] Time the server is down doesn't count.
[/list]
[/list]
=== 🧰 Minimap tracking (optional)
{{img:05-map-marker-en.jpg}}
[list]
[*] [b]Needs[/b]: Minidoracat MiniMap installed.
[*] [b]Who sees them[/b]: your cars, and shared cars you have Location for, show on the minimap and world map. Nobody else can see them.
[*] [b]Custom markers[/b]: each car can have its own map icon, color and size; these settings are stored only on your computer.
[/list]
[h3]Map Display Settings[/h3]
In MiniMap's Map Display Settings (the minimap's gear), the Vehicle Manager category has a "Claimed vehicles" layer:
[list]
[*] [b]Markers[/b]: turn them on or off separately for the minimap and the world map, and set their overall size.
[*] [b]Names[/b]: choose "Show car names on the minimap" and "Show car names on the world map" separately; if names clutter the minimap, turn them off there to keep only the icons.
[*] [b]Live preview[/b]: shows the result right away.
[*] [b]Open fleet window[/b]: the button in the same category opens the fleet window.
[*] [b]Carried over[/b]: if you had turned off minimap car names before, that choice carries over.
[*] [b]Older MiniMap[/b]: the category only has "Show car names on the minimap"; untick it to keep only the icons on the minimap, and the world map still shows names.
[/list]
=== 🧰 Paid slots (optional)
{{img:08-claim-slots-en.jpg}}
[list]
[*] [b]Needs[/b]: a dedicated multiplayer server that also runs [url=https://steamcommunity.com/sharedfiles/filedetails/?id=3801482125]Minidoracat Economy[/url].
[*] [b]What's sold[/b]: the server owner can sell extra claim slots and damage guard slots for in-game money, to buy outright or to rent; nothing is sold by default.
[*] [b]Where[/b]: "Claim slots" in the fleet window and "Guard slots" in a car's details both open the slots window; switch between the two with the tabs at the top, with your wallet above them.
[*] [b]Buy[/b]: several slots at once.
[*] [b]Rent[/b]: each rental is separate, showing its slot count, end date and price per period, and is renewed or set to auto-renew on its own; rentals in grace are highlighted and payments still being confirmed are listed first.
[*] [b]Before you pay[/b]: you see the quantity, price, your balance before and after, and how many cars you can claim (or guard) afterwards; the slots work the moment you pay.
[*] [b]Price changes[/b]: if the rent, currency or period changes, auto-renew pauses until you accept the new terms. If you haven't accepted them by the end of that rental's grace period, it isn't renewed.
[/list]
[h3]Expiry and refunds[/h3]
[list]
[*] [b]When a rented claim slot ends[/b]:
[list]
[*] A grace period starts (set by the server owner), and slots in grace can't be used for new claims.
[*] Cars over your limit are locked, newest first: neither you nor shared players can use them, and renewing or unclaiming other cars unlocks them right away.
[*] If you're still over the limit when the grace period ends, the locked cars are kept for a while (set by the server owner, 7 days by default): they stay yours, locked and protected. Renting a slot again or unclaiming other cars unlocks them; when the keep period ends, they are unclaimed.
[*] You get a notice at every step (also kept in the Notices tab), and the fleet window shows when the grace or keep period ends. While cars are locked or being kept, you also get a reminder each time you log in.
[/list]
[*] [b]When a rented guard slot ends[/b]: cars over your guard slots only lose damage guard; they stay yours.
[*] [b]Refunds[/b]: only lower how many new cars you can claim; cars you already claimed stay claimed.
[/list]
[h3]Server owner settings[/h3]
[list]
[*] [b]Two ways[/b]: admins can open "Paid claim slot settings" or "Paid guard slot settings" from the Admin tab or the slots window. Server owners can also edit the file at the write location shown in each window. Before upgrading from 42.22.2 to 42.23, stop the server, back up your data, compare both copies and move both settings files. Reading an old file does not move it. Resolve conflicts first; do not delete newer files or edit both locations.
[*] [b]What you can change[/b]: prices, currencies, limits, periods and grace hours.
[*] [b]Logged[/b]: each change needs a reason and is logged.
[*] [b]See the impact first[/b]: when you change the rent, currency or period in game, or stop rentals or auto-renew, pressing Apply first shows in the same window how many rentals will have auto-renew paused and how many players that affects (a lower rental limit isn't counted there); then apply or go back to edit.
[/list]
=== ⚙️ Admin tools
{{img:09-admin-en.jpg}}
[h3]Admin tab[/h3]
[list]
[*] [b]Two pages[/b]: "Players & vehicles" and "Server settings"; the "Admin override" switch stays at the top of both.
[*] [b]Player list[/b]: players with their claimed count and limit; click a player to expand their cars, or filter to "Needs attention" or "Rent-locked". Cars locked by an ended rental show "Locked", and their details show when the grace or keep period ends; for a car that isn't here right now (carried on a trailer), check its details for the lock.
[*] [b]Per player[/b]: adjust their basic slots, or unclaim a problem vehicle as admin (the owner is notified).
[*] [b]Delete vehicle[/b]: "Delete (admin)" in vehicle details removes a loaded car (a player is nearby) together with everything in it and any animals it carries; the claim ends, the slot frees up and the owner is notified. If the car isn't loaded, go there first. A car that isn't here right now (carried on a trailer) has no delete button: to delete it, unload it first and wait until it no longer shows "not here right now" and the delete button appears (unclaiming only frees the slot; the car stays on the trailer). You can't delete it while someone is in it or in its Project RV Interior room (including someone who logged out there; the message names them), or while it's a trailer still carrying a vehicle. Once the server sees the guest die or come back outside the room, you can delete it. Other vehicle-interior mods aren't checked, so make sure nobody is inside first. Room records left before this version, or where the server never saw the guest leave, still block. In those cases, or if the named player won't come back, and the room is surely empty: turn admin override on, remove the vehicle with the vanilla remove-vehicle option, then press "Unclaim (admin)". Every deletion is logged.
[*] [b]Player details[/b]: when they were last online.
[*] [b]Teleport to vehicle[/b]: in vehicle details, goes to the car: if it's loaded, where it was when the Admin tab last updated; otherwise where it was last seen. Needs the vanilla "teleport to coordinates" permission; without it the button is disabled.
[/list]
[h3]Server settings[/h3]
Edited right on the Admin tab's "Server settings" page; these are the same settings as the sandbox options. You confirm before applying, with the old and new values; if another admin just changed the same setting, yours isn't applied over it and you're asked to check and try again.
[list]
[*] Default slots for all players
[*] Auto-unclaim days (0 = never)
[*] Damage guard mode: Off / All claimed vehicles / By guard slots
[*] Guard slots per player; with guard slots you can also set them for one player
[/list]
[h3]Override: use any vehicle[/h3]
[list]
[*] [b]Default[/b]: admins are blocked like any other player.
[*] [b]Turn it on[/b]: "Admin override" at the top of the Admin tab lets you use someone else's car.
[*] [b]Logged[/b]: every use is logged.
[*] [b]Red frame[/b]: the steering wheel icon in the family toolbar gets a red frame while it's on.
[*] [b]Turns off automatically[/b]: when you log in again or the server restarts.
[/list]
[h3]Upgrading to 42.23 (server owners)[/h3]
This version needs PZ 42.23.0. The mod's server data moves from Zomboid/Lua/MinidoracatVehicleManager/ to Zomboid/mod_storage/minidoracatvehiclemanagerfor42/MinidoracatVehicleManager/. It reads the new location first, falls back to the old one, and only writes the new one.
[olist]
[*] [b]Stop and back up first[/b]: stop the server normally and back up the world and this server's folder in both locations (and Economy's data if installed).
[*] [b]Compare both locations[/b]: get the tools linked in the recovery section below and follow "Where data is stored" in the README to check the backup with scripts/vm_files.py. Upgrading straight from 42.22.2: any file that differs stops the check; compare them first. [b]Already ran the old mod version on 42.23[/b]: add --continued. The tool then takes the new copy only when it really continues the old one, and still stops otherwise.
[*] [b]Swap files and start[/b]: copy the tool's output into the new location first, then move this server's old folder somewhere else (in that order). Keep players out on the first start and check the log has no Position journal stopped; with Economy installed, also check both slot plans show ok. Restart once more before opening.
[/olist]
[h3]Recovering vehicle claims without logging in (dedicated servers)[/h3]
[b]If you see RECOVERY REQUIRED, keep players out.[/b] The server pauses ownership changes and skips unreadable claim files when saving. The world still saves, and vehicles whose claims did not load may be unprotected.
[olist]
[*] [b]Prepare ahead of time[/b]: stop the server regularly for full backups. Get [url=https://github.com/Minidoracat/MinidoracatVehicleManagerFor42/tree/v42.23.0-0.19.0]the tools and README for this version[/url] separately from Workshop. You need Python 3.11 or later. On Windows, double-click vm-recovery.cmd. Run baseline while the data is healthy to create an independent inventory.
[*] [b]Read the report[/b]: look for recovery.status.json and recovery.request.json next to vehicles.json. Only while locked, the server checks for requests about every 5 seconds, even with no players online. Receipt does not unlock or change claims.
[*] [b]Stop the server[/b]: stop all writes and keep the full data set and server-console.txt. Follow the README to run check in isolation, read the report and fill out the new case request. Restoring a full backup rolls back world progress. Verifying the data requires a prior inventory. Accepting loss can permanently remove claims, sharing permissions or slots.
[*] [b]Review before switching[/b]: preview changes with apply, then run confirm with the one-time code. The candidate_ready status means the copy passed two load checks, not that it replaced your world. Keep the original and switch the entire set only after approval. Never mix files from different backups.
[/olist]
[h3]Login names and existing servers[/h3]
[list]
[*] Multiplayer uses the primary player's case-sensitive server login, not a character name or Steam account. No whitelist import or new claim is needed. Vehicles, shares, slots, leases and guards stay with the login. Single-player is unchanged.
[*] Do not reassign old names. Reconnect after a name change. Vehicle Manager cannot reliably distinguish accounts recreated under the same name or cover every respawn or hosting setup. Servers that delete accounts on death still block new claims and slot purchases.
[*] Reserved names stay disabled. After verifying the account holder, an admin can select one player under Players & vehicles and confirm “Release reserved name”. This restores the existing rights for that name and logs the action.
[*] Update Economy at the same time if installed. An incompatible or unavailable Economy does not cause rental locks or claims to be removed. Rental and grace periods still run, so check expiry dates and renewals when service resumes.
[/list]
[h3]Split-screen and AllowCoop[/h3]
[list]
[*] [b]Impersonation risk[/b]: in vanilla, split-screen players type their own name and the server doesn't verify it, while vanilla safehouses and factions trust names, so other players can be impersonated.
[*] [b]Recommendation[/b]: if your server doesn't need split-screen, set AllowCoop to false in the server settings (this mod already gives split-screen players no vehicle access).
[*] [b]Project RV Interior[/b]: players using split-screen are not moved out of interior rooms by this mod (see the FAQ).
[/list]
=== ⚙️ Moving from Mysterious Vehicle Claim Key
For admins:
[olist]
[*] [b]Back up[/b]: make a full backup of the save (including the world save folder).
[*] [b]Add this mod[/b]: add it to the server (MVCK can stay for now) and start the server.
[*] [b]Import[/b]: Press "Import all claims from MVCK" in the Admin tab of the fleet window. Claims under reserved names are imported and protected without releasing the names.
[list]
[*] Vehicles with a recognizable old ID move over immediately if loaded, or when they next load or come off a trailer.
[*] The window shows how many claims were imported, bound now, still waiting or skipped. Unrecognizable IDs are skipped. Existing pending claims with those IDs still count toward the original owner's slots until the original deadline and won't bind to another vehicle.
[*] If any claims were skipped or are still pending, keep MVCK installed while you check the vehicles and their owners. Importing again won't fix an unrecognizable ID.
[/list]
[*] [b]Press it again anytime[/b]: it only picks up claims made in MVCK since, without duplicates, and never deletes MVCK data.
[*] [b]Remove MVCK[/b]: while both mods are active, vehicles claimed in MVCK can't be claimed separately in Vehicle Manager. Once you remove MVCK, it no longer protects vehicles that didn't transfer. Arrange for their original owners to claim them again.
[/olist]
[h3]How permissions move over[/h3]
MVCK public permissions become "Share with everyone":
[table]
[tr][th]MVCK allows everyone to[/th][th]Vehicle Manager permission[/th][/tr]
[tr][td]Ride[/td][td]Ride[/td][/tr]
[tr][td]Drive[/td][td]Drive[/td][/tr]
[tr][td]Open the trunk[/td][td]Trunk[/td][/tr]
[tr][td]Siphon fuel[/td][td]Fuel[/td][/tr]
[tr][td]Inflate tires[/td][td]Repair[/td][/tr]
[/table]
[list]
[*] [b]Not imported[/b]: other public permissions (taking parts, deflating, smashing windows and so on) and per-player permissions, so owners need to share again.
[*] [b]Imports that never load[/b]: pending claims expire after the number of days set in sandbox options (30 by default). Owners can also press "Unclaim vehicle" in the fleet window to free a slot. If an invalid ID from an older version prevents this, the original expiry rules still apply.
[/list]
=== ⚠️ What is protected
[list]
[*] [b]Claims cover normal player actions[/b]: weapon damage depends on "Damage guard".
[*] [b]Empty parked cars[/b]: zombies don't attack them, and other players driving into one don't damage it; while someone is inside, zombies and crashes damage the car as in vanilla.
[*] [b]Cheating clients in a seat[/b]: someone may briefly get into a seat; the server notices within about a second and acts on it. Admins choose "Log and warn" or "Remove from vehicle" in the sandbox option "Unauthorized occupant response"; either way it's written to the audit log and that player is warned.
[*] [b]Containers[/b]: whether they're listed is decided on the player's side, so a modified client may still take items from them, the same as vanilla locked cars; opening and closing the trunk door is still blocked by the server.
[*] [b]Project RV Interior rooms[/b]: the "enter" action from the vehicle is blocked, and on multiplayer servers anyone inside the room without the Trunk permission is sent back to the vehicle (or to their seat, if they entered from one); see the FAQ for the conditions. This is not a server-side guarantee: a player with a modified client may still get into the room or stay in it.
[*] [b]Attack notices[/b]: reported to the server by the attacker's own game, so a modified client can skip them and no notice appears; damage guard itself runs on the server and isn't affected.
[*] [b]Server-side[/b]: every decision is made on the server; clients only receive data they're allowed to see.
[/list]
=== ❓ FAQ
[h3]My character died. Is the car still mine?[/h3]
[list]
[*] Multiplayer claims follow your server login name, not your character. Use the same login name after respawning. If the name is reserved, ask an admin to verify it.
[/list]
[h3]Are crashes, zombies or gunfire covered?[/h3]
[list]
[*] It depends on the server's damage guard setting (see "Damage guard"). With damage guard, weapons can't damage your car while no one is inside, and damage is repaired automatically.
[*] While someone is inside (for example while driving), weapons, zombies and crashes work as in vanilla.
[*] Cars without damage guard take damage as in vanilla; you're still told who hit your car.
[/list]
[h3]I'm an admin. Why can't I open other players' cars?[/h3]
[list]
[*] By default admins are blocked like any other player.
[*] Turn on "Admin override" in the Admin tab of the fleet window; every use is logged.
[/list]
[h3]Does it work without MiniMap?[/h3]
[list]
[*] Yes. MiniMap only shows your cars on the map; claiming, protection, sharing and the fleet window all work without it.
[/list]
[h3]The server runs Vehicle Repair Overhaul. Can other players salvage or repair my car?[/h3]
[list]
[*] No. Its "Salvage Vehicle" option can't remove a car someone else has claimed.
[*] Its repairs (including engine rebuild, heater and lightbar) need the Repair permission you share; taking parts off already needs Salvage.
[*] To salvage your own claimed car, unclaim it first.
[*] A trailer still carrying a vehicle can't be salvaged; unload it first.
[/list]
[h3]The server runs Project RV Interior. Can other players enter the room inside my car?[/h3]
[list]
[*] Only if you share the Trunk permission. Players with only Ride or Drive can't enter, even while sitting in the car.
[*] If you take the share away while they're still inside: on multiplayer servers they're asked to leave within about a second and return to the vehicle (or to their seat, if they entered from one). The same happens when the vehicle is transferred to someone else or locked by a rental slot.
[*] Right after updating to this version, or after unclaiming and claiming again: the server only knows a room once someone has entered it from that vehicle.
[*] Players are only moved out when the server option AntiCheatSpeed is 3 (log only) or 4 (off). Project RV Interior moves players instantly, so with kick (the default) or ban the game's anti-cheat would punish the moved player; the mod leaves them alone in that case.
[*] Split-screen players are not moved out. Sleeping players are moved out after they wake up.
[*] Unclaimed vehicles follow Project RV Interior's own rules: anyone can enter.
[/list]
[h3]Can my friends see where my car is?[/h3]
[list]
[*] Only people you gave the Location permission. By default nobody can.
[/list]
[h3]I lost my car. What now?[/h3]
[list]
[*] Check where it was last seen in the fleet window.
[*] If it's really gone, press "Unclaim lost vehicle"; the claim is released after a waiting period so you can claim another car.
[*] For a car imported from the old mod that never moved over, press "Unclaim vehicle" directly.
[/list]
[h3]What happens to my cars if I stop playing for a while?[/h3]
[list]
[*] After the number of days the server sets (30 by default) without logging in, your cars are unclaimed and others can claim them.
[*] Vehicle details in the fleet window show the "Kept until" date; time the server is down doesn't count.
[/list]
[h3]I need more claim slots. What can I do?[/h3]
[list]
[*] Ask the server admins to raise your limit.
[*] If the server runs Economy and sells slots, you can also buy or rent them from "Claim slots" in the fleet window.
[*] Guard slots work the same way from "Guard slots" in a car's details.
[/list]
[h3]Does it work in single player?[/h3]
[list]
[*] Yes, but it's made for multiplayer; the second split-screen player isn't supported.
[/list]
=== 💬 Feedback
[list]
[*] [b][url=https://discord.gg/Gur2V67]Discord[/url][/b]: please include
[list]
[*] what happened
[*] what you were doing at the time
[*] single player or multiplayer
[/list]
[/list]
