# Discord Phoenix Krisp Enabler

A standalone Windows tool that enables **Krisp noise suppression** in an already downloaded and extracted Discord Phoenix build.

There are no original website files, patcher source tree, installer, or background service here. Everything needed is in the single file **`Enable-Krisp.cmd`**. It uses only Windows PowerShell, which already ships with Windows 10 and 11.

## How to use it

1. Download and extract a Windows Discord Phoenix build as usual.
2. Copy **`Enable-Krisp.cmd`** into the extracted folder, beside `DiscordDevelopment.exe` (or `Discord.exe` in older builds).
3. Close Phoenix completely if it is running, including from the system tray.
4. Double-click **`Enable-Krisp.cmd`** once.

The script patches the local Phoenix files. After it finishes, **you no longer need the CMD to start Phoenix**: open `DiscordDevelopment.exe` directly, or use your normal shortcut. The CMD is only the one-time patcher.

## What it does

- Scans the top-level EXE and DLL files to find the Krisp host check.
- Dynamically locates the check by code patterns and strings, not by fixed version-specific offsets.
- Bypasses the host-status check and the signature-verification function so Krisp can initialize in the modified build.
- Patches `DiscordDevelopment.exe` itself with a small startup stub. The stub gives that process a writable profile in a `Discord Phoenix Data` folder beside the app, allowing the Krisp SDK to create its cache even when Windows restricts the normal user profile.
- Saves each original it changes once as `<filename>.krisp-backup`.
- Is safe to run again: already patched files are reported and left unchanged.

It only touches the Krisp checks and the portable-profile startup stub. It does not modify the account access gate, and it does not download anything.

If you later move the extracted folder somewhere else, run `Enable-Krisp.cmd` once more from the new location so the embedded profile path is updated.

## Tested builds

| Phoenix version | Windows architecture | Result |
| --- | --- | --- |
| 2.0.102043 | x64 | DLL host-status + signature-check patches, EXE portable-profile stub; direct EXE launch loaded Krisp SDK 9.9.3.891 |
| 2.0.102043 | ARM64 | DLL host-status + signature-check patches |
| 2.0.101497 | x64 | DLL host-status + signature-check patches |
| 2.0.100901 | x64 | Legacy DLL host-status patch |

It also works on builds that were already patched for Krisp, and it adds direct-EXE support to those builds too.

## Options

```bat
Enable-Krisp.cmd
```

Patches the build and launches Phoenix.

```bat
Enable-Krisp.cmd --no-launch
```

Only patches the files. Afterwards, double-click `DiscordDevelopment.exe` directly.

```bat
Enable-Krisp.cmd --help
```

Shows usage. `--no-pause` closes the window automatically after finishing. Any other arguments are forwarded to Phoenix, for example `--no-tray`.

## Troubleshooting

**LOCKED:** A Phoenix process is still using the files. Quit it completely, including the tray icon, and run the script again.

**ACCESS DENIED:** The extracted folder is not writable for your user. Move it somewhere writable, such as your Downloads or Documents folder.

**EXE patch reports NOT APPLIED:** Krisp in the DLL is still patched and the script can launch Phoenix with a writable profile. Direct EXE launch will use your normal Windows profile. This can happen if another program has replaced or locked the executable.

**UNSUPPORTED LAYOUT:** The build contains a Krisp host check with a shape this script does not recognize. It does not overwrite the original files in that case. Detection is pattern-based, so it normally keeps working across Phoenix updates.

**Where are my backups?** Next to each modified binary, for example `discord_media_core.dll.krisp-backup` and `DiscordDevelopment.exe.krisp-backup`. To restore, replace the modified file with its backup.

## Notes

- The script is plain text. You can inspect it in Notepad: it is a hybrid batch/PowerShell file with the native binary patcher embedded as readable C#.
- The patched `DiscordDevelopment.exe` is a modified copy of the Phoenix executable; Discord's code signature is invalidated, which is expected for this kind of patch.
- The system tray icon is controlled by Phoenix and Windows, not by this script. If Phoenix does not register a tray icon on your machine, run it as a normal taskbar app with `--no-tray` and disable **Minimize Discord to System Tray** in Phoenix settings.
