# ssh-benchmarks

How fast are the SSH libraries you can use from Swift? This runs the same SFTP
workloads through three of them:

- [libssh](https://www.libssh.org), through [swift-libssh](https://github.com/kosolabs/swift-libssh)
- [russh](https://github.com/Eugeny/russh) and [russh-sftp](https://github.com/AspectUnk/russh-sftp), directly from Rust
- [Citadel](https://github.com/orlandos-nl/Citadel) 0.12.1

We wrote this to decide what [SSHadow](https://github.com/kosolabs/sshadow)
should use. We picked russh, which became
[swift-russh](https://github.com/kosolabs/swift-russh), and archived
swift-libssh. Both wrappers are ours, so check our work: the raw output is in
[results](results).

## Raspberry Pi 5 over gigabit Ethernet

Averages of 3 runs on 2026-12-29, from an Apple Silicon Mac, with a 1 ms round
trip ([raw output](results/pi-wired.txt)).

|                                  | Citadel | libssh | russh  |
| -------------------------------- | ------- | ------ | ------ |
| Download a 256 MiB file (MiB/s)  | 52      | 110    | 109    |
| Upload a 256 MiB file (MiB/s)    | 21      | 111    | 109    |
| Read 300 small files (files/s)   | 7,276   | 440    | 7,635  |
| Write 300 small files (files/s)  | 7,376   | 510    | 6,383  |
| Stat 300 small files (files/s)   | 24,163  | 1,508  | 24,330 |
| Delete 300 small files (files/s) | 23,765  | 1,537  | 27,713 |

Small files are 4 KiB each, with 16 requested at a time on one SFTP session.

- **Large files:** libssh and russh both fill the network link. Citadel's file
  API sends one request at a time and waits for each reply. We spent a lot of
  time trying to get Citadel to match libssh, including sending 16 requests at
  once, and couldn't (see below).
- **Small files:** swift-libssh reads and writes file contents asynchronously,
  but opening, closing, checking and deleting files block the session, so they
  happen one at a time. russh and Citadel overlap them.

## Local server

swift-libssh's test server (OpenSSH) on an Apple Silicon Mac, measured on
2026-11-08. libssh and russh use 100 KiB chunks with 16 requests in flight.

### Large files (1 GiB, MiB/s, 3 runs)

| client                                        | upload   | download |
| --------------------------------------------- | -------- | -------- |
| libssh (negotiates aes128-gcm)                | 950–1024 | 722–759  |
| russh, aes128-gcm, raw                        | 983–1062 | 957–1036 |
| russh, aes128-gcm, `File` API                 | 918–1010 | 970–1007 |
| russh, chacha20 (its default)                 | 267–275  | 282–283  |
| Citadel, `SFTPFile.write` / `read` as shipped | 169–188  | 309–345  |
| Citadel, 16 requests issued concurrently      | 669–735  | 502–565  |

**russh:** its default cipher order puts `chacha20-poly1305` first, and that
implementation is ~3.7× slower than AES-GCM (aws-lc-rs) here. libssh prefers
aes128-gcm. With AES-GCM first, russh matches libssh on upload and is ~35%
faster on download.

**Citadel:** swift-nio-ssh only bundles aes256-gcm and aes128-gcm (Citadel adds
an opt-in aes128-ctr). The cipher was not Citadel's problem (256 MiB sweep):

| Citadel cipher       | as shipped (up / down) | 16 in flight (up / down) |
| -------------------- | ---------------------- | ------------------------ |
| aes256-gcm (default) | 190 / 338              | 683–712 / 550–559        |
| aes128-gcm           | 197 / 342              | 760 / 573                |
| aes128-ctr           | 33 / 58                | 199 / 194                |

We tried to tune Citadel to match libssh and never got there. We found two
separate limits:

1. `SFTPFile.write` and `read` send one request at a time and await each
   reply. Issuing requests concurrently (the client supports it; `SFTPFile` is
   not `Sendable`, so this needs an unchecked wrapper) gives 3.5–4× on upload
   and ~1.6× on download.
2. Even pipelined, Citadel plateaus at ~700 MiB/s up and ~560 MiB/s down
   regardless of queue depth (16/32/64) or read size (32 KB–255 KB): roughly
   70% of libssh upload and 55% of russh download. That ceiling is in the
   swift-nio-ssh transport.

Window size, packet size, chunk size and queue depth made no measurable
difference for russh. Raw output: [aes128-gcm and Citadel](results/local.txt),
[aes128-gcm](results/local-aes128gcm.txt), [chacha20](results/local-chacha20.txt).

### Small files (1000 × 4 KiB, ops/s, single SFTP session)

| phase                    | libssh, 1 | russh, 1 | Citadel, 1 | libssh, 16 | russh, 16 | Citadel, 16 |
| ------------------------ | --------- | -------- | ---------- | ---------- | --------- | ----------- |
| write (open+write+close) | ~4400     | ~3850    | ~3300      | ~4400      | ~10700    | ~7000–10800 |
| stat                     | ~13000    | ~11600   | ~9300      | ~12500     | ~65000    | ~31500      |
| read (open+read+close)   | ~4670     | ~4030    | ~3340      | ~4600      | ~23000    | ~12800      |
| delete                   | ~7550     | ~7930    | ~6540      | ~8150      | ~15300    | ~15000      |

Sequentially, russh is 8–20% and Citadel 20–30% slower per round trip than
libssh. With 16 concurrent tasks SwiftLibSSH gains nothing (each libssh call
blocks the session); russh gains 2.5–5.5× and Citadel 2–3.5×. Listing 1000
entries takes 0.3–0.5 s on all three.

### Stalled server (TCP open, nothing answering)

| client                                         | time to fail             | error                                  |
| ---------------------------------------------- | ------------------------ | -------------------------------------- |
| libssh, timeout 60 (SSHadow's default)         | 60.0 s                   | `libraryError(code: 0, message: "")`   |
| russh, SFTP request timeout 10 s, no keepalive | 10.0 s                   | `Timeout`, session still open          |
| russh, keepalive 2 s × 2                       | 5.8 s                    | session closed                         |
| Citadel, defaults                              | never (gave up at 180 s) | request also ignores task cancellation |

## Raspberry Pi 5 over Wi-Fi

Pi 5 with Debian 13 and OpenSSH 10.0p2 on gigabit Ethernet, Mac on Wi-Fi, ~6 ms
TCP round trip (4.4–12.6 ms), measured on 2026-11-08. 256 MiB transfers, 300
small files, 3 runs ([raw output](results/pi-wifi.txt)). Citadel wasn't run.

| transfer (MiB/s)  | upload | download |
| ----------------- | ------ | -------- |
| libssh            | 40–61  | 64–75    |
| russh, raw        | 47–61  | 61–72    |
| russh, `File` API | 60–62  | 63–66    |

Large transfers are bound by the Wi-Fi link; the libraries are
indistinguishable.

| small files (ops/s) | libssh, 1 | russh, 1 | libssh, 16 | russh, 16 | russh ÷ libssh at 16 |
| ------------------- | --------- | -------- | ---------- | --------- | -------------------- |
| write               | ~57       | ~54      | ~52        | ~637      | 12×                  |
| stat                | ~166      | ~166     | ~157       | ~2200     | 14×                  |
| read                | ~51       | ~52      | ~52        | ~614      | 12×                  |
| delete              | ~158      | ~153     | ~162       | ~2160     | 13×                  |

Sequentially both are round-trip bound (stat ≈ 1 RTT, write/read ≈ 3 RTTs) and
identical. With 16 concurrent tasks libssh stays round-trip bound while russh
gains 12–14×, so the loopback concurrency gap (2.5–5.5×) grows sharply once
latency is real.

Stalled server on the Pi: identical to loopback — libssh 60.0 s
(`libraryError(code: 0, message: "")`), russh request timeout 10.0 s, russh
keepalive 5.8 s with the session closed.

## SFTP feature coverage (russh-sftp 3.0.1)

Server extensions (OpenSSH): `copy-data`, `expand-path`, `fstatvfs`, `fsync`,
`hardlink`, `home-directory`, `limits`, `lsetstat`, `posix-rename`, `statvfs`,
`users-groups-by-id`.

| used by SwiftLibSSH                                             | russh-sftp 3.0.1                                                                    |
| --------------------------------------------------------------- | ----------------------------------------------------------------------------------- |
| `limits@openssh.com`                                            | typed (`limits()`)                                                                  |
| `posix-rename@openssh.com` (libssh's `sftp_rename` uses it)     | no helper; plain `rename` fails if target exists — needs `extended()`               |
| `lsetstat@openssh.com` (`setAttributes(followSymlinks: false)`) | no helper — needs `extended()`                                                      |
| aio pipelined reads/writes                                      | `&self` methods, so futures pipeline naturally; `File` pipelines 16 deep by default |

`fsync`, `hardlink`, `statvfs` and `expand-path` have typed helpers. The
`File` API's `flush()` issues `fsync@openssh.com` when the server supports it.

## Running it

Needs macOS 15 or later, Rust, Xcode, and
[swift-libssh](https://github.com/kosolabs/swift-libssh) checked out next to
this repo.

```sh
./bench.sh      # RUNS=3 SIZE_MB=1024 COUNT=1000 CONCURRENCY=16 RUSSH_CIPHER=aes128-gcm
./stall.sh      # freezes the server and times how long each client takes to notice
```

Both use swift-libssh's local test server. To use another one:

```sh
SERVER=pi.local PORT=22 KEY=~/.ssh/id_ed25519 SIZE_MB=256 COUNT=300 ./bench.sh
```

`bench.sh` checks the checksum of every large transfer. Citadel runs the way it
ships; pass `--api pipelined` to `CitadelBench` for the 16 in flight numbers.
`stall.sh` covers libssh and russh, and `./stall.sh russh-keepalive` runs one
case.

## License

MIT. See [LICENSE](LICENSE).
