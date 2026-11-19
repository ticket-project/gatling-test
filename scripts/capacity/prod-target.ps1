# run-step.ps1 -Prod가 dot-source하는 운영 준비 함수.
# 운영 호스트에 SSH로 들어가 지표 터널, JWT secret, 회원 ID, 실행 전 점검을 스스로 준비한다.
# 비밀값(JWT secret, DB 비밀번호)은 화면·파일·명령행에 남기지 않는다.
# - JWT secret은 이 PC 프로세스의 메모리에만 두고 토큰 생성에 쓴다.
# - DB 비밀번호는 운영 호스트 안에서 ticket-be 환경 변수 -> psql 컨테이너로 파이프로만 넘긴다(서버 밖으로 나오지 않는다).
# 호출하는 쪽 변수를 읽는다: $SshCommand, $SshOptions(Initialize-SshSession), $ProdHost, $runDir.
# 메시지는 영어로 쓴다(Windows PowerShell 5.1은 BOM 없는 UTF-8 스크립트의 한글 문자열을 깨뜨린다).

# 지표 통로 프로세스(옛 EC2 SSH 터널, ECS SSM 포트 포워딩). 1초 수집은 이 프로세스가 죽었는지로 통로 끊김을 가린다.
$script:prodTunnels = @()

# 원격 bash 스크립트를 base64로 보내 실행한다. 따옴표·CRLF가 Windows 명령행을 거치며 깨지지 않게 한다.
# 스크립트 본문에는 비밀값이 없다. 비밀값은 원격에서 읽어 원격에서만 쓴다.
function Invoke-ProdBash([string]$body) {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($body -replace "`r`n", "`n"))
    $out = & $SshCommand @SshOptions $ProdHost ("echo " + [Convert]::ToBase64String($bytes) + " | base64 -d | bash")
    if ($LASTEXITCODE -ne 0) { Fail "remote command on $ProdHost failed (exit $LASTEXITCODE)" }
    @($out)
}

# ticket-be의 SPRING_DATASOURCE_*로 RDS에 psql을 띄우는 bash 함수(psqlq "SQL"). 비밀번호는 env-file로 stdin에서만 읽힌다.
$prodPsqlPrelude = @'
set -euo pipefail
url=$(sudo docker exec ticket-be printenv SPRING_DATASOURCE_URL)
dbuser=$(sudo docker exec ticket-be printenv SPRING_DATASOURCE_USERNAME)
rest=${url#jdbc:postgresql://}
hostport=${rest%%/*}
dbq=${rest#*/}
db=${dbq%%\?*}
dbhost=${hostport%%:*}
dbport=5432
case $hostport in *:*) dbport=${hostport##*:} ;; esac
psqlq() {
  sudo docker exec ticket-be printenv SPRING_DATASOURCE_PASSWORD | sed 's/^/PGPASSWORD=/' |
    sudo docker run --rm --env-file /dev/stdin postgres:18-alpine \
      psql "host=$dbhost port=$dbport dbname=$db user=$dbuser sslmode=require" -At -F , -c "$1"
}
'@

# 실행 전 점검. 운영 Core·DB는 사양이 낮아 점검이 측정을 흔들지 않게 최소로 한다(사용자 결정 2026-10-19, capacity-log P-020).
# - 실행마다: Core 이미지(commit)·컨테이너 IP·free -m만 읽는다. DB에는 묻지 않는다(psql 컨테이너도 띄우지 않는다).
# - -FindPerformance(-PerformanceId를 안 줬을 때): 다음 대형 회차 = 마지막 부하 주문의 회차 + 1.
#   판매 기간 안의 회차만 고른다(capacity-log P-034, 2026-11-17). seed는 회차를 더한 시각부터 30일만 판매를 열어, 지난 회차를 고르면
#   좌석 조회가 400(E3001)이다. 시간대가 KST·UTC 어느 쪽으로 저장됐든 측정 중에 닫히지 않게 하루 여유를 둔다.
#   -Full의 대형 회차 수도 같은 기준(하루 넘게 판매가 남은 회차)으로 센다.
#   주문을 PK 역순으로 읽다가 첫 부하 주문에서 멈춘다. 예전처럼 "주문이 없는 회차"를 NOT IN으로 찾으면
#   orders에 performance_id로 시작하는 인덱스가 없어 실행마다 주문 500만 건을 다 읽었다.
# - -Full(-CheckOnly): DB 규모는 통계 추정치(pg_class.reltuples)로 남긴다. count(*)는 표 전체를 읽는다.
#   앞단 설정(nginx·compose)과 docker stats도 여기서만 남긴다. 실행 사이에 바뀌지 않고, 컨테이너 메모리는 Datadog에 있다.
function Get-ProdPreflight([switch]$Full, [switch]$FindPerformance) {
    # here-string은 끝 줄바꿈이 없으므로 이어 붙일 때 줄바꿈을 넣는다.
    $body = ""
    if ($Full -or $FindPerformance) { $body += $prodPsqlPrelude + "`n" }
    $body += @'
image=$(sudo docker inspect -f '{{.Config.Image}}' ticket-be)
coreip=$(sudo docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' ticket-be | awk '{print $1}')
echo "image=$image"
echo "coreIp=$coreip"
'@ + "`n"
    if ($Full) {
        $body += @'
echo "db=$(psqlq "select (select reltuples::bigint from pg_class where oid = 'members'::regclass), (select reltuples::bigint from pg_class where oid = 'orders'::regclass), current_setting('max_connections'), (select count(*) from booking_performance_sales_policies where performance_id between 920000001 and 929999999 and order_closes_at > (now() at time zone 'Asia/Seoul') + interval '1 day')")"
'@ + "`n"
    }
    if ($FindPerformance) {
        $body += @'
echo "next=$(psqlq "select min(s.performance_id) from booking_performance_sales_policies s where s.performance_id between 920000001 and 929999999 and s.performance_id > coalesce((select performance_id from orders where performance_id between 920000001 and 929999999 order by id desc limit 1), 0) and s.order_opens_at < (now() at time zone 'UTC') and s.order_closes_at > (now() at time zone 'Asia/Seoul') + interval '1 day'")"
'@ + "`n"
    }
    $body += @'
echo '---conditions---'
echo '# ticket-be image'; echo "$image"
echo '# free -m'; free -m
'@ + "`n"
    if ($Full) {
        $body += @'
echo '# nginx'; sudo docker exec ticket-nginx nginx -T 2>/dev/null | grep -nE 'worker_processes|worker_rlimit_nofile|worker_connections|limit_req|limit_conn|gzip' || true
echo '# compose'; grep -nE 'JAVA_TOOL_OPTIONS|Xmx|mem_limit|cpus|HIKARI|TOMCAT' /home/ubuntu/docker-compose.yml || true
echo '# docker stats'; sudo docker stats --no-stream --format 'table {{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}'
'@
    }
    $lines = Invoke-ProdBash $body
    $marker = [Array]::IndexOf($lines, '---conditions---')
    if ($marker -lt 0) { Fail "unexpected preflight output from $ProdHost" }
    $kv = @{}
    foreach ($line in $lines[0..($marker - 1)]) { if ($line -match '^(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2] } }
    $info = [ordered]@{
        Image = $kv.image; CoreIp = $kv.coreIp; Commit = ($kv.image -split ':')[-1]
        MembersEstimate = $null; OrdersEstimate = $null; MaxConnections = $null; LargePerformances = $null; NextPerformance = 0
        Conditions = ($lines[($marker + 1)..($lines.Count - 1)] -join [Environment]::NewLine)
    }
    if ($Full) {
        $db = $kv.db -split ','
        if ($db.Count -lt 4) { Fail "could not read production database size: $($kv.db)" }
        $info.MembersEstimate = [long]$db[0]; $info.OrdersEstimate = [long]$db[1]; $info.MaxConnections = [int]$db[2]; $info.LargePerformances = [int]$db[3]
    }
    if ($FindPerformance -and $kv.next) { $info.NextPerformance = [long]$kv.next }
    [pscustomobject]$info
}

# 운영 DB에 SQL 하나를 묻고 결과 줄을 돌려준다. ECS는 SSM 포트 포워딩과 이 PC의 psql, 옛 EC2는 운영 호스트의 psql 컨테이너.
function Invoke-ProdSql([string]$sql) {
    if ($Ecs) { return Invoke-EcsSql @($sql) }
    Invoke-ProdBash ($prodPsqlPrelude + "`npsqlq ""$sql""")
}

# 부하 회원 ID를 실제 DB 순서대로 받는다. 파일이 없을 때만 부른다.
function Save-ProdMemberIds([string]$path, [int]$count) {
    $ids = Invoke-ProdSql "select id from members where deleted_at is null and email like 'loadtest%@test.com' and role = 'MEMBER' order by id limit $count"
    $ids = @($ids | Where-Object { $_ -match '^\d+$' })
    if ($ids.Count -lt $count) { Fail "production has only $($ids.Count) load-test members, need $count" }
    New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
    [IO.File]::WriteAllText($path, ($ids -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
}

# JWT secret을 ticket-be에서 읽어 메모리로만 돌려준다.
function Get-ProdJwtSecret {
    $value = & $SshCommand @SshOptions $ProdHost "sudo docker exec ticket-be printenv JWT_SECRET"
    if ($LASTEXITCODE -ne 0 -or -not $value) { Fail "could not read JWT_SECRET from ticket-be on $ProdHost" }
    "$value".Trim()
}

# ticket-be 8080으로 가는 SSH 터널을 빈 로컬 포트에 연다. 끊김을 알아차리게 ServerAlive를 켠다(SshOptions에 있음).
function Start-ProdTunnel([string]$coreIp) {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); $port = $listener.LocalEndpoint.Port; $listener.Stop()
    # Start-Process는 인수를 따옴표 없이 공백으로 잇는다. 공백이 든 인수(경로)만 따옴표로 감싼다.
    $arguments = @($SshOptions + @("-o", "ExitOnForwardFailure=yes", "-N", "-L", "127.0.0.1:${port}:${coreIp}:8080", $ProdHost) |
        ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } })
    $tunnel = Start-Detached $SshCommand $arguments (Join-Path $runDir "tunnel.log") (Join-Path $runDir "tunnel.err")
    $script:prodTunnels += $tunnel
    $url = "http://127.0.0.1:$port"
    for ($i = 0; $i -lt 30; $i++) {
        if ($tunnel.HasExited) { Fail "SSH tunnel to ${coreIp}:8080 exited (see tunnel.err)" }
        try { Get-Text "$url/actuator/health" | Out-Null; return $url } catch { Start-Sleep -Milliseconds 500 }
    }
    Fail "SSH tunnel to ${coreIp}:8080 did not answer within 15s"
}

# 프로세스 트리째 끈다. aws.exe는 session-manager-plugin을 자식으로 띄워 aws.exe만 끄면 플러그인이 포트를 쥔 채 남는다.
function Stop-TunnelProcess($process) {
    if ($process -and -not $process.HasExited) { & cmd /c "taskkill /T /F /PID $($process.Id) >nul 2>&1" }
}

function Stop-ProdTunnel {
    foreach ($tunnel in $script:prodTunnels) { Stop-TunnelProcess $tunnel }
    $script:prodTunnels = @()
}

# 지표 통로 중 하나라도 죽었으면 참이다. 지표를 못 읽을 때 Core가 무너진 것인지 통로가 끊긴 것인지 가른다.
function Test-TunnelLost { @($script:prodTunnels | Where-Object { $_.HasExited }).Count -gt 0 }

# 앞 실행의 부하가 빠질 때까지 기다린다. health UP, 연결 대기 0, 바쁜 요청 스레드 5개 이하를 5초 간격으로 최대 3분 본다.
# (2026-10-17 운영 사다리에서 쓴 회복 확인과 같다.) 지표는 run-step의 Get-SampleUrl이 거른 주소로 읽는다.
function Wait-CoreRecovered([string]$url, [string]$sampleUrl) {
    for ($i = 0; $i -lt 36; $i++) {
        try {
            $health = Get-Text "$url/actuator/health"
            $metrics = Get-Text $sampleUrl
            $pending = [regex]::Match($metrics, '(?m)^hikaricp_connections_pending\{[^}]*\} ([0-9.eE+-]+)').Groups[1].Value
            $busy = [regex]::Match($metrics, '(?m)^tomcat_threads_busy_threads\{[^}]*\} ([0-9.eE+-]+)').Groups[1].Value
            if ($health -match '"status":"UP"' -and [double]$pending -eq 0 -and [double]$busy -le 5) { return }
            Write-Host "waiting for Core to recover: pending=$pending busy=$busy"
        } catch { Write-Host "waiting for Core to recover: $($_.Exception.Message)" }
        Start-Sleep -Seconds 5
    }
    Fail "Core did not recover within 3 minutes (health UP, hikari pending 0, tomcat busy <= 5)"
}

# --- ECS(-Ecs) -------------------------------------------------------------------------------------
# ECS의 Core는 비공개 서브넷의 태스크라 SSH로 들어갈 서버가 없다. 이 PC가 AWS API로 태스크·비밀값을 읽고, Core 지표와 DB는
# misc 서버를 중계로 하는 SSM 포트 포워딩으로 이 PC 포트에 끌어온다(설계: docs/superpowers/specs/2026-11-17-ecs-capacity-target-design.md).
# misc 서버(FE·scheduler)로 중계한다. measure 서버로 중계하면 SSM 에이전트가 Core와 CPU를 나눠 써 측정이 흔들린다.
# 이름은 ticket ops/terraform과 같다. SSM 에이전트는 NAT로 나가므로 terraform apply -var on=true일 때만 된다.
$EcsRegion = "ap-northeast-2"
$EcsCluster = "ticket"
$EcsCoreService = "ticket-be"
# 두 버전 동시 비교 때 Core 한 대가 도는 서비스(ticket ops/terraform core_canary, docs/plans/core-cpu-ab-plan.md P1). 없으면 기본 서비스만 잰다.
$EcsCanaryService = "ticket-be-canary"
$EcsRelayAsg = "ticket-misc-asg"
$EcsJwtParameter = "/ticket/prod/shared/JWT_SECRET"
# 측정 도구의 DB 조회는 모두 읽기라 앱 계정 대신 읽기 전용 측정 계정을 쓴다(SELECT: members, orders, order_seats, performances).
$EcsDbUser = "loadtest_ro"
$EcsDbPasswordParameter = "/ticket/prod/loadtest/DB_PASSWORD"
$script:ecsTarget = $null

function Invoke-Aws([string[]]$arguments) {
    $out = & aws @arguments --region $EcsRegion --output json
    if ($LASTEXITCODE -ne 0) { Fail "aws $($arguments[0]) $($arguments[1]) failed (exit $LASTEXITCODE)" }
    ($out -join "`n") | ConvertFrom-Json
}

# SecureString 값을 메모리로만 돌려준다. 화면·파일·명령행에 남기지 않는다.
function Get-EcsParameter([string]$name) {
    $value = & aws ssm get-parameter --name $name --with-decryption --query Parameter.Value --output text --region $EcsRegion
    if ($LASTEXITCODE -ne 0 -or -not $value) { Fail "could not read SSM parameter $name" }
    "$value".Trim()
}

# jdbc:postgresql://host[:port]/db[?options]
function Split-JdbcUrl([string]$url) {
    if ($url -notmatch '^jdbc:postgresql://([^/:?]+)(?::(\d+))?/([^?]+)') { Fail "SPRING_DATASOURCE_URL of the Core task definition is not a PostgreSQL JDBC URL" }
    $port = if ($Matches[2]) { [int]$Matches[2] } else { 5432 }
    [pscustomobject]@{ Host = $Matches[1]; Port = $port; Database = $Matches[3] }
}

# 지금 도는 Core 태스크(IP, 태스크 정의, 올라간 서버)와 중계 서버, DB 주소를 찾는다. 한 실행에 한 번만 묻는다.
function Find-EcsTarget {
    if ($script:ecsTarget) { return $script:ecsTarget }
    # 기본 서비스와 비교용 서비스의 태스크를 함께 찾는다. 비교용 서비스가 없을 수 있어 서비스 이름 대신 태스크의 group으로 고른다.
    $arns = @((Invoke-Aws @("ecs", "list-tasks", "--cluster", $EcsCluster, "--desired-status", "RUNNING")).taskArns)
    $groups = @("service:$EcsCoreService", "service:$EcsCanaryService")
    $tasks = @(if ($arns.Count -gt 0) { (Invoke-Aws (@("ecs", "describe-tasks", "--cluster", $EcsCluster, "--tasks") + $arns)).tasks | Where-Object { $groups -contains $_.group } | Sort-Object group, taskArn })
    if ($tasks.Count -eq 0) { Fail "no running $EcsCoreService task in cluster $EcsCluster (terraform apply -var on=true?)" }
    $ips = @(foreach ($t in $tasks) {
        (@($t.attachments | Where-Object { $_.type -eq "ElasticNetworkInterface" }).details | Where-Object { $_.name -eq "privateIPv4Address" }).value
    })
    if ($ips.Count -ne $tasks.Count) { Fail "could not read the private IP of every $EcsCoreService task" }
    # 서비스 하나 안에서 버전이 둘이면 배포 중이다. 서비스끼리 다른 것은 두 버전 비교라 괜찮다.
    foreach ($g in ($tasks | Group-Object group)) {
        $defs = @($g.Group | ForEach-Object { $_.taskDefinitionArn } | Sort-Object -Unique)
        if ($defs.Count -ne 1) { Fail "$($g.Name) tasks run different task definitions (deployment in progress?): $($defs -join ', ')" }
    }
    $definitions = @($tasks | ForEach-Object { $_.taskDefinitionArn } | Select-Object -Unique)
    $definitionOf = @{}
    foreach ($arn in $definitions) { $definitionOf[$arn] = (Invoke-Aws @("ecs", "describe-task-definition", "--task-definition", $arn)).taskDefinition }
    $definition = $definitionOf[$definitions[0]]
    $container = @($definition.containerDefinitions | Where-Object { $_.name -eq $EcsCoreService })[0]
    $environment = @{}
    foreach ($e in $container.environment) { $environment[$e.name] = $e.value }
    # 태스크 정의 2번부터 RDS 주소는 공개 저장소에 남지 않게 SSM 비밀값이다(ticket ops/ecs/ticket-be.json, 2026-11-17).
    # 1번처럼 환경 변수에 있으면 그 값을 쓴다.
    $jdbcUrl = $environment["SPRING_DATASOURCE_URL"]
    if (-not $jdbcUrl) {
        $secret = @($container.secrets | Where-Object { $_.name -eq "SPRING_DATASOURCE_URL" })[0]
        if (-not $secret) { Fail "SPRING_DATASOURCE_URL is neither an environment variable nor a secret of the Core task definition" }
        $jdbcUrl = Get-EcsParameter $secret.valueFrom
    }
    $db = Split-JdbcUrl $jdbcUrl
    $containerInstances = @((Invoke-Aws (@("ecs", "describe-container-instances", "--cluster", $EcsCluster, "--container-instances") + @($tasks | ForEach-Object { $_.containerInstanceArn } | Sort-Object -Unique))).containerInstances)
    $instanceTypes = @{}
    foreach ($r in (Invoke-Aws (@("ec2", "describe-instances", "--instance-ids") + @($containerInstances | ForEach-Object { $_.ec2InstanceId }))).Reservations) {
        foreach ($i in $r.Instances) { $instanceTypes[$i.InstanceId] = $i.InstanceType }
    }
    $hostOf = @{}
    foreach ($c in $containerInstances) { $hostOf[$c.containerInstanceArn] = $c.ec2InstanceId }
    $relay = @(@((Invoke-Aws @("autoscaling", "describe-auto-scaling-groups", "--auto-scaling-group-names", $EcsRelayAsg)).AutoScalingGroups).Instances |
        Where-Object { $_.LifecycleState -eq "InService" } | ForEach-Object { $_.InstanceId })
    if ($relay.Count -eq 0) { Fail "no InService instance in $EcsRelayAsg to relay SSM port forwarding" }
    # 서버 조건: 값이 비밀이 아닌 일반 환경 변수 중 숫자를 움직이는 것만 남긴다. secrets는 이름도 남기지 않는다.
    # DD_PROFILING_*: 프로파일러를 켠 실행과 끈 실행을 섞어 비교하지 않으려고 남긴다(2026-11-18, ticket docs/operations.md).
    # DD_TRACE_*: 추적 범위를 바꾼 버전과 비교할 때 어느 쪽인지 남긴다(ticket docs/plans/core-cpu-ab-plan.md D4).
    $imageOf = @{}
    $lines = @("# ecs $EcsCluster/$EcsCoreService", "tasks=$($tasks.Count)")
    $definitionLines = @()
    foreach ($arn in $definitions) {
        $d = $definitionOf[$arn]
        $c = @($d.containerDefinitions | Where-Object { $_.name -eq $EcsCoreService })[0]
        $imageOf[$arn] = $c.image
        $envs = @{}
        foreach ($e in $c.environment) { $envs[$e.name] = $e.value }
        $definitionLines += "task definition: $($d.family):$($d.revision)"
        $definitionLines += "image: $($c.image)"
        $definitionLines += "task cpu/memory: $($d.cpu)/$($d.memory)"
        $definitionLines += @($envs.Keys | Where-Object { $_ -eq "JAVA_TOOL_OPTIONS" -or $_ -match "HIKARI|TOMCAT|DD_PROFILING|DD_TRACE" } | Sort-Object | ForEach-Object { "$_=$($envs[$_])" })
    }
    # 두 버전 비교는 서버(EC2 인스턴스)별로 어느 버전이 돌았는지가 판정에 들어간다.
    $coreTasks = @()
    for ($n = 0; $n -lt $tasks.Count; $n++) {
        $instance = $hostOf[$tasks[$n].containerInstanceArn]
        $d = $definitionOf[$tasks[$n].taskDefinitionArn]
        $service = $tasks[$n].group -replace '^service:', ''
        $lines += "task $($n + 1): $($ips[$n]) on $instance $($instanceTypes[$instance]) $service $($d.family):$($d.revision)"
        $coreTasks += [pscustomobject]@{ Instance = $instance; Service = $service; TaskDefinition = "$($d.family):$($d.revision)"; Commit = ($imageOf[$tasks[$n].taskDefinitionArn] -split ':')[-1] }
    }
    $lines += $definitionLines
    $lines += "relay: $($relay[0]) ($EcsRelayAsg)"
    $script:ecsTarget = [pscustomobject]@{
        CoreIps = $ips; CoreTasks = $coreTasks; Image = $container.image; Relay = $relay[0]
        DbHost = $db.Host; DbPort = $db.Port; Database = $db.Database; Conditions = ($lines -join [Environment]::NewLine)
    }
    $script:ecsTarget
}

# 중계 서버를 거쳐 targetHost:port를 이 PC의 빈 포트로 끌어온다. 통로가 응답하면 프로세스와 포트를 돌려준다.
function Start-SsmForward([string]$targetHost, [int]$port) {
    $target = Find-EcsTarget
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); $local = $listener.LocalEndpoint.Port; $listener.Stop()
    $log = Join-Path $runDir ("ssm-{0}-{1}-{2}" -f $targetHost.Split('.')[0], $port, $local)
    $arguments = @("ssm", "start-session", "--region", $EcsRegion, "--target", $target.Relay,
        "--document-name", "AWS-StartPortForwardingSessionToRemoteHost",
        "--parameters", "host=$targetHost,portNumber=$port,localPortNumber=$local")
    $process = Start-Detached (Get-Command aws).Source $arguments "$log.log" "$log.err"
    # 플러그인은 세션이 열린 뒤에야 로컬 포트를 연다. 포트가 받으면 통로가 선 것이다.
    for ($i = 0; $i -lt 60; $i++) {
        if ($process.HasExited) { Fail "SSM port forwarding to ${targetHost}:$port via $($target.Relay) exited (see $log.err; SSM agent registered?)" }
        $client = [Net.Sockets.TcpClient]::new()
        try { $client.Connect("127.0.0.1", $local); return [pscustomobject]@{ Process = $process; Port = $local } }
        catch { Start-Sleep -Milliseconds 500 }
        finally { $client.Dispose() }
    }
    Stop-TunnelProcess $process
    Fail "SSM port forwarding to ${targetHost}:$port did not open within 30s"
}

# Core 태스크 하나의 8080을 지표 주소로 연다. 실행 내내 열어 두고 Stop-ProdTunnel이 닫는다.
function Start-EcsMetricsForward([string]$coreIp) {
    $forward = Start-SsmForward $coreIp 8080
    $script:prodTunnels += $forward.Process
    $url = "http://127.0.0.1:$($forward.Port)"
    for ($i = 0; $i -lt 30; $i++) {
        if ($forward.Process.HasExited) { Fail "SSM port forwarding to ${coreIp}:8080 exited" }
        try { Get-Text "$url/actuator/health" | Out-Null; return $url } catch { Start-Sleep -Milliseconds 500 }
    }
    Fail "Core ${coreIp}:8080 did not answer through SSM port forwarding within 15s"
}

function Get-PsqlCommand {
    $command = Get-Command psql -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    $found = Get-ChildItem "C:\Program Files\PostgreSQL\*\bin\psql.exe" -ErrorAction SilentlyContinue | Sort-Object { [int]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
    if ($found) { return $found.FullName }
    Fail "psql not found; install the PostgreSQL client (ticket .agents/skills/core-capacity/production.md, ECS)"
}

# SQL마다 결과 한 줄 이상을 돌려준다. DB 통로는 조회할 때만 연다. Session Manager는 기본 20분 동안 데이터가 없으면 세션을 닫는데,
# 03-3은 실행 직전과 직후에만 조회해 15분·확정 실행 사이에 닫히기 때문이다. 비밀번호는 psql 프로세스의 PGPASSWORD로만 넘긴다.
function Invoke-EcsSql([string[]]$sqls) {
    $target = Find-EcsTarget
    if (-not $script:ecsDbPassword) { $script:ecsDbPassword = Get-EcsParameter $EcsDbPasswordParameter }
    $psql = Get-PsqlCommand
    $forward = Start-SsmForward $target.DbHost $target.DbPort
    $arguments = @("host=127.0.0.1 port=$($forward.Port) dbname=$($target.Database) user=$EcsDbUser sslmode=require connect_timeout=10", "-At", "-F", ",")
    foreach ($sql in $sqls) { $arguments += @("-c", $sql) }
    $env:PGPASSWORD = $script:ecsDbPassword
    try { $out = & $psql @arguments; $code = $LASTEXITCODE }
    finally { Remove-Item env:PGPASSWORD -ErrorAction SilentlyContinue; Stop-TunnelProcess $forward.Process }
    if ($code -ne 0) { Fail "psql through SSM port forwarding failed (exit $code)" }
    @($out)
}

function Get-EcsJwtSecret { Get-EcsParameter $EcsJwtParameter }

# Get-ProdPreflight와 같은 모양을 돌려준다. SQL은 Get-ProdPreflight의 bash와 같다(규모는 통계 추정치, 다음 회차는 PK 역순).
function Get-EcsPreflight([switch]$Full, [switch]$FindPerformance) {
    $target = Find-EcsTarget
    $info = [ordered]@{
        Image = $target.Image; CoreIps = $target.CoreIps; CoreTasks = $target.CoreTasks; Commit = ($target.Image -split ':')[-1]
        MembersEstimate = $null; OrdersEstimate = $null; MaxConnections = $null; LargePerformances = $null; NextPerformance = 0
        Conditions = $target.Conditions
    }
    $sqls = @()
    if ($Full) { $sqls += "select (select reltuples::bigint from pg_class where oid = 'members'::regclass), (select reltuples::bigint from pg_class where oid = 'orders'::regclass), current_setting('max_connections'), (select count(*) from booking_performance_sales_policies where performance_id between 920000001 and 929999999 and order_closes_at > (now() at time zone 'Asia/Seoul') + interval '1 day')" }
    if ($FindPerformance) { $sqls += "select min(s.performance_id) from booking_performance_sales_policies s where s.performance_id between 920000001 and 929999999 and s.performance_id > coalesce((select performance_id from orders where performance_id between 920000001 and 929999999 order by id desc limit 1), 0) and s.order_opens_at < (now() at time zone 'UTC') and s.order_closes_at > (now() at time zone 'Asia/Seoul') + interval '1 day'" }
    if ($sqls.Count -eq 0) { return [pscustomobject]$info }
    $lines = @(Invoke-EcsSql $sqls)
    if ($lines.Count -lt $sqls.Count) { Fail "unexpected preflight output from the production database" }
    $at = 0
    if ($Full) {
        $db = $lines[$at] -split ','; $at++
        if ($db.Count -lt 4) { Fail "could not read production database size: $($lines[0])" }
        $info.MembersEstimate = [long]$db[0]; $info.OrdersEstimate = [long]$db[1]; $info.MaxConnections = [int]$db[2]; $info.LargePerformances = [int]$db[3]
    }
    if ($FindPerformance -and $lines[$at] -match '^\d+$') { $info.NextPerformance = [long]$lines[$at] }
    [pscustomobject]$info
}
