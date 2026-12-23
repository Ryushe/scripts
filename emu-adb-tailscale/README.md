# emu-adb-tailscale

Lets another machine use the Android device or emulator running on this PC, over an SSH tunnel or Tailscale Serve. There is a Windows version, which does not need WSL, and a WSL/Linux version. Both take the same options.

## Install

Clone this repo somewhere permanent. The installed command runs the script from the clone, so don't move or delete the folder afterwards.

Windows needs `adb`, plus OpenSSH for `--tunnel` or Tailscale for the default mode:

```powershell
.\install.cmd -Target user@host
```

WSL or Linux needs `adb`, `ssh` and `python3`:

```bash
./install.sh --target user@host
```

`user@host` is the machine the tunnel goes to, such as its Tailscale address. It is saved in `~/.config/emu-adb-tailscale/config` on each side, not in the repo. The SSH key defaults to `~/.ssh/hoster`; set `EMU_ADB_TUNNEL_KEY` in that file to use another.

Both installers add `~/.local/bin` to your PATH if it isn't there. One clone can serve both: run `install.sh` from the Windows clone under `/mnt/c`.

## Use

```
emu-adb-tailscale --tunnel            # start the tunnel
emu-adb-tailscale --tunnel --status
emu-adb-tailscale --tunnel --off
```

Then run `adb connect 127.0.0.1:5555` on the other machine. `emu-adb-tailscale --help` lists everything else.

## Update

Run `git pull`. There is no need to install again.

## Remove

```powershell
.\install.cmd -Uninstall
```

```bash
./install.sh --uninstall
```

Your config file is kept.

## Test

The tests use a fake device and don't touch a real one.

```powershell
powershell -ExecutionPolicy Bypass -File .\emu-adb-tailscale.test.ps1
```

```bash
./emu-adb-tailscale.test.sh
```

Add `-Live user@host` to the Windows test to open a real tunnel on port 5599 instead.
