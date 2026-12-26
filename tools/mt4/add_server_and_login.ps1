# PROTOTYPE ONLY - not wired into the workflow, not tested on a runner.
# Automates MT4 "File > Open an Account" -> Add new broker search to add
# the user's EXISTING server (typing broker name or host:port and Scan
# makes the terminal generate config\<Server>.srv), then logs in with
# existing credentials from env. No new account is created.
# Env: MT4_DEMO_LOGIN / MT4_DEMO_PASSWORD / MT4_DEMO_SERVER (exact server
# name), optional MT4_SERVER_SEARCH (broker company name or host:port to
# type in the search box; defaults to the server name).
# Secrets are never echoed; only lengths / stage markers are printed.
# MUST-VERIFY on first runner use: menu item order, wizard control
# names/order, list item selection. Run with -DumpTree first to print
# the UIA tree (names/types only) for pinning selectors.
param(
  [string]$TerminalDir = "C:\MT4",
  [int]$TimeoutSec = 240,
  [switch]$DumpTree
)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

$login    = $env:MT4_DEMO_LOGIN
$password = $env:MT4_DEMO_PASSWORD
$server   = $env:MT4_DEMO_SERVER
$search   = if ($env:MT4_SERVER_SEARCH) { $env:MT4_SERVER_SEARCH } else { $server }
if (-not $login -or -not $password -or -not $server) {
  throw "MT4_DEMO_LOGIN/PASSWORD/SERVER env required"
}
$srvPath = Join-Path $TerminalDir "config\$server.srv"
if (Test-Path $srvPath) {
  Write-Host "STAGE srv already-present server=$server"
  return
}

function Find-Window([string]$titlePart, [int]$waitSec) {
  $deadline = (Get-Date).AddSeconds($waitSec)
  while ((Get-Date) -lt $deadline) {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object System.Windows.Automation.PropertyCondition(
      [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
      [System.Windows.Automation.ControlType]::Window)
    foreach ($w in $root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)) {
      if ($w.Current.Name -like "*$titlePart*") { return $w }
    }
    Start-Sleep -Milliseconds 500
  }
  throw "window '$titlePart' not found"
}

function Dump-Tree($el, [int]$depth) {
  if ($depth -gt 4) { return }
  $name = $el.Current.Name
  # Never dump edit values: names/types only.
  Write-Host ("MT4DIAG uia " + ("  " * $depth) +
    "$($el.Current.ControlType.ProgrammaticName) name='$name'")
  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $child = $walker.GetFirstChild($el)
  while ($child) { Dump-Tree $child ($depth + 1); $child = $walker.GetNextSibling($child) }
}

function Click-Button($win, [string]$label) {
  $cond = New-Object System.Windows.Automation.AndCondition(
    (New-Object System.Windows.Automation.PropertyCondition(
      [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
      [System.Windows.Automation.ControlType]::Button)),
    (New-Object System.Windows.Automation.PropertyCondition(
      [System.Windows.Automation.AutomationElement]::NameProperty, $label)))
  $btn = $win.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
  if (-not $btn) { throw "button '$label' not found" }
  $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}

function Set-EditByIndex($win, [int]$index, [string]$value) {
  $cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Edit)
  $edits = $win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
  if ($edits.Count -le $index) { throw "edit #$index not found ($($edits.Count) edits)" }
  $edits[$index].GetCurrentPattern(
    [System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}

# 1. Main window -> File > Open an Account. Menu order MUST be verified
#    from a runner UIA dump; Alt+F then arrow keys is brittle.
$main = Find-Window "MetaTrader 4" 60
$main.SetFocus()
[System.Windows.Forms.SendKeys]::SendWait("%f")
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait("{DOWN}{DOWN}{ENTER}")
$wiz = Find-Window "Open an Account" 60
if ($DumpTree) { Dump-Tree $wiz 0 }

# 2. Add-new-broker search: type company name or host:port, Scan/Enter.
#    The search edit is the last edit on page 1 in known builds; index
#    MUST be verified. Terminal scans and adds matching servers,
#    generating the .srv file(s) under config\.
Set-EditByIndex $wiz 0 $search
[System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
$deadline = (Get-Date).AddSeconds(60)
while ((Get-Date) -lt $deadline -and -not (Test-Path $srvPath)) {
  Start-Sleep -Seconds 2
}
Write-Host "STAGE srv-after-scan present=$(Test-Path $srvPath) server=$server"

# 3. Select the exact server list item, Next, Existing trade account.
#    List item name contains the server name; verify exact format.
$itemCond = New-Object System.Windows.Automation.PropertyCondition(
  [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
  [System.Windows.Automation.ControlType]::ListItem)
$items = $wiz.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemCond)
$target = $items | Where-Object { $_.Current.Name -like "*$server*" } |
  Select-Object -First 1
if (-not $target) { throw "server '$server' not in scan results ($($items.Count) items)" }
$target.GetCurrentPattern(
  [System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
Click-Button $wiz "Next"
Start-Sleep -Seconds 2
# Radio: "Existing trade account" (name MUST be verified).
$radioCond = New-Object System.Windows.Automation.PropertyCondition(
  [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
  [System.Windows.Automation.ControlType]::RadioButton)
$radios = $wiz.FindAll([System.Windows.Automation.TreeScope]::Descendants, $radioCond)
$existing = $radios | Where-Object { $_.Current.Name -like "*Existing*" } |
  Select-Object -First 1
if ($existing) {
  $existing.GetCurrentPattern(
    [System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
Click-Button $wiz "Next"
Start-Sleep -Seconds 2

# 4. Credentials page: login edit then password edit (order verify).
Set-EditByIndex $wiz 0 $login
Set-EditByIndex $wiz 1 $password
Write-Host "STAGE login-filled login-len=$($login.Length) server=$server"
Click-Button $wiz "Finish"

# 5. Verify: .srv exists; caller checks terminal log for login line.
Start-Sleep -Seconds 10
if (-not (Test-Path $srvPath)) { throw "srv file still missing after wizard" }
Write-Host "STAGE srv-created server=$server bytes=$((Get-Item $srvPath).Length)"
