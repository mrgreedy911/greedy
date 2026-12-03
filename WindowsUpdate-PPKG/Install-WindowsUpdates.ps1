<#
.SYNOPSIS
    Installerar alla tillgängliga Windows-uppdateringar automatiskt på en ny dator.

.DESCRIPTION
    Skriptet är tänkt att köras från ett provisioneringspaket (.ppkg) som SYSTEM.

    Steg 1 (körs från .ppkg, utan -Run):
        - Kopierar sig själv till C:\ProgramData\AutoWindowsUpdate
        - Registrerar en schemalagd aktivitet "AutoWindowsUpdate" som körs som SYSTEM
          vid uppstart, vid inloggning och en gång två minuter efter installationen.
        - Avslutas direkt (så att .ppkg-installationen inte blir hängande).

    Steg 2 (den schemalagda aktiviteten, med -Run):
        - Väntar på internetanslutning.
        - Söker, laddar ner och installerar uppdateringar via Windows Update Agent API
          (inbyggt i Windows, inga externa moduler behövs).
        - Startar om datorn när det behövs och fortsätter efter omstarten.
        - När inga fler uppdateringar finns tas den schemalagda aktiviteten bort.

    Logg:   C:\ProgramData\AutoWindowsUpdate\Logs\AutoWindowsUpdate.log
    Status: HKLM\SOFTWARE\AutoWindowsUpdate  (Status = Pending / Running / Completed / StoppedMaxRounds)

.PARAMETER SkipDrivers
    Installera inte drivrutiner från Windows Update.

.PARAMETER SkipMicrosoftUpdate
    Aktivera inte "Ta emot uppdateringar för andra Microsoft-produkter" (t.ex. Office MSI, .NET m.m.).

.PARAMETER IncludeFeatureUpdates
    Installera även funktionsuppdateringar (ny Windows-version, t.ex. 24H2 -> 25H2). Av som standard.

.PARAMETER IncludeOptionalUpdates
    Installera även valfria uppdateringar (förhandsversioner av kumulativa uppdateringar m.m.). Av som standard.

.PARAMETER MaxRounds
    Max antal omstarter innan skriptet ger upp (skydd mot oändlig loop). Standard 8.

.PARAMETER RebootDelayMinutes
    Hur många minuter en inloggad användare får på sig innan omstart. Standard 10.

.PARAMETER NoShutdownWhenDone
    Stäng inte av datorn när allt är klart. Som standard stängs datorn av när skriptet
    körts under OOBE (före första inloggningen) och alla uppdateringar är installerade,
    så att det syns att datorn är klar att lämnas ut.

.PARAMETER Run
    Används internt av den schemalagda aktiviteten.

.PARAMETER Cleanup
    Tar bort den schemalagda aktiviteten och skriptet (avbryter processen).
#>
[CmdletBinding()]
param(
    [switch]$Run,
    [switch]$Cleanup,
    [switch]$SkipDrivers,
    [switch]$SkipMicrosoftUpdate,
    [switch]$IncludeFeatureUpdates,
    [switch]$IncludeOptionalUpdates,
    [int]$MaxRounds = 8,
    [int]$RebootDelayMinutes = 10,
    [int]$NetworkWaitMinutes = 30,
    [switch]$NoShutdownWhenDone
)

$ErrorActionPreference = 'Stop'

$TaskName   = 'AutoWindowsUpdate'
$BaseDir    = Join-Path $env:ProgramData 'AutoWindowsUpdate'
$LogDir     = Join-Path $BaseDir 'Logs'
$LogFile    = Join-Path $LogDir 'AutoWindowsUpdate.log'
$ScriptCopy = Join-Path $BaseDir 'Install-WindowsUpdates.ps1'
$RegPath    = 'HKLM:\SOFTWARE\AutoWindowsUpdate'

$MicrosoftUpdateServiceId = '7971f918-a847-4430-9279-4a52d1efe18d'
$UpgradesCategoryId       = '3689bdc8-b205-4af4-8d4a-a63924c5e9d5'   # "Upgrades" = funktionsuppdateringar

# --------------------------------------------------------------------------------------------
# Hjälpfunktioner
# --------------------------------------------------------------------------------------------
function Write-Log {
    param([string]$Message)
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    try {
        if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
        Add-Content -Path $LogFile -Value $line -Encoding UTF8
    } catch { }
    # Write-Host (inte Write-Output) så att loggrader inte blandas in i funktioners returvärden.
    Write-Host $line
}

function Set-State {
    param([string]$Name, $Value)
    if (-not (Test-Path $RegPath)) { New-Item -Path $RegPath -Force | Out-Null }
    if ($Value -is [int]) {
        Set-ItemProperty -Path $RegPath -Name $Name -Value $Value -Type DWord
    } else {
        Set-ItemProperty -Path $RegPath -Name $Name -Value ([string]$Value) -Type String
    }
}

function Get-State {
    param([string]$Name, $Default = $null)
    try { return (Get-ItemProperty -Path $RegPath -Name $Name -ErrorAction Stop).$Name } catch { return $Default }
}

function Set-KeepAwake {
    # Hindrar datorn från att gå i viloläge medan uppdateringar installeras.
    try {
        Add-Type -Namespace AutoWU -Name Power -MemberDefinition @'
[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);
'@ -ErrorAction SilentlyContinue
        [void][AutoWU.Power]::SetThreadExecutionState([uint32]2147483649)  # ES_CONTINUOUS | ES_SYSTEM_REQUIRED
    } catch { Write-Log "Kunde inte blockera viloläge: $($_.Exception.Message)" }
}

function Test-OobeInProgress {
    # Sant så länge Windows inte har slutfört OOBE (första uppstarten).
    try {
        $state = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State' -Name ImageState -ErrorAction Stop).ImageState
        if ($state -and $state -ne 'IMAGE_STATE_COMPLETE') { return $true }
    } catch { }
    try {
        if ((Get-ItemProperty 'HKLM:\SYSTEM\Setup' -Name OOBEInProgress -ErrorAction Stop).OOBEInProgress -eq 1) { return $true }
    } catch { }
    return $false
}

function Test-UserLoggedOn {
    return [bool](Get-Process -Name explorer -ErrorAction SilentlyContinue)
}

function Wait-ForInternet {
    # Under OOBE väntar vi utan tidsgräns - det finns ingen inloggning som kan starta om försöket.
    $oobe = Test-OobeInProgress
    $deadline = (Get-Date).AddMinutes($NetworkWaitMinutes)
    $logged = $false
    while ($oobe -or (Get-Date) -lt $deadline) {
        try {
            $r = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 15
            if ($r.Content -like 'Microsoft Connect Test*') { return $true }
        } catch { }
        if (-not $logged) { Write-Log 'Ingen internetanslutning ännu, väntar...'; $logged = $true }
        Start-Sleep -Seconds 30
    }
    return $false
}

function Test-WsusManaged {
    try {
        $v = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' -Name UseWUServer -ErrorAction Stop).UseWUServer
        return ($v -eq 1)
    } catch { return $false }
}

function Test-RebootPending {
    try {
        if ((New-Object -ComObject Microsoft.Update.SystemInfo).RebootRequired) { return $true }
    } catch { }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { return $true }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { return $true }
    return $false
}

function Restart-ForUpdates {
    $round = [int](Get-State 'Round' 0) + 1
    Set-State 'Round' $round
    Set-State 'Status' 'Running'

    if (Test-UserLoggedOn) {
        $delay = [Math]::Max(60, $RebootDelayMinutes * 60)
        $msg = "Windows-uppdateringar installeras på datorn. Datorn startas om automatiskt om $([int]($delay/60)) minuter. Spara ditt arbete."
    } else {
        $delay = 30
        $msg = 'Windows-uppdateringar installeras. Datorn startas om.'
    }
    Write-Log "Omstart $round av max $MaxRounds om $delay sekunder."
    & shutdown.exe /r /t $delay /c $msg /d p:2:17 | Out-Null
}

function Complete-Process {
    param([string]$Status = 'Completed')
    Write-Log "Klar. Status: $Status"
    Set-State 'Status' $Status
    Set-State 'Finished' (Get-Date -Format 's')
    try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop; Write-Log 'Schemalagd aktivitet borttagen.' } catch { }
    try { Remove-Item -LiteralPath $ScriptCopy -Force -ErrorAction Stop } catch { }

    if ($Status -eq 'Completed' -and -not $NoShutdownWhenDone -and (Test-OobeInProgress) -and -not (Test-UserLoggedOn)) {
        Write-Log 'Körs under OOBE - stänger av datorn om 60 sekunder. Datorn är klar att lämnas ut.'
        & shutdown.exe /s /t 60 /c 'Alla Windows-uppdateringar är installerade. Datorn stängs av.' /d p:2:17 | Out-Null
    }
}

function Register-MicrosoftUpdate {
    try {
        $sm = New-Object -ComObject Microsoft.Update.ServiceManager
        $registered = $false
        foreach ($s in $sm.Services) { if ($s.ServiceID -eq $MicrosoftUpdateServiceId) { $registered = $true } }
        if (-not $registered) {
            # 7 = AllowPendingRegistration + AllowOnlineRegistration + RegisterServiceWithAU
            [void]$sm.AddService2($MicrosoftUpdateServiceId, 7, '')
            Write-Log 'Microsoft Update (andra Microsoft-produkter) aktiverat.'
        }
        return $true
    } catch {
        Write-Log "Kunde inte aktivera Microsoft Update: $($_.Exception.Message)"
        return $false
    }
}

# --------------------------------------------------------------------------------------------
# Windows Update
# --------------------------------------------------------------------------------------------
function New-WUSession {
    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'AutoWindowsUpdate'
    return $session
}

function Get-AvailableUpdates {
    param($Session, [bool]$UseMicrosoftUpdate)

    $searcher = $Session.CreateUpdateSearcher()
    if ($UseMicrosoftUpdate) {
        $searcher.ServerSelection = 3          # ssOthers
        $searcher.ServiceID = $MicrosoftUpdateServiceId
    }

    $criteria = 'IsInstalled=0 and IsHidden=0'
    if ($SkipDrivers) { $criteria += " and Type='Software'" }

    Write-Log "Söker efter uppdateringar ($criteria)..."
    $result = $searcher.Search($criteria)

    $list = @()
    foreach ($u in $result.Updates) {
        if (-not $IncludeOptionalUpdates -and $u.BrowseOnly) { continue }
        if (-not $IncludeFeatureUpdates) {
            $isUpgrade = $false
            foreach ($c in $u.Categories) { if ($c.CategoryID -eq $UpgradesCategoryId) { $isUpgrade = $true } }
            if ($isUpgrade) { Write-Log "Hoppar över funktionsuppdatering: $($u.Title)"; continue }
        }
        if ($u.InstallationBehavior.CanRequestUserInput) { Write-Log "Hoppar över interaktiv uppdatering: $($u.Title)"; continue }
        $list += $u
    }
    return ,$list
}

function Invoke-WithRetry {
    param([scriptblock]$Action, [string]$What)
    for ($i = 1; $i -le 5; $i++) {
        try { return (& $Action) }
        catch {
            $hr = '0x{0:X8}' -f $_.Exception.HResult
            # 0x80240016 = WU_E_OPERATIONINPROGRESS (Windows Update är upptaget med något annat)
            if ($hr -eq '0x80240016' -and $i -lt 5) {
                Write-Log "$What`: Windows Update är upptaget, försöker igen om 60 s ($i/5)."
                Start-Sleep -Seconds 60
            } else { throw }
        }
    }
}

function Install-Updates {
    param($Session, $Updates)

    $installedCount = 0
    $rebootRequired = $false
    $n = 0

    foreach ($u in $Updates) {
        $n++
        $title = $u.Title
        Write-Log "[$n/$($Updates.Count)] $title"
        try {
            if (-not $u.EulaAccepted) { $u.AcceptEula() }

            $coll = New-Object -ComObject Microsoft.Update.UpdateColl
            [void]$coll.Add($u)

            if (-not $u.IsDownloaded) {
                $dl = $Session.CreateUpdateDownloader()
                $dl.Updates = $coll
                $dlResult = Invoke-WithRetry -What 'Nedladdning' -Action { $dl.Download() }
                if ($dlResult.ResultCode -ne 2 -and -not $u.IsDownloaded) {
                    Write-Log ("    Nedladdning misslyckades (ResultCode {0}, HResult 0x{1:X8})" -f $dlResult.ResultCode, $dlResult.HResult)
                    continue
                }
            }

            $inst = $Session.CreateUpdateInstaller()
            $inst.ForceQuiet = $true
            $inst.Updates = $coll
            $res = Invoke-WithRetry -What 'Installation' -Action { $inst.Install() }

            switch ($res.ResultCode) {
                2 { Write-Log '    Installerad.'; $installedCount++ }
                3 { Write-Log '    Installerad med varningar.'; $installedCount++ }
                default { Write-Log ("    Misslyckades (ResultCode {0}, HResult 0x{1:X8})" -f $res.ResultCode, $res.HResult) }
            }
            if ($res.RebootRequired) { $rebootRequired = $true }
        } catch {
            Write-Log ("    Fel: {0} (0x{1:X8})" -f $_.Exception.Message, $_.Exception.HResult)
        }
    }

    return [pscustomobject]@{ Installed = $installedCount; RebootRequired = $rebootRequired }
}

# --------------------------------------------------------------------------------------------
# Lägen
# --------------------------------------------------------------------------------------------
function Invoke-Setup {
    Write-Log '=== Installation från provisioneringspaket ==='
    New-Item -ItemType Directory -Path $BaseDir -Force | Out-Null
    if ($PSCommandPath -ne $ScriptCopy) { Copy-Item -LiteralPath $PSCommandPath -Destination $ScriptCopy -Force }

    Set-State 'Round' 0
    Set-State 'Status' 'Pending'
    Set-State 'Started' (Get-Date -Format 's')

    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$ScriptCopy`"", '-Run',
                 '-MaxRounds', $MaxRounds, '-RebootDelayMinutes', $RebootDelayMinutes, '-NetworkWaitMinutes', $NetworkWaitMinutes)
    if ($SkipDrivers)            { $argList += '-SkipDrivers' }
    if ($SkipMicrosoftUpdate)    { $argList += '-SkipMicrosoftUpdate' }
    if ($IncludeFeatureUpdates)  { $argList += '-IncludeFeatureUpdates' }
    if ($IncludeOptionalUpdates) { $argList += '-IncludeOptionalUpdates' }
    if ($NoShutdownWhenDone)     { $argList += '-NoShutdownWhenDone' }

    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $action = New-ScheduledTaskAction -Execute $ps -Argument ($argList -join ' ')

    $tStartup = New-ScheduledTaskTrigger -AtStartup
    $tStartup.Delay = 'PT1M'
    $tLogon = New-ScheduledTaskTrigger -AtLogOn
    # Första körningen startar två minuter efter att paketet installerats, så att resten av
    # provisioneringspaketet hinner bli klart innan en eventuell omstart.
    $tOnce = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2)

    $principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
                    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($tStartup, $tLogon, $tOnce) `
        -Principal $principal -Settings $settings -Description 'Installerar alla Windows-uppdateringar och tar sedan bort sig själv.' -Force | Out-Null

    Write-Log "Schemalagd aktivitet '$TaskName' registrerad. Uppdateringar startar om ca 2 minuter."
}

function Invoke-Worker {
    $mutex = New-Object System.Threading.Mutex($false, 'Global\AutoWindowsUpdate')
    $owned = $false
    try { $owned = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Write-Log 'En annan instans körs redan, avslutar.'; return }

    try {
        Write-Log '=== Startar uppdateringskörning ==='
        Set-State 'Status' 'Running'
        Set-KeepAwake

        $round = [int](Get-State 'Round' 0)
        if ($round -ge $MaxRounds) {
            Write-Log "Max antal omstarter ($MaxRounds) uppnått."
            Complete-Process -Status 'StoppedMaxRounds'
            return
        }

        if (Test-RebootPending) {
            Write-Log 'En omstart väntar redan, startar om först.'
            Restart-ForUpdates
            return
        }

        if (-not (Wait-ForInternet)) {
            Write-Log "Ingen internetanslutning efter $NetworkWaitMinutes minuter. Försöker igen vid nästa uppstart/inloggning."
            return
        }

        $useMU = $false
        if (-not $SkipMicrosoftUpdate) {
            if (Test-WsusManaged) {
                Write-Log 'Datorn är konfigurerad mot WSUS - använder den konfigurerade uppdateringskällan.'
            } else {
                $useMU = Register-MicrosoftUpdate
            }
        }

        $session = New-WUSession

        # Flera sökningar i samma körning: vissa uppdateringar (t.ex. servicing stack)
        # gör att nya uppdateringar blir tillgängliga utan omstart.
        for ($pass = 1; $pass -le 3; $pass++) {
            $updates = Get-AvailableUpdates -Session $session -UseMicrosoftUpdate $useMU
            Write-Log "Hittade $($updates.Count) uppdatering(ar)."

            if ($updates.Count -eq 0) {
                if (Test-RebootPending) { Restart-ForUpdates; return }
                Complete-Process -Status 'Completed'
                return
            }

            $result = Install-Updates -Session $session -Updates $updates

            if ($result.RebootRequired -or (Test-RebootPending)) {
                Restart-ForUpdates
                return
            }
            if ($result.Installed -eq 0) {
                Write-Log 'Inga uppdateringar kunde installeras i denna omgång.'
                if (Test-OobeInProgress) { Write-Log 'OOBE pågår - startar om och försöker igen.'; Restart-ForUpdates; return }
                Write-Log 'Försöker igen vid nästa uppstart/inloggning.'
                $round = [int](Get-State 'Round' 0) + 1
                Set-State 'Round' $round
                return
            }
        }
        if ((Test-OobeInProgress) -and -not (Test-UserLoggedOn)) {
            Write-Log 'Fler uppdateringar kan finnas - startar om och fortsätter.'
            Restart-ForUpdates
        } else {
            Write-Log 'Fler uppdateringar kan finnas - fortsätter vid nästa uppstart/inloggning.'
        }
    } catch {
        Write-Log ("Oväntat fel: {0} (0x{1:X8})" -f $_.Exception.Message, $_.Exception.HResult)
        if ((Test-OobeInProgress) -and -not (Test-UserLoggedOn)) {
            Write-Log 'OOBE pågår - startar om och försöker igen.'
            try { Restart-ForUpdates } catch { }
        }
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# --------------------------------------------------------------------------------------------
# Start
# --------------------------------------------------------------------------------------------
try {
    if ($Cleanup) {
        Complete-Process -Status 'Cancelled'
    } elseif ($Run) {
        Invoke-Worker
    } else {
        Invoke-Setup
    }
    exit 0
} catch {
    Write-Log ("Fel: {0}" -f $_.Exception.Message)
    exit 1
}
