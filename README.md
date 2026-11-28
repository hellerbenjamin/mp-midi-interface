# MP MIDI Interface (MP Visual)

A live browser view of the C1-xMP1 controller while mixing in REAPER: the 32 encoders in
MP's screen layout, the active track and plugin, parameter values, meters, the plugin chain
and a mini mixer.

## Files

| Path | What it is | Installed at (symlink) |
|---|---|---|
| `reaper_www_root/mpvis.html` | The page, served by REAPER's web interface | `~/Library/Application Support/REAPER/reaper_www_root/mpvis.html` |
| `Scripts/MP Visual Bridge.lua` | Background ReaScript that publishes REAPER state to the page | `~/Library/Application Support/REAPER/Scripts/MP Visual Bridge.lua` |
| `Scripts/__startup.lua` | Starts the bridge when REAPER launches | `~/Library/Application Support/REAPER/Scripts/__startup.lua` |

## Install

1. Symlink the three files into REAPER's resource folder at the paths above.
2. REAPER → Settings → Control/OSC/Web → add **Web browser interface** on port `8080`.
3. Restart REAPER, then open `http://localhost:8080/mpvis.html` in Chrome or Brave and allow MIDI.

## Knob learning

MP decides per plugin which parameter each knob drives, and that map isn't on disk. When you
turn a knob, the page tells the bridge which knob moved; the bridge pairs it with the parameter
REAPER reports changing and, once seen twice, saves it to
`REAPER/Scripts/MP Visual learned.txt`. **Forget** clears the map for the current plugin.

## After editing

- Page: refresh the browser tab.
- Bridge: run **MP Visual Bridge** once from REAPER's Actions list; it replaces the running copy.
