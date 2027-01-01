# What running it taught

Findings from running this setup. Each one cost time to find.

## Bitcoin Core

- **`rpcmaxconnections` defaults to 16, and the 17th client just waits.** Core 32's HTTP server
  accepts that many connected clients and leaves every further connection waiting in the kernel
  queue, unanswered and unlogged, until a slot frees or an idle keep-alive connection reaches
  `rpcservertimeout`. Software that keeps connections open uses the slots up, and then every new
  caller times out for minutes while the node itself is healthy and idle. It looks like a stalled
  node. The settings default here is 128. Count your clients. (Tracked upstream in bitcoin/bitcoin
  issue 36960.)
- **Requests pipelined on one connection were answered late.** With two requests in flight on one
  connection, Core 32.1 on this hardware answered each about 100 ms late, against well under a
  millisecond with one in flight. An Electrum server that pipelines its sync requests crawled at a
  few blocks a second because of it. One request in flight per connection, over a few connections,
  avoids it. (Tracked upstream in bitcoin/bitcoin issue 37360.)
- **`bitcoind -version` without `-datadir` creates the default data folder** in the home of whoever
  runs it. The installer does not call it for that reason.
- **`debuglogfile=0` makes a log file named `0`.** The option that turns the file off is
  `nodebuglogfile=1`.
- **One first sync at a time.** A node check, an Electrum server's first index build and anything
  else that reads the whole chain compete for the same disk and memory. Two at once filled the swap.
  Start the next one when the first is done.

## macOS

- **A background service cannot be granted one folder on an external volume.** It needs Full Disk
  Access, granted for the exact program file. A new version is a new file and needs the grant again.
  System Settings may not show a command line program in the list after you add it; the node's log
  tells you whether it worked.
- **The refusal does not look like one.** Without the grant the wrapper's own `ls` of the data
  folder succeeds, and `bitcoind` then fails with "Unable to open settings file ... for writing".
- **A volume can come back at another mount point.** After an unclean shutdown macOS can leave a
  stale folder at the old mount point and mount the volume at "Name 1". Find the volume by UUID.
- **An external volume can drop off the bus for a few seconds** and come back at the same path.
  The node logs write failures for that moment. Look in the system log (`/usr/bin/log show`; in zsh
  a bare `log` is a shell builtin) before you look for a software cause.
- **With FileVault on, nothing starts after a restart until someone unlocks the disk.** Depending
  on the Mac's settings an external volume may also mount only when someone logs in. The daemon
  waits ten minutes for the volume and launchd retries every minute, so it comes up by itself once
  the volume is there, but not before.
- **The sandbox cannot hold a listener to the loopback address.** A rule that allows listening on
  `localhost` only also allows a listener on every address. Bind in the config and check from outside.
- **The sandbox does stop loopback connections**, including to the Mac's own LAN address.
- **launchd's defaults are wrong for a node.** The default exit timeout of 20 seconds kills
  `bitcoind` in the middle of its flush, and the default soft limit of 256 open files is far too low
  for an index of thousands of files. Both are set in the LaunchDaemon files.
- **macOS kills copies of its own programs.** A copy of `/bin/echo` in another folder is killed at
  launch. The tests compile their own stand-in program for that reason.
- **The log is rotated only when the wrapper starts.** A node that runs for months writes one file
  for months.

## Fulcrum

- **A history longer than `max_history` comes back empty with no error** (seen on 2.1.4). The
  template sets the limit to its maximum.
- **`db_mem` decides how long the first sync takes.** Give it several gigabytes for the first sync
  and lower it afterwards (`FULCRUM_DB_MEM_MB`, then `install_fulcrum.sh reconfigure`).
- **It needs Full Disk Access too**, for the same reason as the node.
