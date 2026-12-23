# Windows x64 peer/transport checks

`tests/windows/` cross-builds the pure Link tests for `win64_x64` and runs the resulting
PE32+ executable. Only the pure Link/transport code (`src/link/transport.hydro`,
`src/link/peer.hydro`, `tests/transport.hydro`, `tests/peer.hydro`) is exercised; the
Road CLI, storage, TUN and networking parts of Silphroad remain Linux-only.

## Files

- `peer_transport.asm` — PE32+ console entry point. Calls `transport_tests.run()`, then
  `peer_tests.run()`, prints `SILPHROAD_WIN64_PEER_TRANSPORT_OK` and exits 0 on success.
  A failure prints `SILPHROAD_WIN64_TRANSPORT_FAIL rc=N` or `SILPHROAD_WIN64_PEER_FAIL rc=N`
  and exits with the positive step code (`N`) reported by the suite.
- `check.sh` — repeatable cross-build + runtime runner.

## Usage

```sh
sh tests/windows/check.sh            # output in build/windows
sh tests/windows/check.sh OUTDIR     # custom output directory
```

The script:

1. Compiles `src/link/transport.hydro`, `src/link/peer.hydro`, `tests/transport.hydro`
   and `tests/peer.hydro` with `hydro compile -t win64_x64` into `OUTDIR/asm`.
2. Builds `tests/windows/peer_transport.asm` with `sapphire build --target win64_x64`
   into `OUTDIR/silphroad-peer-transport.exe`.
3. Verifies the PE header (DOS `MZ`, machine `0x8664`).
4. Runs the executable under an isolated temporary Wine prefix (`WINEPREFIX`,
   `WINEDEBUG=-all`) when `wine` is installed.
5. Runs the executable in the local Windows 11 lab VM via its guest-agent socket when the
   VM is reachable.

Environment variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `SAPPHIRE_ROOT` | `~/Sharkk/sapphire-wt/silphroad` | Sapphire + Hydro checkout |
| `SILPHROAD_WINE` | `1` | Set `0` to skip the Wine run |
| `SILPHROAD_REQUIRE_WINE` | `0` | Set `1` to fail when Wine is unavailable |
| `SILPHROAD_WINDOWS_VM` | `auto` | `1` require VM, `0` skip VM, `auto` run if reachable |
| `SILPHROAD_WINDOWS_LAB` | `~/.local/share/sapphire/windows` | Windows lab directory |

## Notes and limitations

- The Hydro compiler is always invoked with `-t win64_x64`; the generated modules are
  target-specific, so the Linux `build/*.asm` files are not reused.
- The exe imports `KERNEL32.dll` (console I/O from `std/os/win32_io.asm`, clock imports
  from `std/os/time.asm`, `ExitProcess`) and `bcrypt.dll` (`BCryptGenRandom` via
  `std/crypto/random_win32.asm`).
- Wine is an emulation layer; the Windows 11 VM run is the native Windows validation.
- The test executable uses the same `tests/transport.hydro` and `tests/peer.hydro` as the
  Linux suite (`make test`).
