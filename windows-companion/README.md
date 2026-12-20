# Windows Resources

Hog Hunter's Mac Dashboard can read CPU, RAM, fixed disks, and optional NVIDIA metrics from a Windows PC or EC2 instance. The menu bar dropdown is unchanged. Open **Dashboard → Windows Resources** for the readings, or **Float Window** to keep the compact view on top. The bars show the most recent sample, not a recorded history. GPU temperature, power, and VRAM are shown when the driver reports them.

The collector is one scheduled PowerShell task and one JSON file. It samples once a minute while Windows is up. A Mac only polls when the Dashboard page or floating window is open, and marks a sample stale after three minutes. This does not install or restart Tailscale, SSH, GPU drivers, or any custom network service, or change RDP, Windows Firewall, or AWS security groups. It does not control workloads.

## 1. Install and Check the Collector

Requirements: 64-bit Windows PowerShell 5.1 on Windows Server 2022, local Administrator for setup, and Tailscale online on both Windows and the Mac. `nvidia-smi.exe` is optional; the task checks the standard NVIDIA installation locations. No drivers are installed if it is missing. An unsupported NVIDIA counter is displayed as unavailable, not zero.

Extract `Install-HogHunterResources.ps1` and `Collect-HogHunterResources.ps1` from the same reviewed revision into one folder. Open **Windows PowerShell (64-bit)** as Administrator in that folder. If you downloaded the installer yourself from the project and have reviewed it, remove the download block on that file only, then run it:

```powershell
Unblock-File -LiteralPath '.\Install-HogHunterResources.ps1'
.\Install-HogHunterResources.ps1
```

Windows may take a few seconds to generate the first sample. Verify it before sharing it:

```powershell
$snapshot = Join-Path $env:ProgramFiles 'HogHunter Windows Resources\Data\snapshot.json'
Get-Content -LiteralPath $snapshot -Raw | ConvertFrom-Json
```

If the file is missing, wait one minute and retry. If it is still missing, check `Get-ScheduledTaskInfo -TaskName 'HogHunter Windows Resources'`. The task runs as LocalService, not your RDP account. It has write access to its own `Data` directory, not the installed collector script. If a machine execution policy blocks the collector, do not turn off the policy; check the task result before sharing the file.

## 2. Share the Single File on Your Tailnet

[Tailscale Serve](https://tailscale.com/docs/reference/tailscale-cli/serve) serves this file only. It requires MagicDNS and HTTPS certificates on your tailnet. If Tailscale asks to enable HTTPS, review that separate choice first: the node's full DNS name will appear in public certificate transparency logs, but the file stays within your tailnet. Your tailnet's access rules decide who can fetch it. Before continuing, check that only your intended devices/users can connect to this Windows node on TCP `10443`. Do not use Tailscale Funnel.

From the same Administrator PowerShell, with `$snapshot` set as above:

```powershell
& {
    if (-not (Test-Path -LiteralPath $snapshot -PathType Leaf)) { throw 'Wait for the first Windows snapshot.' }
    $tailscale = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
    $json = & $tailscale serve status --json
    if ($LASTEXITCODE -ne 0) { throw 'Could not read Tailscale Serve status.' }
    $serve = ($json -join "`n") | ConvertFrom-Json -ErrorAction Stop
    if ($serve -and $serve.PSObject.Properties['TCP'] -and $serve.TCP.PSObject.Properties['10443']) {
        throw 'Tailscale is already using port 10443. Do not overwrite it.'
    }
    & $tailscale serve --bg --https=10443 --set-path=/hoghunter/resources.json $snapshot
    if ($LASTEXITCODE -ne 0) { throw 'Tailscale Serve did not start. Check the output above.' }
}
```

Copy the **full** URL printed by Tailscale, including `/hoghunter/resources.json`. On the Mac, open Hog Hunter's Dashboard, select **Windows Resources**, paste the URL and click **Connect**. To use a custom name on the Dashboard and floating panel, open **Change Source**, edit **Display Name**, and click **Save**. Leave the name blank to show the Windows hostname. The name is stored only on that Mac, not on Windows. Do not post the private host name or URL publicly. The Mac uses normal TLS validation and does not accept redirects. If Windows goes offline or the snapshot stops updating, the last reading remains visible with its timestamp and a stale marker once it is three minutes old.

If Windows Tailscale is not configured to run unattended, signing out or rebooting Windows may make the readings unreachable until someone signs back in. This setup does not change that Tailscale option.

## Remove the Collector

If you set up the Serve mapping above, remove only that mapping first. Do not use `tailscale serve reset` because it can remove unrelated services.

```powershell
& (Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe') serve --https=10443 --set-path=/hoghunter/resources.json off
.\Install-HogHunterResources.ps1 -Uninstall
```

Use **Change Source → Remove** in Hog Hunter to forget the Windows source. No restart is needed.
