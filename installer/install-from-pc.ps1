# install-from-pc.ps1 - install OpenWrt on a Nokia G-2425G whose stock
# firmware has no internet, with the help of a Windows PC on its LAN.
#
# In PowerShell (no admin needed), on a PC cabled to a LAN port of the box:
#
#   irm https://github.com/dtechterminal/g2425g-openwrt/releases/latest/download/install-from-pc.ps1 | iex
#
# That link is always the latest release, and each release's copy is pinned
# to that release's files, so it always installs the latest firmware.
#
# One run does everything: it downloads the release files with normal TLS
# checks, verifies them against the SHA-256 values pinned below, shares them
# with the box over plain HTTP on the LAN, asks once, logs in to the stock
# firmware over SSH or telnet (you type its password) and runs the installer, waits
# for the box to restart into OpenWrt and opens its web page. The command it
# runs checks install.sh against its pinned SHA-256, and install.sh checks
# every other file the same way, so plain HTTP on the LAN is fine. If SSH
# cannot be used it puts that command on the clipboard to paste instead.
#
# Optional, set before running:
#   $env:G2425G_SSH    = 'ONTUSER'   stock login name (default: asks, ONTUSER)
#   $env:G2425G_BOX    = '192.168.1.1'   the stock box's address (default: found)
#   $env:G2425G_BUNDLE = 'C:\path'   use release files already in that folder
#   $env:G2425G_IP     = '192.168.1.10'  this PC's address on the box's LAN
#   $env:G2425G_PORT   = '8000'      port to share on (default: any free one)
#
# Works with Windows PowerShell 5.1 (Windows 10/11) and PowerShell 7.

function Install-G2425GFromPC {
	# ---- pinned by ci/build.sh when a release is made ----------------------
	$RELEASE = '@RELEASE@'
	$BASE_URL = '@BASE_URL@'
	$FACTORY = '@FACTORY@'
	$FACTORY_415M = '@FACTORY_415M@'
	$Pins = [ordered]@{
		'install.sh'  = '@SHA256_install@'
		'slotcompose' = '@SHA256_slotcompose@'
		'slotwrite'   = '@SHA256_slotwrite@'
		'bootflag'    = '@SHA256_bootflag@'
	}
	$Pins[$FACTORY] = '@SHA256_factory@'
	# for 41.5 MiB slots: install.sh on the box picks the one for its flash layout
	$Pins[$FACTORY_415M] = '@SHA256_factory_415m@'
	# ------------------------------------------------------------------------

	$Box = $null				# the stock box: found below
	$OpenWrtIP = '192.168.1.254'	# where OpenWrt comes up
	$ErrorActionPreference = 'Stop'
	$ProgressPreference = 'SilentlyContinue'	# Invoke-WebRequest is very slow with it

	function Fail($msg) { Write-Host ''; Write-Host "ERROR: $msg" -ForegroundColor Red; throw 'g2425g-stop' }
	function Step($text) { Write-Host ''; Write-Host $text -ForegroundColor Green }

	if (($RELEASE + $FACTORY + $FACTORY_415M + ($Pins.Values -join '')) -match '@') {
		Write-Host 'ERROR: this is the unreleased template. Use install-from-pc.ps1 from a release (see README).' -ForegroundColor Red
		return
	}
	# Download with a percentage. A connection that stands still for 30 seconds
	# is an error (the caller tries again), not an endless wait.
	function Download($uri, $dst, $name) {
		$rq = [Net.WebRequest]::Create($uri)
		$rq.Timeout = 30000
		$rq.ReadWriteTimeout = 30000
		$rq.UserAgent = 'install-from-pc'
		$rs = $rq.GetResponse()
		try {
			$total = $rs.ContentLength
			$in = $rs.GetResponseStream()
			$out = [IO.File]::Create($dst)
			try {
				$buf = New-Object byte[] 65536
				$done = 0; $shown = -1
				while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
					$out.Write($buf, 0, $n)
					$done += $n
					if ($total -gt 1MB) {
						$pc = [int][Math]::Floor(100 * $done / $total)
						if ($pc -ne $shown) { Write-Host -NoNewline ("`r  {0,3}% of {1:N0} MB  {2}" -f $pc, ($total / 1MB), $name); $shown = $pc }
					}
				}
				if ($shown -ge 0) { Write-Host '' }
				if ($total -ge 0 -and $done -ne $total) { throw 'the connection closed early' }
			} finally { $out.Close() }
		} finally { $rs.Close() }
	}

	Write-Host "OpenWrt $RELEASE for the Nokia G-2425G: install helper for a box without internet"

	$Dir = Join-Path ([IO.Path]::GetTempPath()) ("g2425g-$RELEASE-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
	New-Item -ItemType Directory -Path $Dir | Out-Null
	$listener = $null
	$ps = $null
	try {
		# ---- step 1: release files -----------------------------------------------
		Step 'Step 1 of 2: downloading and checking the release'
		try {
			[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
		} catch { }
		foreach ($f in @($Pins.Keys)) {
			$dst = Join-Path $Dir $f
			if ($env:G2425G_BUNDLE) {
				$src = Join-Path $env:G2425G_BUNDLE $f
				if (-not (Test-Path -LiteralPath $src)) { Fail "$src missing." }
				Copy-Item -LiteralPath $src -Destination $dst
			} else {
				$ok = $false
				for ($i = 0; $i -lt 3 -and -not $ok; $i++) {
					try {
						Download ($BASE_URL.TrimEnd('/') + "/$f") $dst $f
						$ok = $true
					} catch {
						Write-Host ''
						Write-Host "  ${f}: $($_.Exception.Message)" -ForegroundColor Yellow
						Start-Sleep -Seconds 2
					}
				}
				if (-not $ok) { Fail "download of $BASE_URL/$f failed. This PC needs internet for this step." }
			}
			$got = (Get-FileHash -Algorithm SHA256 -LiteralPath $dst).Hash.ToLower()
			if ($got -ne $Pins[$f]) { Fail "${f}: SHA-256 mismatch (got $got, expected $($Pins[$f]))." }
			Write-Host "  ok  $f"
		}

		# ---- find the box ----------------------------------------------------------
		# Stock's LAN address depends on its settings (192.168.1.254 by default,
		# 192.168.1.1 with operator ID ALCL, ...). Try this PC's gateways and the
		# usual addresses, and pick the one that looks like a Nokia ONT.
		function Ping1($ip) {
			try { return (New-Object Net.NetworkInformation.Ping).Send($ip, 1000).Status -eq 'Success' } catch { return $false }
		}
		function Port1($ip, $p) {
			$t = New-Object Net.Sockets.TcpClient
			try { return $t.ConnectAsync($ip, $p).Wait(1500) -and $t.Connected } catch { return $false } finally { $t.Close() }
		}
		function ProbeBox($ip) {	# 0 no box, 1 something with SSH/telnet, 2-3 looks like a Nokia ONT
			if (-not (Ping1 $ip)) { return 0 }
			$score = 0
			$t = New-Object Net.Sockets.TcpClient
			try {
				if ($t.ConnectAsync($ip, 23).Wait(1500) -and $t.Connected) {
					$score = 1
					$st = $t.GetStream()
					$b = New-Object byte[] 2048
					$txt = ''
					$end = [DateTime]::Now.AddSeconds(3)
					while ([DateTime]::Now -lt $end -and $txt -notmatch '(?i)login|password') {
						if ($st.DataAvailable) {
							$n = $st.Read($b, 0, $b.Length)
							if ($n -le 0) { break }
							for ($i = 0; $i -lt $n; $i++) { if ($b[$i] -ge 32 -and $b[$i] -lt 127) { $txt += [char]$b[$i] } }
						} else { Start-Sleep -Milliseconds 100 }
					}
					if ($txt -match '(?i)AONT|Nokia|G-?2425|ALCL') { $score = 3 }
				}
			} catch { } finally { $t.Close() }
			if ($score -eq 0 -and (Port1 $ip 22)) { $score = 1 }
			if ($score -lt 3) {
				$page = ''
				try {
					$r = Invoke-WebRequest -UseBasicParsing -Uri "http://$ip/" -TimeoutSec 4 -MaximumRedirection 0 -ErrorAction Stop
					$page = $r.Content + ' ' + ($r.Headers['Location'] -join ' ')
				} catch {
					try { $page = [string]$_.Exception.Response.Headers['Location'] } catch { }
				}
				if ($page -match '(?i)Nokia|G-?2425|ALCL|AONT') { $score = [Math]::Max($score, 2) }
			}
			return $score
		}

		Step 'Finding the box'
		if ($env:G2425G_BOX) {
			$Box = $env:G2425G_BOX
		} else {
			$cands = @()
			try {
				$cands += [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces() |
					Where-Object { $_.OperationalStatus -eq 'Up' } |
					ForEach-Object { $_.GetIPProperties().GatewayAddresses } |
					ForEach-Object { $_.Address } |
					Where-Object { $_.AddressFamily -eq 'InterNetwork' -and $_.ToString() -ne '0.0.0.0' } |
					ForEach-Object { $_.ToString() }
			} catch { }
			$cands += '192.168.1.254', '192.168.1.1', '192.168.18.1', '192.168.0.1'
			$best = 0
			foreach ($ip in ($cands | Select-Object -Unique)) {
				$sc = ProbeBox $ip
				if ($sc -gt $best) { $best = $sc; $Box = $ip }
				if ($best -ge 3) { break }
			}
			if ($best -lt 1) { $Box = $null }
		}
		while (-not $Box -or -not (Ping1 $Box)) {
			if ($Box) { Write-Host "  Nothing answers at $Box." -ForegroundColor Yellow }
			else { Write-Host '  Could not find the box by itself.' -ForegroundColor Yellow }
			$Box = (Read-Host "  The box's IP address (its web page address, e.g. 192.168.1.1)").Trim()
			if ($Box -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { $Box = $null }
		}
		Write-Host "  ok  the box is at $Box"

		# ---- this PC's address on the box's LAN ------------------------------
		$ip = $env:G2425G_IP
		if (-not $ip) {
			# a connected UDP socket picks the route; nothing is sent
			$u = New-Object Net.Sockets.UdpClient
			try {
				$u.Connect($Box, 9)
				$ip = $u.Client.LocalEndPoint.Address.ToString()
			} catch { } finally { $u.Close() }
		}
		if (-not $ip -or $ip -eq '0.0.0.0') {
			Fail "could not find this PC's address towards $Box. Is the PC cabled to the box? Set `$env:G2425G_IP to its address on the box's LAN."
		}

		# ---- share the files ----------------------------------------------------
		$port = 0
		if ($env:G2425G_PORT) { $port = [int]$env:G2425G_PORT }
		$listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Parse($ip)), $port
		try { $listener.Start() } catch { Fail "cannot listen on ${ip}:$port ($($_.Exception.Message))." }
		$port = $listener.LocalEndpoint.Port
		$url = "http://${ip}:$port"

		# A tiny HTTP server in a background runspace: GET of the release files
		# only, one request per connection (what the box's curl/wget do).
		$server = {
			param($listener, $dir, $names)
			while ($true) {
				try { $c = $listener.AcceptTcpClient() } catch { return }
				try {
					$c.ReceiveTimeout = 15000
					$s = $c.GetStream()
					$r = New-Object IO.StreamReader($s, [Text.Encoding]::ASCII, $false, 4096, $true)
					$req = $r.ReadLine()
					while ($true) { $h = $r.ReadLine(); if ($null -eq $h -or $h -eq '') { break } }
					$name = $null
					if ($req -match '^(GET|HEAD) /([A-Za-z0-9._+-]+) HTTP/1\.[01]$' -and $names -contains $Matches[2]) {
						$name = $Matches[2]
					}
					if ($name) {
						$path = Join-Path $dir $name
						$len = (Get-Item -LiteralPath $path).Length
						$hdr = "HTTP/1.0 200 OK`r`nContent-Type: application/octet-stream`r`nContent-Length: $len`r`nConnection: close`r`n`r`n"
						$b = [Text.Encoding]::ASCII.GetBytes($hdr)
						$s.Write($b, 0, $b.Length)
						if ($Matches[1] -eq 'GET') {
							$fs = [IO.File]::OpenRead($path)
							try { $fs.CopyTo($s) } finally { $fs.Close() }
						}
					} else {
						$b = [Text.Encoding]::ASCII.GetBytes("HTTP/1.0 404 Not Found`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
						$s.Write($b, 0, $b.Length)
					}
					$s.Flush()
				} catch { } finally { $c.Close() }
			}
		}
		$ps = [PowerShell]::Create()
		[void]$ps.AddScript($server).AddArgument($listener).AddArgument($Dir).AddArgument([string[]]@($Pins.Keys))
		[void]$ps.BeginInvoke()

		# One command for the box: curl, else wget. Single quotes only, so it
		# survives Windows PowerShell's argument passing to ssh.exe unchanged.
		# -y: the one question is asked here, not on the box.
		$pin = $Pins['install.sh']
		$get = "cd /tmp && (curl -fsS --connect-timeout 20 -o i.sh $url/install.sh || wget -qO i.sh $url/install.sh) && echo '$pin  i.sh' > i.sum && sha256sum -c i.sum"
		$run = "sh i.sh -y --base-url $url"
		$line = "$get && $run"
		# The same, run from here: it also says how it ended, in a line for
		# telnet and as the exit status for SSH. 76: the box did not get
		# install.sh from this PC. 77: install.sh stopped with an error. The
		# shell echoes the command itself, but with `$r, not with a number.
		$auto = "if $get; then $run && r=0 || r=77; else r=76; fi; echo g2425g-exit=`$r; exit `$r"
		function StopIfFailed($rc) {	# 76 and 77: say what happened and stop
			if ($rc -eq '76') {
				Fail "the box could not get the installer from this PC ($url). Nothing was changed on the box. Allow PowerShell in Windows Firewall (or set the network to Private), then run this again."
			}
			if ($rc -eq '77') {
				Fail 'the installer on the box stopped, so OpenWrt was not installed. The reason is above, in the line that starts with ERROR.'
			}
		}
		Write-Host "  ok  shared from this PC at $url"
		Write-Host '  If Windows Firewall asks about PowerShell, click Allow.' -ForegroundColor Yellow

		function BoxUp($p) {	# TCP port $p on the box answers within a second
			$t = New-Object Net.Sockets.TcpClient
			try { return $t.ConnectAsync($Box, $p).Wait(1000) -and $t.Connected } catch { return $false } finally { $t.Close() }
		}
		function BoxPing {	# the box answers ping within a second
			try { return (New-Object Net.NetworkInformation.Ping).Send($Box, 1000).Status -eq 'Success' } catch { return $false }
		}
		function StopKey {	# Q was pressed (never, without a real console)
			try { while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq 'Q') { return $true } } } catch { }
			return $false
		}
		function WaitDown($secs) {	# 0 = until Q is pressed; $true once the box stops answering ping
			$t0 = [DateTime]::Now
			$note = 30
			while ($secs -eq 0 -or ([DateTime]::Now - $t0).TotalSeconds -lt $secs) {
				$down = $true
				for ($k = 0; $k -lt 3 -and $down; $k++) { if (BoxPing) { $down = $false } }
				if ($down) { return $true }
				if ($secs -eq 0 -and (StopKey)) { return $false }
				$el = [int]([DateTime]::Now - $t0).TotalSeconds
				if ($el -ge $note) { Write-Host "  still waiting ($el seconds)"; $note = $el + 30 }
				Start-Sleep -Seconds 1
			}
			return $false
		}

		# Telnet login and command, for stock firmware that has telnet but no SSH.
		# Every option the server offers is refused, so it is a plain text session.
		# Returns how it ended: '0', '76' or '77' (see $auto), 'auth' wrong login,
		# 'nologin' no shell, 'dropped' the connection ended, 'timeout'.
		function TelnetRun($user, $pass, $cmd) {
			$c = New-Object Net.Sockets.TcpClient
			try {
				if (-not $c.ConnectAsync($Box, 23).Wait(5000)) { return 'nologin' }
				$s = $c.GetStream()
				$buf = New-Object byte[] 4096
				$pump = {	# read for up to $ms, answer option requests, return the text
					param([int]$ms, [string]$until)
					$deadline = [DateTime]::Now.AddMilliseconds($ms)
					$out = New-Object Text.StringBuilder
					while ([DateTime]::Now -lt $deadline) {
						if (-not $s.DataAvailable) {
							if ($until -and $out.ToString() -match $until) { break }
							if ($c.Client.Poll(0, [Net.Sockets.SelectMode]::SelectRead) -and $c.Client.Available -eq 0) { break }	# closed
							Start-Sleep -Milliseconds 50
							continue
						}
						$n = $s.Read($buf, 0, $buf.Length)
						if ($n -le 0) { break }
						$i = 0
						while ($i -lt $n) {
							if ($buf[$i] -eq 255 -and $i + 2 -lt $n -and $buf[$i + 1] -ge 251) {
								$r = $null
								if ($buf[$i + 1] -eq 253) { $r = 252 } elseif ($buf[$i + 1] -eq 251) { $r = 254 }	# DO->WONT, WILL->DONT
								if ($r) { $s.Write([byte[]](255, $r, $buf[$i + 2]), 0, 3) }
								$i += 3
							} elseif ($buf[$i] -eq 255 -and $i + 1 -lt $n) {
								$i += 2
							} else {
								[void]$out.Append([char]$buf[$i])
								$i++
							}
						}
					}
					return $out.ToString()
				}
				$send = {
					param($t)
					$b = [Text.Encoding]::ASCII.GetBytes($t + "`r`n")
					$s.Write($b, 0, $b.Length)
				}
				$t = & $pump 10000 '(?i)(login|user ?name)\s*:\s*$'
				if ($t -notmatch '(?i)(login|user ?name)\s*:\s*$') { Write-Host '  Telnet: no login prompt.'; return 'nologin' }
				& $send $user
				$t = & $pump 10000 '(?i)password\s*:\s*$'
				if ($t -match '(?i)password\s*:\s*$') { & $send $pass }
				# a shell prompt ends in ']#', '~#', 'name$' and the like. Nokia's
				# telnet echoes the password as '####', which must not count.
				$prompt = '[\]\w~)]\s?[#$>]\s*$'
				$t = & $pump 15000 "$prompt|(?i)(incorrect|denied|invalid)[^\n]*\n.*$"
				if ($t -notmatch $prompt) {
					if ($t -match '(?i)incorrect|denied|invalid') { Write-Host '  Telnet: wrong login name or password.' -ForegroundColor Yellow; return 'auth' }
					Write-Host '  Telnet: logged in, but no shell prompt.'; return 'nologin'
				}
				& $send $cmd
				# show the installer's output until it ends or the box restarts
				$t0 = [DateTime]::Now
				$last = $t0
				$tail = ''
				while (([DateTime]::Now - $t0).TotalMinutes -lt 20) {
					$t = & $pump 2000 'g2425g-exit=[0-9]+'
					if ($t) {
						Write-Host -NoNewline $t
						$last = [DateTime]::Now
						$tail += $t
						if ($tail -match 'g2425g-exit=([0-9]+)\s') { Write-Host ''; return $Matches[1] }
						if ($tail.Length -gt 200) { $tail = $tail.Substring($tail.Length - 200) }
					} elseif (([DateTime]::Now - $last).TotalSeconds -ge 30) {
						Write-Host '  (still working, please wait)'
						$last = [DateTime]::Now
					}
					if ($c.Client.Poll(0, [Net.Sockets.SelectMode]::SelectRead) -and $c.Client.Available -eq 0) { Write-Host ''; return 'dropped' }
				}
				Write-Host ''
				return 'timeout'
			} catch {
				Write-Host ''
				return 'dropped'	# usually the restart
			} finally { $c.Close() }
		}

		# ---- step 2: install ---------------------------------------------------
		Step 'Step 2 of 2: install OpenWrt on the box'
		$has22 = BoxUp 22
		$has23 = BoxUp 23
		Write-Host "  This writes OpenWrt to the second slot (slot B) of the box at $Box and restarts it."
		Write-Host '  Stock stays in slot A, and the box goes back to it by itself if you'
		Write-Host '  do not keep OpenWrt within 15 minutes.'
		do { $a = (Read-Host '  Install now? (y/n)').Trim().ToLower() } until ($a -in 'y', 'yes', 'n', 'no')
		if ($a -in 'n', 'no') { Write-Host '  Nothing was changed on the box.'; return }

		$installed = $false
		$ErrorActionPreference = 'Continue'	# native stderr must not stop us
		$user = $env:G2425G_SSH
		if (($has22 -or $has23) -and -not $user) { $user = (Read-Host '  Stock login name (press Enter for ONTUSER)').Trim() }
		if (-not $user) { $user = 'ONTUSER' }

		# Telnet first: it can be driven from here with the password typed
		# once. SSH (ssh.exe asks for the password itself) only if telnet is
		# not offered or does not log in.
		if ($has23) {
			for ($try = 1; $try -le 3 -and -not $installed; $try++) {
				$sec = Read-Host "  Password for $user (the one you use for telnet)" -AsSecureString
				$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
				try { $pass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
				Write-Host "  Logging in to $user@$Box over telnet..."
				$r = TelnetRun $user $pass $auto
				$pass = $null
				StopIfFailed $r
				if ($r -eq 'timeout') { Fail 'the installer on the box did not finish within 20 minutes. Do not unplug the box while it still writes: look at the last lines above first.' }
				if ($r -eq '0' -or $r -eq 'dropped') {
					Write-Host '  Waiting for the box to restart...'
					$installed = WaitDown 180
					if (-not $installed -and $r -eq '0') { Fail 'the installer finished, but the box did not restart. Restart it yourself (unplug its power for a few seconds) to start OpenWrt.' }
					if (-not $installed) { Write-Host '  The box did not restart, so the install did not finish over telnet (see above).' -ForegroundColor Yellow }
					break
				}
				if ($r -ne 'auth') { break }
			}
		}
		$ssh = Get-Command ssh.exe -ErrorAction SilentlyContinue
		if (-not $installed -and $has22 -and $ssh -and ((& $ssh.Source -Q kex 2>$null) -join "`n") -match '(?m)^diffie-hellman-group1-sha1$') {
			Write-Host "  Logging in to $user@$Box over SSH. Type that login's password when asked."
			Write-Host ''
			# the stock SSH server only speaks old algorithms; a throw-away
			# known_hosts, so the OpenWrt host key later is no conflict
			& $ssh.Source -tt -o KexAlgorithms=+diffie-hellman-group1-sha1 -o HostKeyAlgorithms=+ssh-rsa `
				-o StrictHostKeyChecking=no -o UserKnownHostsFile="$Dir\known_hosts" -o ConnectTimeout=10 `
				-o NumberOfPasswordPrompts=3 "$user@$Box" $auto
			$rc = $LASTEXITCODE
			Write-Host ''
			StopIfFailed $rc
			# 255: ssh itself failed (password refused, no connection): the
			# command never ran, so there is no restart to wait for
			if ($rc -ne 255) {
				Write-Host '  Waiting for the box to restart...'
				$installed = WaitDown 180
			}
			if (-not $installed) { Write-Host '  The install did not run over SSH (see above).' -ForegroundColor Yellow }
		}

		if (-not $installed) {
			# Paste by hand instead. No trailing line break on the clipboard.
			$copied = $false
			try { Set-Clipboard -Value $line; $copied = $true } catch { }
			Write-Host ''
			if (-not ($has22 -or $has23)) { Write-Host '  The box offers neither SSH nor telnet to this PC.' -ForegroundColor Yellow }
			Write-Host '  Do it by hand instead:'
			Write-Host '  1. Open the box''s root shell (telnet, SSH or serial).'
			if ($copied) { Write-Host '  2. Paste the command into it (it is on your clipboard) and press Enter.' }
			else { Write-Host '  2. Copy the command below into it and press Enter.' }
			Write-Host ''
			Write-Host $line -ForegroundColor Cyan
			Write-Host ''
			Write-Host '  If the box shows a line that starts with ERROR, the install has stopped: press Q here.'
			Write-Host '  Waiting for the box to restart (Q to stop)...'
			if (-not (WaitDown 0)) { Write-Host '  Stopped. This PC no longer shares the files.'; return }
			$installed = $true
		}

		# ---- back up as OpenWrt ----------------------------------------------------
		# OpenWrt comes up at its own address, whatever stock used
		$Box = $OpenWrtIP
		Write-Host "  Restarting into OpenWrt at $Box (about 2 minutes)..."
		$up = $false
		$t0 = [DateTime]::Now
		while (-not $up -and ([DateTime]::Now - $t0).TotalSeconds -lt 300) {
			if ((BoxPing) -and (BoxUp 443)) { $up = $true } else { Start-Sleep -Seconds 2 }
		}
		Write-Host ''
		Write-Host 'Almost done: keep OpenWrt within 15 minutes' -ForegroundColor Green
		Write-Host "  1. Open https://$Box/ (your browser warns about the certificate: continue)."
		Write-Host '  2. Log in as root with an empty password and set a password.'
		Write-Host '  3. Click Keep OpenWrt. Otherwise the box goes back to stock by itself.'
		if ($up) { try { Start-Process "https://$Box/" } catch { } }
		else {
			Write-Host '  (The box is not answering yet. Give it another minute, then open the address.' -ForegroundColor Yellow
			Write-Host '   If it still does not open, unplug and replug the cable so this PC gets a new address.)' -ForegroundColor Yellow
		}
		Write-Host ''
		[void](Read-Host 'Press Enter to close')
	} catch {
		if ($_.Exception.Message -ne 'g2425g-stop') { Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red }
	} finally {
		if ($listener) { try { $listener.Stop() } catch { } }
		if ($ps) { try { $ps.Stop(); $ps.Dispose() } catch { } }
		Remove-Item -LiteralPath $Dir -Recurse -Force -ErrorAction SilentlyContinue
	}
}

Install-G2425GFromPC
