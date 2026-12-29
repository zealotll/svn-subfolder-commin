$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\src\core\Merge.Core.ps1"

# Substitute only the SVN transport; exercise the production log parser.
function Invoke-Svn([string[]]$Arguments) {
    return @'
<log>
  <logentry revision="7"><author>tester</author><date>2026-09-17T01:00:00.000000Z</date><msg> example </msg></logentry>
  <logentry revision="6"><author>tester</author><msg>no date</msg></logentry>
  <logentry revision="5" />
  <logentry revision="4"><author/><date/><msg/></logentry>
  <logentry revision="3"><date>invalid date</date></logentry>
</log>
'@
}
$rows = @(Get-RevisionLog 'https://example.invalid/trunk')
if ($rows.Count -ne 5) { throw 'Expected all five revisions to remain selectable.' }
if ($rows[0].Revision -ne 7 -or $rows[0].Author -ne 'tester' -or $rows[0].Message -ne 'example' -or !$rows[0].Date) { throw 'Complete log entry parsing failed.' }
if ($rows[1].Date -ne '' -or $rows[1].Message -ne 'no date') { throw 'Missing date handling failed.' }
foreach ($index in @(2, 3)) {
    if ($rows[$index].Date -ne '' -or $rows[$index].Author -ne '' -or $rows[$index].Message -ne '') { throw 'Missing/empty revision properties handling failed.' }
}
if ($rows[4].Date -ne 'invalid date') { throw 'Invalid date should remain readable.' }
Write-Host 'PASS: complete, missing date, missing properties, empty properties, invalid date.'
