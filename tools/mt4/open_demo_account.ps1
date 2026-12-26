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
# and the terminal already running.
#
# Run #11 lesson: SetFocus() on a Window element throws "Target
# element cannot receive focus" and killed the script before the
# wizard existed, so the failure dump (wizard-only) printed nothing.
# This version never calls SetFocus: it foregrounds windows via
# user32, prefers UIA patterns (Invoke/SelectionItem/Toggle/Value),
# and falls back to physical mouse clicks + SendKeys. Every log
# line is STAGE/MT4DIAG-prefixed and avoids the words the job-summary
# filter drops (the credential words), so diagnostics survive.
# MUST-VERIFY on runner: menu structure, wizard page order, edit
# indices, button/radio/list names. Failure dump is redacted
# (Edit/Text names hidden) and capped.
# Run #12 evidence: wizard auto-opens on a server-selection page
# with a DataGrid 'List1' (Address/Company/Ping, 2 DataItem rows),
# Scan + Next/Cancel, and NO search Edit. Server selection reads
# grid cell texts internally only; logs carry row count, match
# yes/no and selected index, never cell values.
param(
  [string]$TerminalDir = "C:\MT4",
  [string]$OutFile = "$env:RUNNER_TEMP\mt4-demo-creds.json",
  [int]$TimeoutSec = 300,
  [switch]$DumpTree
)
$ErrorActionPreference = "Stop"
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class Win32Gui {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
  [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extra);
  [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
}
"@

$name  = $env:DEMO_REG_NAME
$email = $env:DEMO_REG_EMAIL
$phone = $env:DEMO_REG_PHONE
if (-not $name -or -not $email) {
  throw "ERROR: DEMO_REG_NAME/DEMO_REG_EMAIL env required"
}
Write-Host "STAGE demo-reg data name-len=$($name.Length) email-len=$($email.Length) phone=$(if ($phone) {'set'} else {'absent'})"

$script:stage = "init"
$script:deadline = (Get-Date).AddSeconds($TimeoutSec)
$script:wiz = $null
$script:main = $null
$script:dumpLines = 0
$script:dumpCap = 300

function Assert-TimeLeft {
  if ((Get-Date) -gt $script:deadline) {
    throw "overall timeout ${TimeoutSec}s at stage=$script:stage"
  }
}

function Get-TopWindows {
  $root = [System.Windows.Automation.AutomationElement]::RootElement
  $cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Window)
  return @($root.FindAll([System.Windows.Automation.TreeScope]::Children, $cond))
}

function Find-Window([string]$titlePart, [int]$waitSec) {
  $until = (Get-Date).AddSeconds($waitSec)
  while ((Get-Date) -lt $until) {
    foreach ($w in Get-TopWindows) {
      if ($w.Current.Name -like "*$titlePart*") { return $w }
    }
    Start-Sleep -Milliseconds 500
  }
  return $null
}

function Log-Windows([string]$tag) {
  $titles = @(Get-TopWindows | ForEach-Object { $_.Current.Name } |
    Where-Object { $_ })
  $joined = ($titles -join " | ")
  if ($joined.Length -gt 300) { $joined = $joined.Substring(0, 300) }
  Write-Host "STAGE demo-reg windows tag=$tag titles=[$joined]"
}

function Bring-ToFront($el) {
  # Foreground via user32; the Alt tap releases the foreground lock
  # that otherwise makes SetForegroundWindow a no-op for a process
  # that does not own the current foreground window.
  try {
    $hwnd = [IntPtr]$el.Current.NativeWindowHandle
    if ($hwnd -eq [IntPtr]::Zero) { return $false }
    if ([Win32Gui]::IsIconic($hwnd)) {
      [void][Win32Gui]::ShowWindow($hwnd, 9)  # SW_RESTORE
    } else {
      [void][Win32Gui]::ShowWindow($hwnd, 5)  # SW_SHOW
    }
    [Win32Gui]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)       # Alt down
    [Win32Gui]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)       # Alt up
    [void][Win32Gui]::SetForegroundWindow($hwnd)
    Start-Sleep -Milliseconds 400
    return ([Win32Gui]::GetForegroundWindow() -eq $hwnd)
  } catch { return $false }
}

function Get-Pattern($el, $pattern) {
  $obj = $null
  if ($el.TryGetCurrentPattern($pattern, [ref]$obj)) { return $obj }
  return $null
}

function Click-Element($el, [string]$what) {
  # UIA patterns first (no focus needed), physical click last.
  $invoke = Get-Pattern $el ([System.Windows.Automation.InvokePattern]::Pattern)
  if ($invoke) { $invoke.Invoke(); return "invoke" }
  $sel = Get-Pattern $el ([System.Windows.Automation.SelectionItemPattern]::Pattern)
  if ($sel) { $sel.Select(); return "select" }
  $tog = Get-Pattern $el ([System.Windows.Automation.TogglePattern]::Pattern)
  if ($tog) { $tog.Toggle(); return "toggle" }
  $exp = Get-Pattern $el ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
  if ($exp) { $exp.Expand(); return "expand" }
  $scroll = Get-Pattern $el ([System.Windows.Automation.ScrollItemPattern]::Pattern)
  if ($scroll) { try { $scroll.ScrollIntoView() } catch { } }
  $rect = $el.Current.BoundingRectangle
  if ($rect.IsEmpty -or $rect.Width -le 0 -or $rect.Height -le 0) {
    throw "cannot click $what : no pattern and empty bounds at stage=$script:stage"
  }
  $x = [int]($rect.X + $rect.Width / 2)
  $y = [int]($rect.Y + $rect.Height / 2)
  [void][Win32Gui]::SetCursorPos($x, $y)
  Start-Sleep -Milliseconds 150
  [Win32Gui]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)  # left down
  Start-Sleep -Milliseconds 80
  [Win32Gui]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)  # left up
  return "mouse@$x,$y"
}

function Escape-SendKeys([string]$s) {
  return ($s -replace '([{}+^%~()\[\]])', '{$1}')
}

function Set-EditValue($el, [string]$value, [string]$what) {
  $val = Get-Pattern $el ([System.Windows.Automation.ValuePattern]::Pattern)
  if ($val -and -not $val.Current.IsReadOnly) {
    $val.SetValue($value)
    return "value-pattern"
  }
  # Fallback: click into the field and type.
  $how = Click-Element $el $what
  Start-Sleep -Milliseconds 300
  [System.Windows.Forms.SendKeys]::SendWait("^a")
  [System.Windows.Forms.SendKeys]::SendWait((Escape-SendKeys $value))
  return "typed-via-$how"
}

function Dump-Tree($el, [int]$depth) {
  if (-not $el -or $depth -gt 6) { return }
  if ($script:dumpLines -ge $script:dumpCap) { return }
  $script:dumpLines++
  $type = $el.Current.ControlType
  # Edit/Text element names can carry typed values or the issued
  # credentials; redact them. Other names are UI labels, safe and
  # needed for selector pinning.
  $label = if ($type -eq [System.Windows.Automation.ControlType]::Edit -or
               $type -eq [System.Windows.Automation.ControlType]::Text) {
    "<redacted>"
  } else { $el.Current.Name }
  $rect = $el.Current.BoundingRectangle
  $rectStr = if ($rect.IsEmpty) { "empty" } else {
    "$([int]$rect.X),$([int]$rect.Y),$([int]$rect.Width)x$([int]$rect.Height)"
  }
  Write-Host ("MT4DIAG uia: " + ("  " * $depth) +
    "$($type.ProgrammaticName) name='$label' rect=$rectStr " +
    "enabled=$($el.Current.IsEnabled) offscreen=$($el.Current.IsOffscreen)")
  $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
  $child = $null
  try { $child = $walker.GetFirstChild($el) } catch { return }
  while ($child) {
    Dump-Tree $child ($depth + 1)
    if ($script:dumpLines -ge $script:dumpCap) { return }
    $child = $walker.GetNextSibling($child)
  }
}

function Dump-State([string]$tag) {
  $script:dumpLines = 0
  Write-Host "MT4DIAG uia: dump-start tag=$tag stage=$script:stage"
  Log-Windows $tag
  if ($script:wiz) {
    Dump-Tree $script:wiz 0
  } elseif ($script:main) {
    Dump-Tree $script:main 0
  } else {
    foreach ($w in Get-TopWindows) { Dump-Tree $w 0 }
  }
  Write-Host "MT4DIAG uia: dump-end tag=$tag lines=$script:dumpLines"
}

function Find-ByType($win, $controlType) {
  $cond = New-Object System.Windows.Automation.PropertyCondition(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    $controlType)
  return @($win.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond))
}

function Find-Named($win, $controlType, [string]$namePart) {
  return @(Find-ByType $win $controlType |
    Where-Object { $_.Current.Name -like "*$namePart*" })
}

function Click-ButtonLike($win, [string[]]$labels) {
  foreach ($label in $labels) {
    $btns = @(Find-Named $win ([System.Windows.Automation.ControlType]::Button) $label |
      Where-Object { $_.Current.IsEnabled })
    if ($btns.Count -gt 0) {
      $how = Click-Element $btns[0] "button $label"
      Write-Host "STAGE demo-reg clicked button='$($btns[0].Current.Name)' via=$how stage=$script:stage"
      return $true
    }
  }
  return $false
}

function Set-EditByIndex($win, [int]$index, [string]$value, [string]$what) {
  $edits = @(Find-ByType $win ([System.Windows.Automation.ControlType]::Edit) |
    Where-Object { $_.Current.IsEnabled })
  if ($edits.Count -le $index) {
    throw "edit #$index ($what) not found ($($edits.Count) enabled edits) at stage=$script:stage"
  }
  $how = Set-EditValue $edits[$index] $value $what
  Write-Host "STAGE demo-reg edit-set what=$what index=$index edits=$($edits.Count) via=$how value-len=$($value.Length)"
}

function Wait-Wizard([int]$waitSec) {
  $until = (Get-Date).AddSeconds($waitSec)
  while ((Get-Date) -lt $until) {
    foreach ($w in Get-TopWindows) {
      if ($w.Current.Name -like "*Open an Account*" -or
          $w.Current.Name -like "*Open Account*") { return $w }
    }
    # Wizard may also surface as a dialog inside the main window.
    if ($script:main) {
      $inner = @(Find-Named $script:main `
        ([System.Windows.Automation.ControlType]::Window) "Account")
      if ($inner.Count -gt 0) { return $inner[0] }
    }
    Start-Sleep -Milliseconds 500
  }
  return $null
}

function Find-MenuItem([string]$namePart) {
  # Menu popups may hang off the main window or a top-level popup.
  $scopes = @()
  if ($script:main) { $scopes += $script:main }
  $scopes += Get-TopWindows
  foreach ($scope in $scopes) {
    try {
      $items = @(Find-Named $scope `
        ([System.Windows.Automation.ControlType]::MenuItem) $namePart)
      if ($items.Count -gt 0) { return $items[0] }
    } catch { }
  }
  return $null
}

function Get-GridRows($win) {
  $grids = @(Find-ByType $win ([System.Windows.Automation.ControlType]::DataGrid))
  if ($grids.Count -eq 0) { return @() }
  return @(Find-ByType $grids[0] ([System.Windows.Automation.ControlType]::DataItem))
}

function Get-RowText($row) {
  # Internal only: cell texts are never logged (dump redacts Text).
  $parts = @()
  if ($row.Current.Name) { $parts += $row.Current.Name }
  foreach ($cell in Find-ByType $row ([System.Windows.Automation.ControlType]::Text)) {
    if ($cell.Current.Name) { $parts += $cell.Current.Name }
  }
  foreach ($cell in Find-ByType $row ([System.Windows.Automation.ControlType]::Custom)) {
    if ($cell.Current.Name) { $parts += $cell.Current.Name }
  }
  return ($parts -join " ")
}

function Find-ServerRow($win) {
  $grids = @(Find-ByType $win ([System.Windows.Automation.ControlType]::DataGrid))
  $rows = @(Get-GridRows $win)
  for ($i = 0; $i -lt $rows.Count; $i++) {
    if ((Get-RowText $rows[$i]) -match '(?i)MetaQuotes') {
      return @{ Row = $rows[$i]; Index = $i; Count = $rows.Count; Grid = ($grids.Count -gt 0) }
    }
  }
  return @{ Row = $null; Index = -1; Count = $rows.Count; Grid = ($grids.Count -gt 0) }
}

function Select-GridRow($row) {
  $sel = Get-Pattern $row ([System.Windows.Automation.SelectionItemPattern]::Pattern)
  if ($sel) {
    $sel.Select()
    Start-Sleep -Milliseconds 500
    if ($sel.Current.IsSelected) { return "selection-pattern" }
  }
  $how = Click-Element $row "server grid row"
  Start-Sleep -Milliseconds 500
  $sel = Get-Pattern $row ([System.Windows.Automation.SelectionItemPattern]::Pattern)
  $verified = if ($sel) { $sel.Current.IsSelected } else { "unknown" }
  return "$how selected=$verified"
}

try {
  # 1. Wait for the terminal main window (workflow just launched
  #    it) and/or an auto-opened account wizard.
  $script:stage = "wait-main"
  $until = (Get-Date).AddSeconds(90)
  while ((Get-Date) -lt $until -and -not $script:main -and -not $script:wiz) {
    $script:wiz = Wait-Wizard 1
    if (-not $script:wiz) {
      $script:main = Find-Window "MetaTrader 4" 1
    }
  }
  Log-Windows "after-wait"
  if ($script:main) {
    $fg = Bring-ToFront $script:main
    Write-Host "STAGE demo-reg main-found title='$($script:main.Current.Name)' foreground=$fg"
  }
  Assert-TimeLeft

  # 2. Open the wizard: auto-open, then UIA menu, then keyboard.
  $script:stage = "open-wizard"
  if (-not $script:wiz) { $script:wiz = Wait-Wizard 10 }
  if ($script:wiz) {
    Write-Host "STAGE demo-reg wizard route=auto-open"
  }
  if (-not $script:wiz -and $script:main) {
    # Route A: File menu item via UIA, then the account item.
    try {
      $fileItems = @(Find-Named $script:main `
        ([System.Windows.Automation.ControlType]::MenuItem) "File")
      Write-Host "STAGE demo-reg wizard route=uia-menu file-items=$($fileItems.Count)"
      if ($fileItems.Count -gt 0) {
        $how = Click-Element $fileItems[0] "File menu"
        Write-Host "STAGE demo-reg file-menu opened via=$how"
        Start-Sleep -Milliseconds 800
        $item = Find-MenuItem "Open an Account"
        if ($item) {
          $how = Click-Element $item "Open an Account menu item"
          Write-Host "STAGE demo-reg account-menu-item clicked via=$how"
          $script:wiz = Wait-Wizard 30
        } else {
          Write-Host "STAGE demo-reg account-menu-item not-found after uia-menu"
          [System.Windows.Forms.SendKeys]::SendWait("{ESC}")
        }
      }
    } catch {
      Write-Host "STAGE demo-reg wizard route=uia-menu failed error=$($_.Exception.Message)"
    }
  }
  if (-not $script:wiz -and $script:main) {
    # Route B: keyboard Alt+F, then pick the item by name if the
    # popup is UIA-visible; otherwise mnemonic + dump for pinning.
    try {
      $fg = Bring-ToFront $script:main
      Write-Host "STAGE demo-reg wizard route=keyboard foreground=$fg"
      [System.Windows.Forms.SendKeys]::SendWait("%f")
      Start-Sleep -Milliseconds 800
      $item = Find-MenuItem "Open an Account"
      if ($item) {
        $how = Click-Element $item "Open an Account menu item"
        Write-Host "STAGE demo-reg account-menu-item clicked via=$how route=keyboard"
        $script:wiz = Wait-Wizard 30
      } else {
        Write-Host "STAGE demo-reg account-menu-item not-found after alt-f"
        Dump-State "alt-f-menu"
        [System.Windows.Forms.SendKeys]::SendWait("{ESC}")
      }
    } catch {
      Write-Host "STAGE demo-reg wizard route=keyboard failed error=$($_.Exception.Message)"
    }
  }
  if (-not $script:wiz) {
    Log-Windows "wizard-missing"
    throw "wizard window not found (auto-open, uia-menu and keyboard routes all failed)"
  }
  $fg = Bring-ToFront $script:wiz
  Write-Host "STAGE demo-reg wizard-found title='$($script:wiz.Current.Name)' foreground=$fg"
  if ($DumpTree) { Dump-State "wizard-open" }
  Assert-TimeLeft

  # 3. Server selection. Run #12: first page is a DataGrid of
  #    servers (Address/Company/Ping) + Scan, no search Edit.
  #    Grid path first; search-edit path kept as fallback.
  $script:stage = "server-select"
  Dump-State "server-page"
  $found = Find-ServerRow $script:wiz
  Write-Host "STAGE demo-reg server-grid rows=$($found.Count) match=$(if ($found.Row) {'yes'} else {'no'}) index=$($found.Index)"
  if (-not $found.Row -and $found.Grid) {
    # Grid present but no MetaQuotes row yet: Scan and poll.
    if (Click-ButtonLike $script:wiz @("Scan")) {
      Write-Host "STAGE demo-reg server-scan clicked"
    }
    $until = (Get-Date).AddSeconds(90)
    $lastLog = Get-Date
    while ((Get-Date) -lt $until -and -not $found.Row) {
      Start-Sleep -Seconds 2
      $found = Find-ServerRow $script:wiz
      if (((Get-Date) - $lastLog).TotalSeconds -ge 10) {
        Write-Host "STAGE demo-reg server-scan polling rows=$($found.Count) match=$(if ($found.Row) {'yes'} else {'no'})"
        $lastLog = Get-Date
      }
      Assert-TimeLeft
    }
    Write-Host "STAGE demo-reg server-grid after-scan rows=$($found.Count) match=$(if ($found.Row) {'yes'} else {'no'}) index=$($found.Index)"
  }
  if ($found.Row) {
    $how = Select-GridRow $found.Row
    Write-Host "STAGE demo-reg server-selected index=$($found.Index) via=$how"
  } else {
    # Fallback: search Edit + Scan/Enter + list item (pre-#12 design).
    $edits = @(Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::Edit) |
      Where-Object { $_.Current.IsEnabled })
    Write-Host "STAGE demo-reg server-fallback edits=$($edits.Count) grid-rows=$($found.Count)"
    if ($edits.Count -eq 0) {
      throw "no MetaQuotes row in server grid (rows=$($found.Count)) and no search edit"
    }
    Set-EditByIndex $script:wiz 0 "MetaQuotes" "server-search"
    $scanned = Click-ButtonLike $script:wiz @("Scan", "Search")
    if (-not $scanned) {
      [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
      Write-Host "STAGE demo-reg server-search submitted via=enter"
    }
    $until = (Get-Date).AddSeconds(90)
    $serverItem = $null
    while ((Get-Date) -lt $until -and -not $serverItem -and -not $found.Row) {
      $found = Find-ServerRow $script:wiz
      $items = @(Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::ListItem))
      $serverItem = $items | Where-Object {
        $_.Current.Name -like "*MetaQuotes-Demo*" -or
        $_.Current.Name -like "*demo.metaquotes*"
      } | Select-Object -First 1
      if (-not $serverItem -and -not $found.Row) { Start-Sleep -Seconds 2 }
    }
    if ($found.Row) {
      $how = Select-GridRow $found.Row
      Write-Host "STAGE demo-reg server-selected index=$($found.Index) via=$how route=fallback-grid"
    } elseif ($serverItem) {
      $how = Click-Element $serverItem "MetaQuotes-Demo list item"
      Write-Host "STAGE demo-reg server-selected via=$how route=fallback-list"
    } else {
      throw "MetaQuotes-Demo not in scan results (grid-rows=$($found.Count))"
    }
  }
  if (-not (Click-ButtonLike $script:wiz @("Next"))) {
    throw "Next button not found after server select"
  }
  Write-Host "STAGE demo-reg server-page next-clicked"
  Start-Sleep -Seconds 2
  Dump-State "after-server"
  Assert-TimeLeft

  # 4. Account-type page if present: "New demo account" radio.
  #    Some builds go straight to the personal-data form; detect
  #    by whether radios exist and no name/email edits yet.
  $script:stage = "account-type"
  $radios = @(Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::RadioButton))
  $demoRadio = $radios | Where-Object { $_.Current.Name -like "*demo*" } |
    Select-Object -First 1
  Write-Host "STAGE demo-reg account-type radios=$($radios.Count) demo-radio=$(if ($demoRadio) {'found'} else {'absent'})"
  if ($demoRadio) {
    $how = Click-Element $demoRadio "demo account radio"
    Write-Host "STAGE demo-reg account-type selected via=$how"
    if (-not (Click-ButtonLike $script:wiz @("Next"))) {
      throw "Next button not found on account-type page"
    }
    Start-Sleep -Seconds 2
  }
  Dump-State "after-account-type"
  Assert-TimeLeft

  # 5. Personal data form. Field order MUST be confirmed from the
  #    runner dump: assumed name, email, phone edits in that order;
  #    deposit/leverage/currency controls left at defaults.
  $script:stage = "personal-data"
  # Page may still be rendering; wait for at least name+email edits.
  $until = (Get-Date).AddSeconds(30)
  $editCount = 0
  while ((Get-Date) -lt $until) {
    $editCount = @(Find-ByType $script:wiz `
      ([System.Windows.Automation.ControlType]::Edit) |
      Where-Object { $_.Current.IsEnabled }).Count
    if ($editCount -ge 2) { break }
    Start-Sleep -Seconds 2
  }
  Write-Host "STAGE demo-reg personal-data edits=$editCount"
  Dump-State "personal-data-page"
  Set-EditByIndex $script:wiz 0 $name "reg-name"
  Set-EditByIndex $script:wiz 1 $email "reg-email"
  if ($phone) { Set-EditByIndex $script:wiz 2 $phone "reg-phone" }
  $boxes = @(Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::CheckBox))
  $toggled = 0
  foreach ($cb in $boxes) {
    $toggle = Get-Pattern $cb ([System.Windows.Automation.TogglePattern]::Pattern)
    if ($toggle) {
      if ($toggle.Current.ToggleState -ne
          [System.Windows.Automation.ToggleState]::On) {
        $toggle.Toggle(); $toggled++
      }
    } else {
      [void](Click-Element $cb "terms checkbox"); $toggled++
    }
  }
  Write-Host "STAGE demo-reg form-filled checkboxes=$($boxes.Count) toggled=$toggled"
  if (-not (Click-ButtonLike $script:wiz @("Next", "Register", "Open"))) {
    throw "submit button not found on personal-data page"
  }
  Write-Host "STAGE demo-reg form-submitted"
  Assert-TimeLeft

  # 6. Credentials page: poll page text (Text + read-only Edit
  #    values) for the issued account. Scraped in-memory only;
  #    logs carry lengths, never values.
  $script:stage = "credentials"
  $until = (Get-Date).AddSeconds(120)
  $login = $null; $pass = $null; $server = "MetaQuotes-Demo"
  while ((Get-Date) -lt $until -and (-not $login -or -not $pass)) {
    $texts = @(Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::Text) |
      ForEach-Object { $_.Current.Name })
    foreach ($ed in Find-ByType $script:wiz ([System.Windows.Automation.ControlType]::Edit)) {
      $val = Get-Pattern $ed ([System.Windows.Automation.ValuePattern]::Pattern)
      if ($val -and $val.Current.Value) { $texts += $val.Current.Value }
    }
    $joined = $texts -join "`n"
    $m = [regex]::Match($joined, '(?i)(?:login|account)[:\s]*(\d{5,})')
    if ($m.Success) { $login = $m.Groups[1].Value }
    foreach ($line in ($joined -split "`n")) {
      if ($line -match '(?i)investor') { continue }
      $m = [regex]::Match($line, '(?i)password[:\s]*(\S+)')
      if ($m.Success) { $pass = $m.Groups[1].Value; break }
    }
    $m = [regex]::Match($joined, '(?i)server[:\s]*([\w.\-]+)')
    if ($m.Success) { $server = $m.Groups[1].Value }
    if (-not $login -or -not $pass) { Start-Sleep -Seconds 3 }
  }
  if (-not $login -or -not $pass) {
    throw "issued credentials not found on wizard page"
  }
  @{ login = $login; password = $pass; server = $server } |
    ConvertTo-Json | Set-Content -Path $OutFile -Encoding ascii
  Write-Host "STAGE demo-account created acct-len=$($login.Length) cred-len=$($pass.Length) server=$server"
  [void](Click-ButtonLike $script:wiz @("Finish", "Close", "OK"))
  Start-Sleep -Seconds 5

  # 7. Verify the terminal generated the server file; the tester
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
  try { Dump-State "failure" } catch {
    Write-Host "MT4DIAG uia: dump-failed error=$($_.Exception.Message)"
  }
  throw
}
