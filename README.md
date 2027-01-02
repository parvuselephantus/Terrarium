# Terrarium - the AI cage

Isolated Linux (Debian 13) virtual machines for AI agents on Windows. The AI gets full admin
rights inside its VM, the internet and - if you want - shared folders. It can't see the rest
of your files, your home, office or cowork network, or other VMs.

<p align="center">
  <a href="https://github.com/parvuselephantus/Terrarium/releases/latest/download/Terrarium.zip"><img src="https://img.shields.io/badge/%E2%AC%87%20Download-Terrarium%20for%20Windows-2e8f69?style=for-the-badge" alt="Download Terrarium for Windows" height="40"></a>
</p>
<p align="center">
  Free and open source &middot; Windows 10/11 Pro, Enterprise or Education &middot;
  <a href="https://github.com/parvuselephantus/Terrarium/releases">all versions</a>
</p>

**How to start:** unzip the download, read the two files inside (they are plain text), then
double-click `Terrarium.cmd`. The [Start](#start) section below explains every step.

https://github.com/user-attachments/assets/685b9f1e-c72f-44c1-a829-ee322638b12d

*The 5-minute introduction: installing, creating a VM, everyday use and what keeps it safe.
Full quality: [terrarium-intro.mp4](https://github.com/parvuselephantus/Terrarium/releases/download/v1.3.0/terrarium-intro.mp4)
([1.3.0 release](https://github.com/parvuselephantus/Terrarium/releases/tag/v1.3.0)).*

Version 1.5.0 adds a third network mode, [*Isolated*](#isolated-no-internet): no internet and no local
network, but the Isolated VMs see each other. CPUs, *Starts with Windows* and *Network* can be
[changed in the table](#change-several-vms-at-once), for several VMs in a row. In *Settings* - *Advanced*,
*Desktop size* and *SSH from the network* no longer cover each other.
1.4.1 repaired links between two *Strict* VMs, wrote the names of allowed computers into the VM
at Apply (they stay after a restart), and made *Diagnose* show the problems it finds again.
1.4.0 added: a *Strict* VM can reach [one computer or another VM](#one-computer-or-another-vm),
only on the ports you list, while the rest of your network stays blocked. In *Settings*, *Network*,
*Shared folders* and *Ports* are now closed sections with a short summary; click one to open it.
1.3.0 added [ports for your home network](#also-my-network): other computers at home open
a web app in the VM as `http://<laptop>:4200` (off by default; Terrarium sets it up, checks it and
switches it off again: *Settings* - *Ports* - *Also my network*).
1.2.0 added [several shared folders](#several-shared-folders) per VM, each with its own
name in the VM and its own read-only switch. Terrarium tells you when a [newer version](#updates)
is out, and offers to fix a home network that Windows calls *Public* when you use
[SSH from other computers](#ssh-from-other-computers).
1.1.0 added the [desktop size](#desktop) and SSH from other computers on your network (off by default).

## Safety at a glance

The VM is a strong wall; the **shared folder is a door**. Terrarium keeps the AI away from your
files, your laptop's services, your home or office network and your other VMs. It cannot make
safe what you *do* with the AI's files on Windows, or protect secrets you give the AI.

| Option | Default | Risk | Why |
|---|---|---|---|
| Shared folder, writable | on | **High** | What the AI writes can run on Windows when you open or use it (scripts, shortcuts, git hooks, IDE tasks). Tick *read-only* when it only needs to read, or share no folder at all. |
| What you share | your choice | **High** | Terrarium warns (in red, and asks again) when the folder contains Terrarium itself, is synced to the cloud, is a whole Documents/Desktop/Downloads, or holds keys and `.env` files. |
| Network *Open* | off | **High** | The AI reaches your router, NAS, printers, other PCs, the office network. Terrarium asks before switching. |
| May also connect to | none | **High** | The AI can use everything the allowed ports of that computer or VM offer; with a login there, it can do whatever that login can. The rest of the network stays blocked. |
| SSH from the network | off | **Medium** | Anyone on your home or office network can try the VM's password. Only on networks Windows calls *Private*. Change the default password `ai` (`passwd` in the VM). |
| Ports - Also my network | off | **Medium** | Anyone on your home or office network can open those ports, and the AI controls what answers. Only on networks Windows calls *Private*. |
| Ports - Only this laptop | none | **Medium** | `localhost` pages from the VM share cookies with your other local apps. To just look, open `http://<VM address>:<port>`. |
| Desktop *with clipboard* | off | **Medium** | Both ways: the VM can read what you copy (often passwords). |
| Desktop | off | **Low** | The VM can draw a fake Windows dialog - never type your Windows password there. |
| Desktop *with sound* | off | **Low** | One more data stream from the VM into Windows' Remote Desktop program. |
| Password `ai` | `ai` | **Low** | Any program on the laptop can log in to the VM. Choose a real one on a shared PC. |
| Start with Windows | on | **Info** | An agent keeps working while you are not looking. |

The dialogs show these risks in amber next to each option, and the **Risks** column lists what
each VM has turned on. Without being asked, *Strict* also blocks networks the laptop reaches
through a VPN, and the VM is not told the laptop's name. **[SECURITY.md](SECURITY.md)** has the
full analysis: threat model, how the cage is built, what is always there (SMB, Hyper-V), and a
checklist.

## You need

- Windows 10 or 11 **Pro, Enterprise or Education** (Home has no Hyper-V)
- Administrator rights, about 10 GB free disk, 8 GB RAM or more

## Start

1. Unzip the folder anywhere, e.g. `C:\Tools\Terrarium`.
2. **Read it before you run it.** Terrarium asks for Administrator rights, so do not take it on
   trust - not even from this page. It is two plain text files: `Terrarium.cmd` (16 lines, it
   only starts the script elevated) and `Terrarium.ps1` (PowerShell, commented). Open them in
   Notepad or VS Code; see [Check it yourself](#check-it-yourself) for what to look at.
3. Double-click **Terrarium.cmd** and allow Administrator rights.
4. The top of the window checks your laptop. If it shows **Fix problems**, click it (for example
   to turn on Hyper-V; Windows then needs a restart).
5. Click **+ New VM**, pick a name and a shared folder (or untick *Share folders* for a VM that
   sees no file of your laptop; *Add another folder* shares more), click **Create VM**. It takes 2–3 minutes (the first time it
   downloads Debian, about 420 MB).
6. **Terminal** opens a command line in the VM. The small arrow next to it picks the program: the
   Windows terminal or PuTTY (if installed). The VM sees the shared folder as `~/shared`.
7. Optional, under *Advanced*: install **Docker**, **Claude Code**, **Codex** or a **Desktop**,
   and choose where the VM is stored. **Settings** changes all of this for an existing VM too.

Every new VM is checked automatically. If it can reach something it must not, Terrarium repairs
the protection; if that does not help, it disconnects the VM's network and tells you
(**quarantined**). **Test and secure** runs the check again at any time.

## Change several VMs at once

Tick **Edit mode** above the table to change **CPUs**, **Starts with Windows** and **Network** right
there. It is off whenever Terrarium starts, so a stray click changes nothing. CPUs need the VM off.
While it is on:

- *Auto-apply* on (the default): every change is applied at once. You can go on with the next cell
  while Terrarium works; the changes follow one after the other.
- *Auto-apply* off: changes wait until you click **Apply**, then all of them are applied together.

This is only about the table. The **Settings** window always applies with its own *Apply* button.

## Isolated: no internet

For security work, malware samples or anything else that must not get out. Choose *Isolated* under
*Network* (table, *Settings* or *New VM*), or `Set-AicVm lab1 -Isolation Isolated`.

| Network | Internet | Local network | Other VMs |
|---|---|---|---|
| *Isolated* | no | no | the other *Isolated* ones: all ports, UDP, ping |
| *Strict* | yes | no | no |
| *Open* | yes | yes | no, unless the other VM lets it in |

- **All Isolated VMs are one group.** They reach each other by address (the *Address* column). To
  let an Isolated VM reach a Strict one or a computer at home, list it in
  [*May also connect to*](#one-computer-or-another-vm) - that one may then be a way out.
- **This laptop** reaches the VM as usual: Terminal, Desktop, ports. The shared folder also stays;
  untick it if nothing at all should pass.
- **AI agents that need an online service** (Claude Code, Codex) do not work in an Isolated VM, and
  neither do `apt` and the like. A new VM is set up with the internet first and cut off at the end.
  To install something later, switch to *Strict* and back.
- *Test and secure* checks from inside that the internet is closed and the other Isolated VMs answer.

## Desktop

*Desktop (XFCE)* installs a light graphical desktop with Firefox (about 1 GB). The **Desktop**
button opens it in Windows' Remote Desktop; log in with the Linux user and password.

**Size.** The small arrow next to **Desktop** (also *Desktop size* in **Settings** - *Advanced*)
chooses how large the desktop is: *Fit this screen* (the default: a window as large as the
screen allows, without the taskbar), *Full screen*, or a fixed size such as 1920 x 1080 - *Other
size...* takes any. Windows' Remote Desktop program does not tell the VM when you resize its
window, so the size is set when it connects; a change applies from the next connection. Terrarium
writes it into the VM's `.rdp` file (`screen mode id`, `desktopwidth`, `desktopheight`), so a hand
edit of those lines is overwritten. Remote Desktop shares nothing of your laptop with the VM - not even the
clipboard, which often holds passwords, unless you tick *with clipboard*.

*with sound* (next to Desktop, also in **Settings**) plays the VM's sound on the laptop, e.g. for
videos. It is off by default: it only goes from the VM to the laptop - the microphone is never
shared - but it gives a VM one more way to talk to Windows' Remote Desktop program. A change
applies from the next Remote Desktop connection.

*with clipboard* (next to it) allows copy and paste between the laptop and the desktop. It works
both ways: while a desktop window is open, the VM can read whatever you copy on Windows -
passwords from a password manager included. Turn it on for a task, off afterwards; it applies
from the next Remote Desktop connection. (Terrarium now sets `redirectclipboard` in the VM's
`.rdp` file itself, so a hand edit there is overwritten.)

The VM can draw anything in the Remote Desktop window, including a copy of a Windows sign-in
dialog: the only password it should ever ask for is the Linux one.

## Ports

*Settings* - *Ports* has two boxes, both with ports like `8080, 5432, 3000:80` (`3000:80` means
laptop port 3000 to VM port 80). TCP only.

| Box | Who reaches the port | Default |
|---|---|---|
| *Only this laptop* | apps on your laptop, as `localhost:8080` | empty |
| *Also my network* | other computers on your home network, as `http://<laptop>:4200` - and the laptop too | off |

### Only this laptop

Makes services in the VM - say a Docker container published on port 8080 - reachable from apps
on your laptop as `localhost:8080`. Only your laptop sees them, not your network.
(The New VM dialog calls this box *Ports*; *Also my network* is in Settings once the VM exists.) Without any forward, the laptop can also open `http://<VM address>:<port>` directly.
The VM still cannot reach anything on your laptop.

Prefer that direct address for *looking at* pages: browsers treat every `localhost` port as the
same site, so a page the VM serves on `localhost:8080` receives the cookies of your other
`localhost` apps. Forward a port only when a Windows program needs it as `localhost`.

### Also my network

Off by default. For a web app or an API in the VM that other computers at home should use. In
**Settings** - *Ports*, tick *Also my network* and list the ports next to it, e.g. `4200, 8083`
(`8080:80` = laptop port 8080 to VM port 80). Then, on any computer of the same network:

```
http://strix:4200          (strix = this laptop's name; or its address, e.g. http://192.168.1.23:4200)
```

On the laptop itself `localhost:4200` works too, so list a port in one box only (Terrarium offers
to take it out of *Only this laptop*). Untick the box to close the ports again;
the list stays for next time. On the command line:

```
Set-AicVm agent1 -LanPorts 4200, 8083     on
Set-AicVm agent1 -LanPortsOn $false       off (list kept);  -LanPortsOn $true: on again
Test-AicLanPorts agent1                   check every port
```

It works like [SSH from other computers](#ssh-from-other-computers): Windows' port proxy on every
address of the laptop, a firewall rule (*Terrarium - ports from the local network to ...*) for the
laptop's own subnets on networks Windows calls **Private** or **Domain**, and the same offer to
make a *Public* home network *Private*. Nothing changes in the VM, and the VM still cannot reach
your network.

The app in the VM must listen on `0.0.0.0` (all addresses), not only `127.0.0.1`. When you turn
the ports on, and in *Test and secure*, Terrarium checks each one and says in the log what is
wrong: the app is not running, it listens only inside the VM (`ng serve --host 0.0.0.0`,
`npm run dev -- --host 0.0.0.0`), or a dev server refuses other host names - "Invalid Host
header" (Angular: `--disable-host-check`; Vite: `server.allowedHosts`). The **Risks** column
shows *network ports*; the risks are in [SECURITY.md](SECURITY.md#ports-to-the-network).

## SSH from other computers

Off by default. In **Settings** - *Advanced* - *SSH from the network*, tick *Other computers on my
network may log in* and choose the laptop port (22 if nothing else uses it). They log in with the
VM's Linux password - if it is still the default `ai`, consider changing it: `passwd` in the VM.
Then, on any computer of the same network:

```
putty ai@strix            (strix = this laptop's name; or its address, e.g. 192.168.1.23)
putty -P 2222 ai@strix    (another port)
ssh ai@strix              (Windows, Linux, macOS)
```

The first time, PuTTY shows the VM's key and asks whether to trust it: compare it with the key
Terrarium shows in *Settings* and in the log (`ssh-ed25519 SHA256:...`).

How it works: Windows' port proxy listens on that port on every address of the laptop and passes
connections to the VM's SSH. A firewall rule (*Terrarium - SSH from the local network to ...*) lets
in only computers of the laptop's own subnets, and only on networks Windows calls **Private** or
**Domain** - in a cafe or hotel (*Public*) nobody gets in. If your home network is *Public* in
Windows, nobody gets in there either. Terrarium tells you so when you turn the option on, shows it in
red in *Settings*, and offers to make that network *Private*. Do that only for your own network.
On the command line, run `Set-AicLanNetworkPrivate`. In Windows, go to Settings - Network - your
network - *Private*.

The VM itself gains nothing: it still cannot open a connection into your network, it only
answers connections made to it. The risks are in [SECURITY.md](SECURITY.md#ssh-from-the-network):
anyone on the network can try the password, and the AI is root, so it controls what answers on
that port. Turn it off when you no longer need it. The **Risks** column shows it as
*SSH from network*.

## One computer or another VM

*Strict* blocks your whole network and the other VMs. When a VM needs just one of them, leave it
*Strict* (or *Isolated*) and list that one in **Settings** - *Network* - *May also connect to*, one per line with
its TCP ports:

```
mypc.local: 22, 8080          a computer at home, by name
192.168.1.50: 22               the same by address
nas=192.168.1.60: 445          a name of your choice for an address
agent2: 22                     another Terrarium VM
agent2: *                      all its TCP ports
```

or on the command line (the whole list each time; `@()` removes it):

```
Set-AicVm agent1 -AllowHosts 'mypc.local: 22, 8080', 'agent2: 22'
```

- **Only these ports, only this direction.** `agent2` cannot connect back to `agent1` unless its own
  list says so. Ping and UDP stay blocked - test with `ssh` or `curl`, not `ping`.
- **Names are looked up once, by Windows,** when you click Apply (the VM cannot see `.local` names).
  Terrarium shows the address, keeps it (`mypc.local=192.168.1.50: 22`) and writes the name into the
  VM's `/etc/hosts`, so `ssh me@mypc.local` works there. If the VM is off, the name is written
  when Terrarium starts it. It stays there across restarts of the VM.
- **Give that computer a fixed address** in your router (DHCP reservation). If its address changes,
  the VM no longer reaches it; *Test and secure* says so. Take the `=192.168.1.50` part out of the
  line and click Apply to look it up again.
- The other computer sees the connection coming from this laptop. Its own firewall must let it in.
- A connection that is silent for an hour is dropped; for SSH, set `ServerAliveInterval 60`.
- The laptop itself cannot be listed. Links between VMs also work when one of them is *Open*.

Apply puts all of this in place at once, in both VMs of a link. *Test and secure* only checks and
repairs it: an allowed port that does not answer is a failed test (unless that VM is off), and ping
to that computer must still be blocked. The **Risks** column shows *may reach mypc.local (22, 8080)*; the risks are in
[SECURITY.md](SECURITY.md#allowed-computers-and-vms).

## Several shared folders

*Add another folder* in *New VM* or *Settings* gives the VM more folders of this laptop. The first
is `~/shared` in the VM, as before; the others get the folder's own name (`E:\Photos` becomes
`~/photos`). Each row has the name in the VM and its own **Read-only** switch - share a
reference folder read-only next to a writable work folder. Choose names that do not exist in the
VM's home yet (e.g. not `Desktop`); Terrarium warns if one does, and the folder is then only at
`/mnt/<name>`.

Adding a folder, renaming it in the VM or switching read-only needs the VM running. Pointing a
row at another folder and **Remove** also work with the VM off; *Remove* takes the folder away
from the VM, its files stay on the laptop. Every folder is a door (see
[Safety at a glance](#safety-at-a-glance)): share only what the AI needs.

On the command line:

```
Set-AicVm agent1 -SharedFolder D:\Work\agent1, @{ Folder = 'E:\Photos'; Name = 'pics'; ReadOnly = $true }
```

The list replaces the VM's folders; a folder it already has keeps its name and read-only.

## A VM without a shared folder

Untick **Share folders of this laptop with the VM** in *New VM* or *Settings*. The VM then has no
share, no share account and no way to the laptop's file sharing: a firewall rule blocks port 445
from its address, whatever Windows' own file-sharing rules allow. *Test and secure* checks that
too. Work moves in and out with `git` (push from the
VM, pull on Windows - with a token that can only reach that repository), `scp` from the laptop,
or by ticking the box again later (the VM must be running).

## Networks behind a VPN

*Strict* blocks private address ranges, where home, office and cowork networks live. Company
networks reached over a VPN sometimes use public addresses; so *Strict* also blocks every network
the laptop has its own route to - what a split-tunnel VPN adds, or an office LAN on public
addresses. Terrarium updates this when it starts, on **Check again**, on **Start** and on **Test
and secure** - so after connecting a VPN, click **Check again**. A VPN that sends *all* traffic
through the company (full tunnel) cannot be told apart from the internet: disconnect it while an
agent works. Networks you want blocked in any case go into `config.json` in `.aicage`:

```json
{ "BlockRanges": ["203.0.113.0/24", "198.51.100.0/22"] }
```

`"BlockVpnRoutes": false` turns the automatic part off.

## When a VM does not answer

If the Terminal, PuTTY and the VM's screen stop reacting, the **Health** column usually shows
*not responding*. **Diagnose** looks at what Hyper-V sees (heartbeat, memory), Hyper-V's own
event log for the VM and - once SSH works - the VM's system log of this and the previous boot.
For a stuck VM it offers a restart; Diagnose afterwards explains the stuck boot.

The most common cause is memory: Hyper-V's Dynamic Memory gives an idle VM back to its minimum
and a busy VM then freezes. Keep *at least* at 1024 MB or more (the default).

## Good to know

- Put nothing in the shared folder that the AI must not see. The AI is root in its VM. Terrarium
  warns when the folder looks risky, but never refuses it.
- The VM is not told the laptop's name, domain or Windows build (Hyper-V's *Data Exchange*
  service is off for Terrarium VMs). Hyper-V Manager therefore shows no address for them - the
  Terrarium window does.
- Secrets you give the AI (API keys, tokens, the `claude` / `codex` login) can be read and sent
  anywhere by it. Use separate, limited keys for the VM.
- Files the AI wrote are like downloads from the internet: do not double-click them, open the
  folder in your IDE in restricted mode, read diffs before you build or commit on Windows.
- Never run a script on Windows that the AI can change. Keep the copy of Terrarium you start
  outside every shared folder, and look at what changed before you use files from there (see
  below for git repositories).
- The default login is user `ai`, password `ai` (for `sudo`). The Terminal button needs no
  password, in the Windows terminal and in PuTTY: it logs in with a key.
- Each VM is stored either in your user folder (`C:\Users\<you>\.aicage`, the default) or in this
  program folder. Terrarium finds VMs in both. The logs, the Debian image and the settings are
  always in `.aicage`. If something fails, the log in `.aicage\logs\` says what happened.
- If Windows blocks the files after downloading: right-click the zip, **Properties**, tick
  **Unblock**, then unzip again.
- To remove everything: delete the VMs with **Remove**, then run `Terrarium.cmd console` and
  `Uninstall-AiCage`, then delete this folder and `.aicage`.

## Check it yourself

Terrarium runs as Administrator and changes Windows: Hyper-V, a virtual switch and NAT,
firewall rules, a local account per VM and an SMB share per shared folder, port forwards. Before the first run -
and after every update - it is worth a look:

- **Where it came from.** Download it from the GitHub repository, not from a copy someone sent
  you. With git, `git log` shows who changed what.
- **What it runs.** `Terrarium.cmd` only restarts itself as Administrator and starts
  `Terrarium.ps1`. In the script, nearly every Windows change is logged as a `Cmd` line before it
  runs (`Write-AicLog ... -Level Cmd`), so the log file of a first run shows what was done.
- **What it downloads.** Search the script for `https://`. Windows downloads only the Debian
  image (`cloud.debian.org`, checked against Debian's SHA512 list) and, at start, the one-line
  `version.txt` of this repository (see [Updates](#updates)); Docker, Claude Code and Codex
  - only if you tick them - are fetched from their official sources by the VM, into the VM.
- **No surprises.** No telemetry, no auto-update, nothing runs in the background on Windows
  besides Hyper-V's own VMs and Windows' port forwarding.

## Updates

When the window starts, Terrarium reads `version.txt` from this repository on GitHub. If it
names a newer version, the top right corner says *version ... is available - download* and the
log has the link; nothing is downloaded or installed by itself. Offline, nothing is shown. The
request sends nothing but itself (GitHub sees your address, as with any download). To turn it off,
put `{ "CheckForUpdates": false }` in `config.json` (in `.aicage` or next to `Terrarium.ps1`).
In the console: `Get-AicLatestVersion`.
- **Ask an AI to review it** - in a Terrarium VM, of course.

## Git repositories in a shared folder

The VM has no access to your GitHub login: it stays in Windows' Credential Manager, so the AI
cannot push in your name. But it can change the `.git` folder, and some of what is there runs on
Windows when *you* use git: hooks (`.git/hooks/*`) and settings in `.git/config` such as
`core.fsmonitor`, `core.hooksPath` or `core.sshCommand`. Before running git (or Sourcetree) on
Windows in such a folder, check that `.git/hooks` holds only `*.sample` files and that
`.git/config` has nothing you did not put there - or push from a separate clone outside the
shared folder. Anyone can write any name into a commit; sign your commits and turn on GitHub's
*vigilant mode* so that commits not made by you show as *Unverified*.

## License

Terrarium is released under the [Apache License 2.0](LICENSE): use it, change it and share it,
also commercially; keep the license and copyright notices, and mark what you changed. It comes
without warranty - which is one more reason to read it before you run it.
