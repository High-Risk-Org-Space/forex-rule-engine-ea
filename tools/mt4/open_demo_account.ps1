# Automates MT4 "File > Open an Account" wizard to create a
# MetaQuotes-Demo account inside CI (user consented), so the tester
# has a logged-in MT4 account. Wired into mt4-backtest.yml behind
# the create_demo_account dispatch input (default off).
# Registration data comes from env DEMO_REG_NAME / DEMO_REG_EMAIL /
# DEMO_REG_PHONE (repo secrets); nothing is hardcoded and values are
# never echoed. Created credentials are written as JSON to -OutFile
# (outside the repo); the workflow step reads it, masks every value
# with ::add-mask::, exports MT4_DEMO_* via GITHUB_ENV and deletes
# the file. Requires an interactive desktop (windows-latest has one)
# and the terminal already running with its main window visible.
# MUST-VERIFY on first runner use: menu item order, wizard page
# order, edit-field indices, button/radio/list-item names. On any
# failure the script prints the failed stage plus a redacted UIA
# tree dump (control types + names; Edit/Text names redacted so
# personal data and credentials cannot leak) to pin selectors.
param(
  [string]$TerminalDir = "C:\MT4",
  [string]$OutFile = "$env:RUNNER_TEMP\mt4-demo-creds.json",
  [int]$TimeoutSec = 300,
  [switch]$DumpTree
)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

$name  = $env:DEMO_REG_NAME
$email = $env:DEMO_REG_EMAIL
$phone = $env:DEMO_REG_PHONE
if (-not $name -or -not $email) {
  throw "ERROR: DEMO_REG_NAME/DEMO_REG_EMAIL env required (repo secrets)"
}
Write-Host "STAGE demo-reg data name-len=$($name.Length) email-len=$($email.Length) phone=$(if ($phone) {'set'} else {'absent'})"

$script:stage = "init"
$script:deadline = (Get-Date).AddSeconds($TimeoutSec)
$script:wiz = $null

function Assert-TimeLeft {
  if ((Get-Date) -gt $script:deadline) {
    throw "overall timeout ${TimeoutSec}s at stage=$script:stage"
  }
}

function Find-Window([string]$titlePart, [int]$waitSec) {
  $until = (Get-Date).AddSeconds($waitSec)
  while ((Get-Date) -lt $until) {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition(
      [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
      [System.Windows.Automation.ControlType]::Window)
    foreach ($w in $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)) {
      if ($w.Current.Name -like "*$titlePart*") { return $w }
    }
    Start-Sleep -Milliseconds 500
  }
  return $null
}

function Dump-Tree($el, [int]$depth) {
  if (-not $el -or $depth -gt 5) { return }
  $type = $el.Current.ControlType
  # Edit/Text element names can carry typed values or the issued
  # credentials; redact them. Button/radio/list/check/window names
  # are UI labels and safe to print for selector pinning.
  $label = if ($type -eq [System.Windows.Automation.ControlType]::Edit -or
               $type -eq [System.Windows.Automation.ControlType]::Text) {
    "<redacted>"
  } else { $el.Current.Name }
  Write-Host ("MT4DIAG uia " + ("  " * $depth) +
    "$($type.ProgrammaticName) name='$label'")
  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $child = $walker.GetFirstChild($el)
  while ($child) { Dump-Tree $child ($depth + 1); $child = $walker.GetNextSibling($child) }
}

function Find-ByType($win, $controlType) {
  $cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    $controlType)
  return $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
}

function Click-Button($win, [string]$label) {
  $cond = New-Object System.Windows.Automation.AndCondition(
    (New-Object System.Windows.Automation.PropertyCondition(
      [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
      [System.Windows.Automation.ControlType]::Button)),
    (New-Object System.Windows.Automation.PropertyCondition(
      [System.Windows.Automation.AutomationElement]::NameProperty, $label)))
  $btn = $win.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
  if (-not $btn) { throw "button '$label' not found at stage=$script:stage" }
  if (-not $btn.Current.IsEnabled) {
    throw "button '$label' disabled at stage=$script:stage"
  }
  $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Set-Edit($win, [int]$index, [string]$value) {
  $edits = Find-ByType $win ([System.Windows.Automation.ControlType]::Edit)
  if ($edits.Count -le $index) {
    throw "edit #$index not found ($($edits.Count) edits) at stage=$script:stage"
  }
  $edits[$index].SetFocus()
  $edits[$index].GetCurrentPattern(
    [System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}

function Select-RadioLike($win, [string]$namePart) {
  $radios = Find-ByType $win ([System.Windows.Automation.ControlType]::RadioButton)
  $target = $radios | Where-Object { $_.Current.Name -like "*$namePart*" } |
    Select-Object -First 1
  if ($target) {
    $target.GetCurrentPattern(
      [System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    return $true
  }
  return $false
}

try {
  # 1. Wizard may auto-open on a fresh no-account profile; only
  #    drive File > Open an Account if it has not appeared.
  $script:stage = "open-wizard"
  $script:wiz = Find-Window "Open an Account" 10
  if (-not $script:wiz) {
    $main = Find-Window "MetaTrader 4" 60
    if (-not $main) { throw "main window not found" }
    $main.SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait("%f")
    Start-Sleep -Milliseconds 500
    # MUST-VERIFY menu item order on runner (dump on failure shows it).
    [System.Windows.Forms.SendKeys]::SendWait("{DOWN}{DOWN}{ENTER}")
    $script:wiz = Find-Window "Open an Account" 60
    if (-not $script:wiz) { throw "wizard window not found" }
  }
  if ($DumpTree) { Dump-Tree $script:wiz 0 }
  Write-Host "STAGE demo-reg wizard-open"
  Assert-TimeLeft

  # 2. Server search: type MetaQuotes, Enter/Scan, wait for the
  #    MetaQuotes-Demo list item (scan hits demo.metaquotes.net:443
  #    and makes the terminal generate config\MetaQuotes-Demo.srv).
  $script:stage = "server-search"
  Set-Edit $script:wiz 0 "MetaQuotes"
  [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
  $until = (Get-Date).AddSeconds(90)
  $serverItem = $null
  while ((Get-Date) -lt $until -and -not $serverItem) {
    $items = Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::ListItem)
    $serverItem = $items | Where-Object { $_.Current.Name -like "*MetaQuotes-Demo*" } |
      Select-Object -First 1
    if (-not $serverItem) { Start-Sleep -Seconds 2 }
  }
  if (-not $serverItem) { throw "MetaQuotes-Demo not in scan results" }
  $serverItem.GetCurrentPattern(
    [System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
  Write-Host "STAGE demo-reg server-selected"
  Click-Button $script:wiz "Next"
  Start-Sleep -Seconds 2
  Assert-TimeLeft

  # 3. Account type page: "New demo account" radio (usually the
  #    default; select explicitly when present), then Next.
  $script:stage = "account-type"
  if ($DumpTree) { Dump-Tree $script:wiz 0 }
  $picked = Select-RadioLike $script:wiz "demo"
  Write-Host "STAGE demo-reg account-type radio-found=$picked"
  Click-Button $script:wiz "Next"
  Start-Sleep -Seconds 2
  Assert-TimeLeft

  # 4. Personal data form. Field order MUST be confirmed from the
  #    first runner dump: assumed name, email, phone edits in that
  #    order; deposit/leverage/currency controls left at defaults.
  $script:stage = "personal-data"
  if ($DumpTree) { Dump-Tree $script:wiz 0 }
  Set-Edit $script:wiz 0 $name
  Set-Edit $script:wiz 1 $email
  if ($phone) { Set-Edit $script:wiz 2 $phone }
  # Accept terms checkbox if present and not already checked.
  $boxes = Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::CheckBox)
  foreach ($cb in $boxes) {
    $toggle = $cb.GetCurrentPattern(
      [System.Windows.Automation.TogglePattern]::Pattern)
    if ($toggle.Current.ToggleState -ne
        [System.Windows.Automation.ToggleState]::On) { $toggle.Toggle() }
  }
  Write-Host "STAGE demo-reg form-filled checkboxes=$(@($boxes).Count)"
  Click-Button $script:wiz "Next"
  Assert-TimeLeft

  # 5. Credentials page: poll the page text for login/password
  #    (registration round-trip can take a while). Text is scraped
  #    in-memory only; nothing is echoed except lengths.
  $script:stage = "credentials"
  $until = (Get-Date).AddSeconds(120)
  $login = $null; $pass = $null; $server = "MetaQuotes-Demo"
  while ((Get-Date) -lt $until -and (-not $login -or -not $pass)) {
    $texts = @(Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::Text) |
      ForEach-Object { $_.Current.Name })
    $joined = $texts -join "`n"
    $m = [regex]::Match($joined, '(?i)login[:\s]*(\d{5,})')
    if ($m.Success) { $login = $m.Groups[1].Value }
    $m = [regex]::Match($joined, '(?i)(?<!investor )password[:\s]*(\S+)')
    if ($m.Success) { $pass = $m.Groups[1].Value }
    $m = [regex]::Match($joined, '(?i)server[:\s]*([\w.\-]+)')
    if ($m.Success) { $server = $m.Groups[1].Value }
    if (-not $login -or -not $pass) { Start-Sleep -Seconds 3 }
  }
  if (-not $login -or -not $pass) {
    throw "credentials not found on wizard page"
  }
  @{ login = $login; password = $pass; server = $server } |
    ConvertTo-Json | Set-Content -Path $OutFile -Encoding ascii
  Write-Host "STAGE demo-account created login-len=$($login.Length) password-len=$($pass.Length) server=$server"
  Click-Button $script:wiz "Finish"
  Start-Sleep -Seconds 5

  # 6. Verify the terminal generated the server file; the tester
  #    config step relies on config\<Server>.srv existing.
  $script:stage = "verify-srv"
  $srvPath = Join-Path $TerminalDir "config\$server.srv"
  $until = (Get-Date).AddSeconds(30)
  while ((Get-Date) -lt $until -and -not (Test-Path $srvPath)) {
    Start-Sleep -Seconds 2
  }
  Write-Host "STAGE demo-reg srv present=$(Test-Path $srvPath) server=$server"
} catch {
  Write-Host "STAGE demo-account failed stage=$script:stage error=$($_.Exception.Message)"
  if ($script:wiz) { Dump-Tree $script:wiz 0 }
  throw
}
