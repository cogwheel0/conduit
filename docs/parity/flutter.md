# What the Flutter app still owes

The Flutter app is the UI on Android, on the iPad, and on the iPhone wherever
a native screen is not shown. Features that landed in the core and are not in
it yet are listed here. The pull request that lands one removes its row. An
empty table is not a claim that nothing differs: only what was recorded here
is listed.

| Feature | Core pull request | Owes |
| --- | --- | --- |
| Settings › Chats, with Message Actions and Quick Actions, described by the core | The one that added this row | To draw the three pages from the core's description (`settingsPageProvider`, read in process) on the iPhone's sheet, the iPad and Android, and to drop Flutter's own description of them. |
