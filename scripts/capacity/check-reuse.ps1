param(
    [Parameter(Mandatory = $true)][long]$From,
    [Parameter(Mandatory = $true)][long]$To,
    [string]$KeyPath = "",
    [string]$ProdHost = "ubuntu@oneticket.site"
)

# 측정에 쓴 운영 대형 회차(920000001~)를 다시 써도 되는지 본다(2026-11-13). 아무것도 바꾸지 않는다.
# 03-3은 결제하지 않으므로 실행이 끝나면 회차에 남는 것은 취소·만료 주문 기록뿐이다.
# - 좌석 상태(performance_seats.state)는 결제 확정 때만 RESERVED가 되어 그대로 AVAILABLE이다.
# - 좌석 선택(5분)·선점(600초)은 Redis에서 저절로 풀리고, PENDING 주문은 만료 worker가 EXPIRED로 바꾼다.
# - 새 주문을 막는 것은 같은 회원·회차의 PENDING 주문뿐이다(uk_orders_pending_member_performance).
# 그래서 마지막으로 쓴 지 10분이 지났고 아래 두 개가 0이면 그대로 다시 쓴다. 지울 것은 없다.
# PENDING 개수는 PENDING만 담은 부분 인덱스로 세고, RESERVED는 (performance_id, seat_id) 인덱스로 센다. 주문 표 전체를 읽지 않는다.
# 메시지는 영어로 쓴다(run-step.ps1과 같은 이유).

$ErrorActionPreference = "Stop"
function Fail([string]$message) { Write-Host "ABORT: $message" -ForegroundColor Red; exit 2 }

if ($From -lt 920000001 -or $To -gt 929999999 -or $To -lt $From) { Fail "range must be within 920000001..929999999 (large load-test performances)" }

$repo = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$runDir = Join-Path $repo ("distributed-results-join\capacity\" + (Get-Date -Format "yyyyMMdd-HHmmss") + "-reuse-$From-$To")
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
. (Join-Path $repo "scripts\distributed-common.ps1")
. (Join-Path $PSScriptRoot "prod-target.ps1")
try { Initialize-SshSession -RunDir $runDir } catch { Fail "SSH setup failed: $($_.Exception.Message)" }

$sql = "select (select count(*) from orders where status = 'PENDING' and performance_id between $From and $To), " +
    "(select count(*) from performance_seats where performance_id between $From and $To and state = 'RESERVED')"
$counts = (Invoke-ProdBash ($prodPsqlPrelude + "`npsqlq ""$sql""") | Select-Object -Last 1).Split(",")
$ok = ($counts[0] -eq "0" -and $counts[1] -eq "0")
$line = "performances $From..$To : pending orders $($counts[0]), reserved seats $($counts[1]) -> " + $(if ($ok) { "reusable" } else { "NOT reusable" })
$line | Set-Content -Encoding UTF8 (Join-Path $runDir "reuse.txt")
Write-Host $line
if (-not $ok) { exit 1 }
